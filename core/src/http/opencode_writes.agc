## The writes of the OpenCode compat app that chatting from the app needs: create a session, send a prompt, interrupt,
## rename, archive, delete, and switch the agent and model. Thin over `Sessions`: each reads its body as OpenCode's
## schema does and builds the request `/v1` takes, so both APIs check ids, titles and folders alike. What Finn cannot
## honour (a file that is no image, agents, skills, a parent, `resume: false`, an unknown model) is an error that says
## so, never a silent drop.
## Pure of Bond: a body text and a session in, a result out.

import Protocol from "pkg/protocol/protocol"
import Sessions from "../session/session"
import Catalog from "opencode_catalog"
import Translate from "opencode_sessions"

AGENT = "build"
SESSION_PREFIX = "ses_"
MESSAGE_PREFIX = "msg_"
## A message id used for another session or another kind of item (OpenCode's `ConflictError`).
KIND_CONFLICT = "compat.conflict"
## A fold whose summary failed (`Compaction.KIND_FAILED`): the app answers it as its 500, with the fold's message.
KIND_COMPACT_FAILED = "compaction.failed"
DELETE_TRIES = 3
## The message ids the table of claims holds at most: past it the table is emptied before the next claim, so the
## `409` of an older id is forgotten (a repeat in its own session is still known from the session itself).
MAX_CLAIMS = 10_000

struct Created
  id: String
  existed: Bool
end

struct Prompted
  id: String
  text: String
end

struct Compaction
  id: String
  delivery: String
end

struct Choice
  provider: String
  model: String
end

## A new session at `location.directory` (else `fallback`, the server's folder, when there is one), with the app's `id`
## when it sends one: a session that exists is answered as it is, its title as it was (as OpenCode does). All of the
## body is checked before the session exists.
def create(sessions: Sessions.Sessions, body_text: String, fallback: Optional[String]) -> Result[Created]
  body = try object_of(body_text)
  try unsupported(body, ["parentID"])
  try unsupported(body, ["permissions"], true)
  given = try text_of(body, "id")
  id: Optional[String] = none
  for named in option_list(given)
    mapped = Translate.finn_session_id(named)
    if not named.start_with?(SESSION_PREFIX) or mapped.empty?
      return error("Expected a string starting with \"ses_\"\n  at [\"id\"]", kind: Protocol.KIND_INVALID)
    end

    id = some(mapped)
  end

  try agent_of(body)
  choice = try model_of(sessions, body)
  title = try title_of(body)
  directory = try directory_of(body, fallback)
  request = Protocol.NewSession(
    cwd: directory.path,
    id: id,
    model: choice.map { |c| c.model },
    provider: choice.map { |c| c.provider },
  )

  try Protocol.decode_new_session(Protocol.encode_new_session(request))
  made = case Sessions.create(sessions, request)
    ok(created) -> ok(created)
    error(e) -> error(folder_message(e, directory), kind: e.kind)
  end

  created = try made
  if not created.existed
    for named in option_list(title)
      renamed = rename(sessions, created.id, named)
      if not renamed.ok?
        _ = Sessions.delete(sessions, created.id)
        try renamed
      end
    end
  end

  ok(Created(id: created.id, existed: created.existed))
end

## The `id` a create body names, "" when it names none (for the error of a create).
def requested_id(body_text: String) -> String
  body = object_of(body_text)
  return "" if not body.ok?

  named = named_id(body.unwrap!)
  named.unwrap_or("")
end

