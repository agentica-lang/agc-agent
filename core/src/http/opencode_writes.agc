## The writes of the OpenCode compat app that chatting from the app needs: create a session, send a prompt, interrupt,
## rename, delete, and switch the agent and model. Thin over `Sessions`: each reads its body as OpenCode's schema does
## and builds the request `/v1` takes, so both APIs check ids, titles and folders alike. What Finn cannot honour
## (files, agents, skills, a parent, `resume: false`, an unknown model) is an error that says so, never a silent drop.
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
DELETE_TRIES = 3

struct Created
  id: String
  existed: Bool
end

struct Prompted
  id: String
  text: String
end

struct Choice
  provider: String
  model: String
end

## A new session at `location.directory` (else `fallback`), with the app's `id` when it sends one: a session that
## exists is answered as it is.
def create(sessions: Sessions.Sessions, body_text: String, fallback: String) -> Result[Created]
  body = try object_of(body_text)
  try unsupported(body, ["parentID", "permissions"])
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
  directory = fallback
  for location in option_list(present(body, "location"))
    for named in option_list(try text_of(location, "directory"))
      directory = named
    end
  end

  request = Protocol.NewSession(
    cwd: directory,
    id: id,
    model: choice.map { |c| c.model },
    provider: choice.map { |c| c.provider },
  )

  try Protocol.decode_new_session(Protocol.encode_new_session(request))
  made = try Sessions.create(sessions, request)
  if not made.existed
    for title in option_list(try text_of(body, "title"))
      try rename(sessions, made.id, title)
    end
  end

  ok(Created(id: made.id, existed: made.existed))
end

## Sends the prompt as detached work: the phone that sent it may close and the turn goes on. `delivery: "queue"` is
## `steer`, which is what Finn does with a message that comes during a turn. A message id that another session
## has claimed is a conflict; the same id for the same session starts no second turn.
def prompt(sessions: Sessions.Sessions, claims: ATS[String, String], id: String, body_text: String) -> Result[Prompted]
  body = try object_of(body_text)
  try unsupported(body, ["agents", "skills", "files"], true)
  for resume in option_list(present(body, "resume"))
    return error("resume: false is not supported", kind: Protocol.KIND_INVALID) if JSON.bool(resume) == ok(false)
  end

  for delivery in option_list(try text_of(body, "delivery"))
    if delivery != "steer" and delivery != "queue"
      return error("Expected \"steer\" | \"queue\"\n  at [\"delivery\"]", kind: Protocol.KIND_INVALID)
    end
  end

  words = try required_text(body, "text")
  given = try text_of(body, "id")
  for named in option_list(given)
    if not named.start_with?(MESSAGE_PREFIX)
      return error("Expected a string starting with \"msg_\"\n  at [\"id\"]", kind: Protocol.KIND_INVALID)
    end
  end

  request = Protocol.SendMessage(text: words, id: given, detach: some(true))
  try Protocol.decode_send_message(Protocol.encode_send_message(request))
  claimed = try claim(claims, given, id)
  sent = Sessions.send(sessions, id, words, true, given)
  if not sent.ok?
    unclaim(claims, given, claimed)
  end

  accepted = try sent
  message_id = accepted.id.unwrap_or(given.unwrap_or(""))
  ok(Prompted(id: message_id, text: original_text(sessions, id, message_id, words)))
end

## Whether a running turn was interrupted. `resume` is the app's `?resume=`: Finn's queued messages go with the
## stopped turn, so it changes nothing.
def interrupt(sessions: Sessions.Sessions, id: String, resume: String) -> Result[Bool]
  if resume != "" and resume != "true" and resume != "false"
    return error("Expected a boolean\n  at [\"resume\"]", kind: Protocol.KIND_INVALID)
  end

  Sessions.stop_turn(sessions, id, none)
end

## The name of the session. A body without a title changes nothing; archiving is not Finn's.
def update(sessions: Sessions.Sessions, id: String, body_text: String) -> Result[Void]
  body = try object_of(body_text)
  try unsupported(body, ["archived", "permissions"])
  _ = try Sessions.folder_of(sessions, id)
  for title in option_list(try text_of(body, "title"))
    try rename(sessions, id, title)
  end

  ok()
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

## A call that has nothing to do here (`view`, `background`, a cancel of an inbox that is always empty): the session
## must exist.
def settled(sessions: Sessions.Sessions, id: String) -> Result[Void]
  _ = try Sessions.folder_of(sessions, id)
  ok()
end

private

def rename(sessions: Sessions.Sessions, id: String, title: String) -> Result[Void]
  change = Protocol.UpdateSession(title: some(title))
  try Protocol.decode_update_session(Protocol.encode_update_session(change))
  Sessions.update(sessions, id, change)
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

## Takes the message id for the session; false when it was this session's already.
def claim(claims: ATS[String, String], given: Optional[String], id: String) -> Result[Bool]
  for message_id in option_list(given)
    return ok(true) if ATS.put_new(claims, message_id, id)
    return ok(false) if ATS.get(claims, message_id) == ok(id)

    message = "Prompt message ID conflicts with an existing durable record: #{message_id}"
    return error(message, kind: KIND_CONFLICT)
  end

  ok(false)
end

def unclaim(claims: ATS[String, String], given: Optional[String], claimed: Bool) -> Void
  for message_id in option_list(given)
    if claimed
      ATS.delete(claims, message_id)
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

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