## Sends the prompt as detached work: the phone that sent it may close and the turn goes on. `delivery: "queue"` is
## `steer`, which is what Finn does with a message that comes during a turn. A message id that another session
## has claimed is a conflict; the same id for the same session starts no second turn.
def prompt(sessions: Sessions.Sessions, claims: ATS[String, String], id: String, body_text: String) -> Result[Prompted]
  body = try object_of(body_text)
  try unsupported(body, ["agents", "skills"], true)
  images = try images_of(body)
  for resume in option_list(present(body, "resume"))
    return error("resume: false is not supported", kind: Protocol.KIND_INVALID) if JSON.bool(resume) == ok(false)
  end

  for delivery in option_list(try text_of(body, "delivery"))
    if delivery != "steer" and delivery != "queue"
      return error("Expected \"steer\" | \"queue\"\n  at [\"delivery\"]", kind: Protocol.KIND_INVALID)
    end
  end

  words = try required_text(body, "text")
  return error("text is empty\n  at [\"text\"]", kind: Protocol.KIND_INVALID) if words.strip.empty? and images.empty?

  given = try text_of(body, "id")
  for named in option_list(given)
    if not named.start_with?(MESSAGE_PREFIX)
      return error("Expected a string starting with \"msg_\"\n  at [\"id\"]", kind: Protocol.KIND_INVALID)
    end
  end

  attached: Optional[List[Protocol.ImageInput]] = none
  if not images.empty?
    attached = some(images)
  end

  checked = Protocol.SendMessage(text: words, id: given, images: attached)
  try Protocol.decode_send_message(Protocol.encode_send_message(checked))
  claimed = try claim(sessions, claims, given, id)
  sent = Sessions.send(sessions, id, words, true, given, images)
  if not sent.ok?
    unclaim(claims, given, claimed)
  end

  accepted = try sent
  message_id = accepted.id.unwrap_or(given.unwrap_or(""))
  shown = words
  if given.some? and not claimed
    shown = original_text(sessions, id, message_id, words)
  end

  ok(Prompted(id: message_id, text: shown))
end

## The images of the prompt's `files`, in order: those in `data:` URLs, which the core checks as it does those of
## `/v1`. A `file:` URL is dropped: the text of the prompt names the file (`@path`) and the model reads it with its own
## tools, under Finn's rules. Any other attachment is refused.
def images_of(body: JSON.Value) -> Result[List[Protocol.ImageInput]]
  images: List[Protocol.ImageInput] = []
  for files in option_list(present(body, "files"))
    listed = JSON.list(files)
    return error("Expected an array\n  at [\"files\"]", kind: Protocol.KIND_INVALID) if not listed.ok?

    for file in listed.unwrap!
      given = try text_of(file, "uri")
      return error("Missing key\n  at [\"files\"][\"uri\"]", kind: Protocol.KIND_INVALID) if given.none?

      uri = given.unwrap!
      next if uri.start_with?("file://")

      images = images.push(try data_image(uri, try shown_name(file)))
    end
  end

  ok(images)
end

## Whether a running turn was interrupted. `resume` is the app's `?resume=`: Finn's queued messages go with the
## stopped turn, so it changes nothing.
def interrupt(sessions: Sessions.Sessions, id: String, resume: String) -> Result[Bool]
  if resume != "" and resume != "true" and resume != "false"
    return error("Expected a boolean\n  at [\"resume\"]", kind: Protocol.KIND_INVALID)
  end

  Sessions.stop_turn(sessions, id, none)
end

## Folds the history now, as `/v1` compacting does, and gives the item to answer: the id the app sent (a `msg_`, as a
## prompt's) or one made as a prompt's accepted ids are, and the delivery it asked for (`steer` by default). The id
## is claimed as a prompt's is: another session's is a conflict, its own repeat answers the item without folding
## again, and a fold that fails lets the id go for a retry. The claim carries the incarnation it was taken under
## (the session's `created_ms` in `incarnations`): a repeat answers only for that same session, so one made again
## under the same id folds instead. That nothing folded (the history is short) still answers the item: the app
## waits for one either way.
def compact(
  sessions: Sessions.Sessions,
  claims: ATS[String, String],
  incarnations: ATS[String, Int],
  id: String,
  body_text: String,
) -> Result[Compaction]
  body = try object_of(body_text)
  delivery = "steer"
  for asked in option_list(try text_of(body, "delivery"))
    if asked != "steer" and asked != "queue"
      return error("Expected \"steer\" | \"queue\"\n  at [\"delivery\"]", kind: Protocol.KIND_INVALID)
    end

    delivery = asked
  end

  given = try text_of(body, "id")
  for named in option_list(given)
    if not named.start_with?(MESSAGE_PREFIX)
      return error("Expected a string starting with \"msg_\"\n  at [\"id\"]", kind: Protocol.KIND_INVALID)
    end
  end

  claimed = try claim(sessions, claims, given, id)
  if given.some? and not claimed
    _ = try Sessions.folder_of(sessions, id)
    if ATS.get(incarnations, given.unwrap!) == ok(Sessions.created_ms(sessions, id))
      return ok(Compaction(id: given.unwrap!, delivery: delivery))
    end

    # This session's claim is stale (the session was made again under this id, or the claim carries no mark, as a
    # prompt's does): take it again for the session there is now and fold.
    claimed = true
  end

  for message_id in option_list(given)
    if claimed
      ATS.put(incarnations, message_id, Sessions.created_ms(sessions, id))
    end
  end

  folded = Sessions.compact(sessions, id)
  if not folded.ok?
    unclaim(claims, given, claimed, some(incarnations))
  end

  _ = try folded
  ok(Compaction(id: given.unwrap_or(new_message_id()), delivery: delivery))
end

## The name of the session and whether it is archived: both are checked before either is written. A body with neither
## changes nothing.
def update(sessions: Sessions.Sessions, id: String, body_text: String) -> Result[Void]
  body = try object_of(body_text)
  try unsupported(body, ["permissions"])
  _ = try Sessions.folder_of(sessions, id)
  change = Protocol.UpdateSession(title: try text_of(body, "title"), archived: try flag_of(body, "archived"))
  return ok() if change == Protocol.UpdateSession()

  try Protocol.decode_update_session(Protocol.encode_update_session(change))
  Sessions.update(sessions, id, change)
end

## Stops what the session runs, then deletes it; a prompt that starts a turn in between is stopped too, a few times.
def delete(sessions: Sessions.Sessions, claims: ATS[String, String], id: String) -> Result[Void]
  last: Result[Void] = error("session #{id} is busy", kind: Protocol.KIND_SESSION_BUSY)
  for _try in 1..DELETE_TRIES
    _ = try Sessions.stop_turn(sessions, id, none)
    last = Sessions.delete(sessions, id)
    busy = case last
      error(e) -> e.kind == Protocol.KIND_SESSION_BUSY
      ok(_) -> false
    end

    break if not busy
  end

  try last
  for mine in ATS.keys(claims).select { |claimed| ATS.get(claims, claimed) == ok(id) }
    ATS.delete(claims, mine)
  end

  ok()
end

## The agent of the session: Finn offers `build` alone, which every session has.
def switch_agent(sessions: Sessions.Sessions, id: String, body_text: String) -> Result[Void]
  body = try object_of(body_text)
  _ = try Sessions.folder_of(sessions, id)
  named = try required_text(body, "agent")
  return error("agent #{named} is not offered: the agent is #{AGENT}", kind: Protocol.KIND_INVALID) if named != AGENT

  ok()
end

## The model of the session from its next turn on: one the catalog offers, with no variant.
def switch_model(sessions: Sessions.Sessions, id: String, body_text: String) -> Result[Void]
  body = try object_of(body_text)
  reference = try required(body, "model")
  chosen = try model_choice(sessions, reference)
  change = Protocol.UpdateSession(provider: some(chosen.provider), model: some(chosen.model))
  try Protocol.decode_update_session(Protocol.encode_update_session(change))
  Sessions.update(sessions, id, change)
end

## A call that has nothing to do here (`view`, `background`, a cancel of an inbox item): the session must
## exist.
def settled(sessions: Sessions.Sessions, id: String) -> Result[Void]
  _ = try Sessions.folder_of(sessions, id)
  ok()
end

## Takes the message id for the session; false when it was this session's already. An id of another session that is
## gone is taken over. Past `MAX_CLAIMS` the table starts again.
def claim(
  sessions: Sessions.Sessions,
  claims: ATS[String, String],
  given: Optional[String],
  id: String,
) -> Result[Bool]
  for message_id in option_list(given)
    if ATS.size(claims) >= MAX_CLAIMS
      ATS.clear(claims)
    end

    return ok(true) if ATS.put_new(claims, message_id, id)
    return ok(false) if ATS.get(claims, message_id) == ok(id)

    owner = ATS.get(claims, message_id).unwrap_or("")
    if not Sessions.folder_of(sessions, owner).ok?
      ATS.put(claims, message_id, id)
      return ok(true)
    end

    return error(message_id, kind: KIND_CONFLICT)
  end

  ok(false)
end

private

struct Directory
  path: String
  given: Bool
end

def rename(sessions: Sessions.Sessions, id: String, title: String) -> Result[Void]
  change = Protocol.UpdateSession(title: some(title))
  try Protocol.decode_update_session(Protocol.encode_update_session(change))
  Sessions.update(sessions, id, change)
end

def named_id(body: JSON.Value) -> Optional[String]
  case text_of(body, "id")
    ok(found) -> found
    error(_) -> none
  end
end

def title_of(body: JSON.Value) -> Result[Optional[String]]
  for named in option_list(try text_of(body, "title"))
    try Protocol.decode_update_session(Protocol.encode_update_session(Protocol.UpdateSession(title: some(named))))
    return ok(some(named))
  end

  ok(none)
end

def directory_of(body: JSON.Value, fallback: Optional[String]) -> Result[Directory]
  for location in option_list(present(body, "location"))
    for named in option_list(try text_of(location, "directory"))
      if not (named.start_with?("/") or named.start_with?("\\") or (named.length > 1 and named.slice(1, 1) == ":"))
        return error("location.directory must be an absolute path: #{named}", kind: Protocol.KIND_INVALID)
      end

      return ok(Directory(path: named, given: true))
    end
  end

  for server_folder in option_list(fallback)
    return ok(Directory(path: server_folder, given: false))
  end

  error("location.directory is required: the server has no folder of its own to use", kind: Protocol.KIND_INVALID)
end

# What a refused folder says: the one the app sent, never a path the server resolved it to; the server's own folder is
# not named at all.
def folder_message(e: Error, directory: Directory) -> String
  return e.message if not e.message.start_with?(Sessions.CWD_ERROR)
  return "location.directory is not a folder the server can use: #{directory.path}" if directory.given

  "the server's own folder cannot be used: send location.directory"
end

def object_of(text: String) -> Result[JSON.Value]
  return ok(JSON.object({})) if text.strip.empty?

  parsed = JSON.parse(text)
  return error("Expected a valid JSON body", kind: Protocol.KIND_INVALID) if not parsed.ok?

  case JSON.node(parsed.unwrap!)
    JSON.Node.Object(_) -> parsed
    _ -> error("Expected an object", kind: Protocol.KIND_INVALID)
  end
end

## The field, none when it is absent or null.
def present(body: JSON.Value, name: String) -> Optional[JSON.Value]
  case JSON.get(body, name)
    ok(value) ->
      case JSON.node(value)
        JSON.Node.Null -> none
        _ -> some(value)
      end

    error(_) -> none
  end
end

def text_of(body: JSON.Value, name: String) -> Result[Optional[String]]
  for value in option_list(present(body, name))
    case JSON.string(value)
      ok(text) -> return ok(some(text))
      error(_) -> return error("Expected a string\n  at [\"#{name}\"]", kind: Protocol.KIND_INVALID)
    end
  end

  ok(none)
end

def required(body: JSON.Value, name: String) -> Result[JSON.Value]
  for value in option_list(present(body, name))
    return ok(value)
  end

  error("Missing key\n  at [\"#{name}\"]", kind: Protocol.KIND_INVALID)
end

def required_text(body: JSON.Value, name: String) -> Result[String]
  for text in option_list(try text_of(body, name))
    return ok(text)
  end

  error("Missing key\n  at [\"#{name}\"]", kind: Protocol.KIND_INVALID)
end

def flag_of(body: JSON.Value, name: String) -> Result[Optional[Bool]]
  for value in option_list(present(body, name))
    case JSON.bool(value)
      ok(flag) -> return ok(some(flag))
      error(_) -> return error("Expected a boolean\n  at [\"#{name}\"]", kind: Protocol.KIND_INVALID)
    end
  end

  ok(none)
end

## Refuses a field that Finn cannot honour; with `lists`, an empty list is the app's way of sending none.
def unsupported(body: JSON.Value, names: List[String], lists: Bool = false) -> Result[Void]
  for name in names
    for value in option_list(present(body, name))
      empty = JSON.list(value).unwrap_or([JSON.null()]).empty?
      return error("#{name} is not supported", kind: Protocol.KIND_INVALID) if not (lists and empty)
    end
  end

  ok()
end

# The app names an image by its path on the desktop: the file name is what to show. A blank name is no name, which the
# core refuses.
def shown_name(file: JSON.Value) -> Result[Optional[String]]
  for name in option_list(try text_of(file, "name"))
    parts = name.replace("\\", "/").split("/")
    last = parts[parts.size - 1]
    return ok(some(last)) if not last.strip.empty?
  end

  ok(none)
end

# What the type of the bytes is, the core decides by their first bytes; the type of the URL only keeps out what is no
# image, so that a PDF or a text is not taken for a broken image.
def data_image(uri: String, name: Optional[String]) -> Result[Protocol.ImageInput]
  parts = uri.split(",")
  head = parts[0]
  kind = ""
  if head.start_with?("data:")
    kind = head.slice(5, head.length - 5).split(";")[0]
  end

  if kind.empty? and head.start_with?("data:")
    kind = "text/plain"
  end

  if not kind.start_with?("image/")
    what = kind
    if what.empty?
      what = head
    end

    if what.length > 24
      what = what.slice(0, 24)
    end

    return error("#{what} is not supported: only images in data: URLs are", kind: Protocol.KIND_INVALID)
  end

  if parts.size != 2 or not head.end_with?(";base64")
    return error("the data: URL of an image is not base64", kind: Protocol.KIND_INVALID)
  end

  ok(Protocol.ImageInput(data: parts[1], name: name))
end

def agent_of(body: JSON.Value) -> Result[Void]
  for named in option_list(try text_of(body, "agent"))
    return error("agent #{named} is not offered: the agent is #{AGENT}", kind: Protocol.KIND_INVALID) if named != AGENT
  end

  ok()
end

def model_of(sessions: Sessions.Sessions, body: JSON.Value) -> Result[Optional[Choice]]
  for reference in option_list(present(body, "model"))
    return ok(some(try model_choice(sessions, reference)))
  end

  ok(none)
end

def model_choice(sessions: Sessions.Sessions, reference: JSON.Value) -> Result[Choice]
  model = try required_text(reference, "id")
  provider = try required_text(reference, "providerID")
  return error("a model variant is not supported", kind: Protocol.KIND_INVALID) if present(reference, "variant").some?

  case Catalog.model_named(Sessions.providers(sessions), provider, model)
    some(_) -> ok(Choice(provider: provider, model: model))
    none -> error("model #{provider}/#{model} is not offered", kind: Protocol.KIND_INVALID)
  end
end

def unclaim(
  claims: ATS[String, String],
  given: Optional[String],
  claimed: Bool,
  incarnations: Optional[ATS[String, Int]] = none,
) -> Void
  for message_id in option_list(given)
    if claimed
      ATS.delete(claims, message_id)
      for marks in option_list(incarnations)
        ATS.delete(marks, message_id)
      end
    end
  end
end

## The text the message was first sent with, when the session has it; a repeat answers the original.
def original_text(sessions: Sessions.Sessions, id: String, message_id: String, sent: String) -> String
  case Sessions.snapshot(sessions, id)
    ok(snapshot) ->
      for item in snapshot.history
        return item.text if item.id == some(message_id) and item.role == Protocol.Role.User
      end

      sent

    error(_) -> sent
  end
end

# A message id made as the core makes a prompt's accepted id.
def new_message_id() -> String = "msg_#{format("%012x", Time.now_ms)}#{OpenSSL.Random.hex(6)}"

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
