## The file of a session in the data folder: JSON Lines, appended as the session goes. The first line is the session;
## then one line per event but the deltas (with its id), per block of ids the deltas take, per user message, per
## round of the model's history and per answer a client draws. A record is one line, written whole or cut by a crash:
## loading skips a line that does not parse or decode, and `reopen` ends a line that a crash left open.
##
## The records form a tree. The number of its line is a record's entry, and each record follows the one before it,
## except after a `branch` record: the records after it follow the entry it names. A load replays the branch that ends
## at the last record. The event ids, the settings and the cost are the whole file's.
##
## The file keeps the events and messages in plain text, tool output and file contents included, until it is removed.
## The files are kept by a `Storage.Port`: `disk` in the data folder, `memory` for tests.

import Regex from "std/regex"
import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Compaction from "../agent/compaction"
import Images from "../providers/images"
import Spill from "../tools/spill"
import Storage from "storage"

export Storage.Port

EXTENSION = ".jsonl"
## Beside a session file: the model of its last `settings` record, so a list of the sessions need not read the file.
SETTINGS_EXTENSION = ".settings.json"
PROMPT_EXTENSION = ".prompt.json"
## Beside a session file: its title, for the same reason.
TITLE_EXTENSION = ".title.json"
## Beside a session file: when it was archived, for the same reason.
ARCHIVED_EXTENSION = ".archived.json"
## A listing looks this far into a file for the first user message: the lines, and the bytes.
TITLE_LINES = 64
TITLE_BYTES = 262_144
CONTENT = ["user", "queued", "messages", "answer", "compaction", "parked", "parked_set", "pending"]
MAX_LINE_BYTES = Images.RECORD_BYTES
MAX_WRITE_BYTES = 1_048_576
## A node of the tree has this much of its answer.
ANSWER_CHARS = 200

struct Header
  id: String
  cwd: String
  model: String
  created_ms: Int
  ## The saved prompt keeps the model's cached prefix valid after a restart.
  prompt: Optional[Prompt] = none
  ## The model API of the session, by its `FINN_API` name; none in a file made before the choice.
  api: Optional[String] = none
  ## The provider of the session; none in a file made before providers.
  provider: Optional[String] = none
  ## The profile of the session; none is `build`.
  profile: Optional[String] = none
  ## The session that started this one (`Core.Host`); none for a session of its own.
  parent: Optional[String] = none
  ## A retained subagent of its parent: its file lives on disk, so it stays after a server restart; an
  ## ephemeral child's file lives in memory and is gone with the server. None in a file made before retention.
  retained: Bool = false
  ## The parent's effective profile when a child started: its tool ceiling is a snapshot, so a later change of
  ## the parent leaves the child's tools alone, also across a restart. None for a session of its own, and none in
  ## a file made before the ceiling was saved (then the parent's header profile counts).
  ceiling: Optional[String] = none
end

struct Prompt
  base: String = ""
  catalog: String = ""
  skill_config: String = ""
end

struct Logged
  id: Int
  event: Protocol.Event
end

## What a file holds. `open_end` is true when its last line has no end (a crash cut it): `reopen` before an append.
## `users` counts the turns that began, and `open_user` is true when the last one has no `turn_started`.
struct Saved
  header: Header
  events: List[Logged]
  history: List[LLM.Message]
  shown: List[Protocol.Message]
  skipped: Int
  open_end: Bool
  users: Int = 0
  open_user: Bool = false
  ## After the last saved event, the ids up to this one may have gone to events that are not saved; 0 when none.
  reserved: Int = 0
  ## The answer of the last turn so far at its last compaction, which may have folded part of it.
  folded: Optional[Folded] = none
  ## A `stripped` record and no compaction after it.
  stripped: Bool = false
  ## The names that extensions noted in the session (the skills it loaded), in order.
  marks: List[String] = []
  ## The model, the thinking level, the provider and the model API of the last `settings` record: what the session
  ## changed since its header (an older record has no provider and API).
  model: Optional[String] = none
  effort: Optional[String] = none
  provider: Optional[String] = none
  api: Optional[String] = none
  ## The profile of the last `settings` record that names one.
  profile: Optional[String] = none
  ## The name of the last `title` record of the whole file, none before one.
  title: Optional[String] = none
  ## When the last `archived` record of the whole file archived the session; none when it is not archived.
  archived_ms: Optional[Int] = none
  ## The last event id of the whole file, the number of its approval requests and of its turns, and its last `usage`.
  last_id: Int = 0
  approvals: Int = 0
  questions: Int = 0
  turns: Int = 0
  usage: Optional[Protocol.Usage] = none
  ## The output of the commands since the last user message that go to the model before the next one.
  shells: List[String] = []
  ## The wakes that wait for the next user message. A `parked` record adds one; the next user record
  ## (no `source`) carries the ones it takes in its own `parked` field and drops them, so a restart replays
  ## exactly the wakes no user message took yet. Wake records (with `source`) never take any. A `parked_set`
  ## record replaces the list whole, and the `pending` list with it: a branch writes one atomically with its own
  ## record, so the waiting wakes stay with the session and not with the branch history.
  parked: List[Parked] = []
  ## Job wakes queued into an unfinished turn and not yet written as delivered. A `parked` or `parked_set`
  ## record supersedes the matching pending wake, and a user record takes the pending wakes it lists in its
  ## `pending` field (the wakes a `next_turn` turn took from its queue) or with its own `source`. A load folds what
  ## is left into the waiting list: a crash between the queue and the turn's record waits for the next user message.
  pending: List[Parked] = []
  ## Job wakes accepted, including those written as delivered or as a turn's first message.
  job_receipts: List[String] = []
end

## One of the messages that a turn started from together (`next_turn`): its id and what it said.
struct Part
  id: String
  text: String
  images: List[Protocol.ImageInfo] = []
end

## The round that a stop or a failure cut: the number of lines it had added to the turn's (its calls; none if it
## began none) and its thinking.
struct Cut
  size: Int = 0
  thought: String = ""
end

## A wake parked for the next user message: its text and who sent it (`child:ID` or `extension`).
struct Parked
  text: String
  source: String
end

## Where a branch or a copy starts: the entry the next record follows, and the user message it goes back before ("" at
## the end of a turn).
struct Point
  leaf: Int
  text: String = ""
end

## What a `settings` record changes.
struct Choice
  model: String
  effort: Optional[String]
  provider: String
  api: String
  profile: Optional[String] = none
end

## A record of the file: its line number is its entry, `parent` the entry it follows (the session's line for the
## first). `text` is what the tree shows of it; `json` and `line` are kept only for a load or a copy.
struct Record
  at: Int
  kind: String
  parent: Int
  text: String = ""
  json: Optional[JSON.Value] = none
  line: String = ""
end

## The lines of a file as a tree. `start` is the line of the session, `records` every record but the branches by its
## entry, `order` their entries in the file, `branches` the entry each branch line names, and `leaf` the entry the
## next record follows. `lines` and `size` are how much of the file it read.
struct Entries
  header: Header
  start: Int
  records: Map[Int, Record] = {}
  order: List[Int] = []
  branches: Map[Int, Int] = {}
  leaf: Int
  skipped: Int = 0
  lines: Int = 0
  size: Int = 0
end

## What a list of the sessions shows of one file: the model, provider and API of its last `settings` record, and its
## first user message.
struct Listing
  ## The title of the file beside the session, none while it has no name of its own.
  named: Optional[String] = none
  archived_ms: Optional[Int] = none
  model: Optional[String] = none
  provider: Optional[String] = none
  api: Optional[String] = none
  title: String = ""
  ## The whole file was read and holds no message, compaction or output of a tool or command.
  empty: Bool = false
end

## The answer texts of a turn when it was compacted, and the size of the history after: the texts of the messages
## from there on follow them.
struct Folded
  texts: List[String]
  at: Int
end

## A session file: its path in the port that keeps it.
struct Ref
  port: Storage.Port
  path: String
end

def disk() -> Storage.Port = Storage.disk(MAX_LINE_BYTES, MAX_WRITE_BYTES)

def memory(folders: List[String]) -> Storage.Port = Storage.memory(MAX_LINE_BYTES, folders)

def file_of(dir: String, id: String) -> String = "#{dir}/#{id}#{EXTENSION}"

## The saved tool output readable by this session only.
def artifacts(file: Ref) -> Spill.Port
  Spill.Port(save: ->(text) { save_artifact(file, text) }, read: ->(id) { read_artifact(file, id) })
end

## The session files of `dir`, by their extension.
def all(port: Storage.Port, dir: String) -> Result[List[Ref]]
  names = (try port.names.call(dir)).select { |name| name.end_with?(EXTENSION) }
  ok(names.map { |name| Ref(port: port, path: "#{dir}/#{name}") })
end

## Creates the file of a new session (0600).
def create(port: Storage.Port, dir: String, header: Header) -> Result[Ref]
  file = Ref(port: port, path: file_of(dir, header.id))
  fields = {
    "type": JSON.from("session"),
    "id": JSON.from(header.id),
    "cwd": JSON.from(header.cwd),
    "model": JSON.from(header.model),
    "created_ms": JSON.from(header.created_ms),
    "prompt": JSON.from(header.prompt),
    "api": JSON.from(header.api),
    "provider": JSON.from(header.provider),
    "profile": JSON.from(header.profile),
    "parent": JSON.from(header.parent),
    "retained": JSON.from(header.retained),
    "ceiling": JSON.from(header.ceiling),
  }

  try port.create.call(file.path, try line(fields))
  ok(file)
end

## Removes a session file and its sidecars.
def remove(file: Ref) -> Result[Void]
  try file.port.remove.call(file.path)
  _ = file.port.remove.call(settings_file(file.path))
  _ = file.port.remove.call(prompt_file(file.path))
  _ = file.port.remove.call(title_file(file.path))
  _ = file.port.remove.call(archived_file(file.path))
  empty: List[String] = []
  for id in artifact_ids(file).unwrap_or(empty)
    _ = file.port.remove.call(artifact_path(file, id))
  end

  ok()
end

## The size of the file and its time of change.
def changed(file: Ref) -> Result[Storage.Stat] = file.port.stat.call(file.path)

def append_event(file: Ref, logged: Logged) -> Result[Void]
  data = try JSON.parse(Protocol.encode_event(logged.event))
  name = Protocol.event_name(logged.event)
  append(file, {"type": JSON.from("event"), "id": JSON.from(logged.id), "name": JSON.from(name), "data": data})
end

## The message that starts a turn, the first of the turn's history; `typed` is what is shown when not empty (the text
## without what extensions put before it) and `marks` the names they noted. With `shells`, the model's message starts
## with the output of the commands since the last user message, which their `shell_finished` events hold. `source`
## is who sent it when the user did not (`child:ID` or `extension`): a wake is saved with no `typed`. A user's message
## carries the parked wakes it takes in `parked`, which it consumes: the same record both starts the turn and takes
## them, so a restart never takes one twice and never loses one it did not take.
def append_user(
  file: Ref,
  text: String,
  typed: String = "",
  marks: List[String] = [],
  shells: Bool = false,
  source: Optional[String] = none,
  parked: List[Parked] = [],
  pending_taken: List[Parked] = [],
  id: Optional[String] = none,
  parts: List[Part] = [],
  images: List[Images.Attached] = [],
) -> Result[Void]
  fields = {"type": JSON.from("user"), "text": JSON.from(text)}
  for given in option_list(id)
    fields = fields.put("id", JSON.from(given))
  end

  # Several messages that started one turn: the model has them as one text, and the display one item each.
  if parts.size > 1
    fields = fields.put("parts", JSON.array(parts.map { |part| encode_part(part) }))
  end

  if typed != "" and typed != text
    fields = fields.put("typed", JSON.from(typed))
  end

  if shells
    fields = fields.put("shells", JSON.from(true))
  end

  for sent in option_list(source)
    fields = fields.put("source", JSON.from(sent))
  end

  if not parked.empty?
    fields = fields.put("parked", JSON.array(parked.map { |p| encode_parked(p) }))
  end

  if not pending_taken.empty?
    fields = fields.put("pending", JSON.array(pending_taken.map { |p| encode_parked(p) }))
  end

  # The images go last, so that the first bytes of the line, which the list of sessions reads, hold the text.
  fields = with_marks(fields, marks)
  if not images.empty?
    fields = fields.put("images", JSON.array(images.map { |image| encode_image(image) }))
  end

  append(file, fields)
end

## A wake that waits for the next user message. The `message_queued` event the clients see is saved separately;
## this record is written first, so a crash between the two leaves at most an extra parked wake, never a lost one.
def append_parked(file: Ref, text: String, source: String) -> Result[Void]
  append(file, {"type": JSON.from("parked"), "text": JSON.from(text), "source": JSON.from(source)})
end

## A message sent during a turn, once the turn read it: shown as a user message that starts no turn, with who sent it
## when the user did not (`child:ID` or `extension`). The history has it in the `messages` record that follows.
def append_queued(
  file: Ref,
  text: String,
  source: Optional[String] = none,
  id: Optional[String] = none,
  images: List[Protocol.ImageInfo] = [],
) -> Result[Void]
  fields = {"type": JSON.from("queued"), "text": JSON.from(text)}
  for given in option_list(id)
    fields = fields.put("id", JSON.from(given))
  end

  for sent in option_list(source)
    fields = fields.put("source", JSON.from(sent))
  end

  if not images.empty?
    fields = fields.put("images", JSON.from(images))
  end

  append(file, fields)
end

## Saves a job wake in a running turn before its sender is acknowledged.
def append_pending(file: Ref, text: String, source: String) -> Result[Void]
  append(file, {"type": JSON.from("pending"), "text": JSON.from(text), "source": JSON.from(source)})
end

## The messages a round added to the history, in one record so that a call never goes without its result, with the
## names extensions noted in the round. `cut` is what a stop or a failure left of the round whose text this record keeps
## (it has no calls or thinking of its own); an older Finn reads the record without it and shows the text after the call.
def append_messages(
  file: Ref,
  messages: List[LLM.Message],
  marks: List[String] = [],
  cut: Optional[Cut] = none,
) -> Result[Void]
  fields = {"type": JSON.from("messages"), "messages": JSON.array(messages.map { |m| encode_message(m) })}
  for left in option_list(cut)
    cut_fields = {"size": JSON.from(left.size), "thought": JSON.from(left.thought)}
    fields = fields.put("cut", JSON.object(cut_fields))
  end

  append(file, with_marks(fields, marks))
end

## Ids up to `until` may go to events that are not saved (deltas), so a restart starts after them. A saved event
## after it ends the reservation.
def append_reserved(file: Ref, until: Int) -> Result[Void]
  append(file, {"type": JSON.from("ids"), "until": JSON.from(until)})
end

## A compaction of the history as the records before it left it, with the answer texts of the running turn so far.
def append_compaction(file: Ref, compaction: Compaction.Compaction, answer: List[String]) -> Result[Void]
  append(
    file,
    {
      "type": JSON.from("compaction"),
      "from": JSON.from(compaction.from),
      "to": JSON.from(compaction.to),
      "summary": JSON.from(compaction.summary),
      "answer": JSON.from(answer),
      "strip_thinking": JSON.from(compaction.strip_thinking),
    },
  )
end

## From now until the next compaction the session's Anthropic requests go without thinking blocks.
def append_stripped(file: Ref) -> Result[Void] = append(file, {"type": JSON.from("stripped")})

## The model and thinking level the session uses from now on, also in the file beside it (0600, replaced whole). The
## record goes first: the session restores from it, and the side file only feeds the list of the sessions, so a side
## file that cannot be written leaves the list with the model before while the change holds.
def append_settings(file: Ref, settings: Choice) -> Result[Void]
  chosen = {
    "model": JSON.from(settings.model),
    "provider": JSON.from(settings.provider),
    "api": JSON.from(settings.api),
  }

  fields = chosen.put("type", JSON.from("settings")).put("effort", JSON.from(settings.effort))
  try append(file, fields.put("profile", JSON.from(settings.profile)))
  _ = file.port.replace.call(settings_file(file.path), JSON.encode(JSON.object(chosen)))
  ok()
end

## The name of the session in the lists, also in the file beside it (replaced whole, like the model's). It belongs to
## the whole file, whatever branch the session is on. The record goes first, and a failed side file is an error too, so
## no one is told of a title that the lists do not show; a load writes the side file again from the record.
def append_title(file: Ref, title: String) -> Result[Void]
  try append(file, {"type": JSON.from("title"), "title": JSON.from(title)})
  write_title(file, title)
end

def write_title(file: Ref, title: String) -> Result[Void]
  file.port.replace.call(title_file(file.path), JSON.encode(JSON.object({"title": JSON.from(title)})))
end

## Archives the session at `at` or, with none, restores it; the state is the whole file's, as the title is. The side
## file goes first: a list reads it again when the session file grows, so the record makes the new state seen.
def append_archived(file: Ref, at: Optional[Int]) -> Result[Void]
  before = side_archived(file)
  try write_archived(file, at)
  written = append(file, {"type": JSON.from("archived"), "at_ms": JSON.from(at)})
  if not written.ok?
    _ = write_archived(file, before)
  end

  written
end

def save_prompt(file: Ref, prompt: Prompt) -> Result[Void]
  text = JSON.encode(JSON.from(prompt))
  return error("a prompt of #{text.bytesize} bytes is over #{MAX_LINE_BYTES}") if text.bytesize > MAX_LINE_BYTES

  _ = try changed(file)
  file.port.replace.call(prompt_file(file.path), text)
end

## The answer of a turn, as a client draws it.
def append_answer(file: Ref, text: String) -> Result[Void]
  append(file, {"type": JSON.from("answer"), "text": JSON.from(text)})
end

def reopen(file: Ref) -> Result[Void] = write(file, "\n")

## From now on the records follow entry `leaf`, a `Point` of the file. The branch takes event id `until`, so a client
## that saw an id before it gets `resync`, after a restart too. With `snapshot`, the same write carries a `parked_set`
## record with the waiting wakes, so a crash leaves the old branch with the old list or the new branch with the new
## one, never the new branch without them.
def append_branch(file: Ref, leaf: Int, until: Int, snapshot: Optional[List[Parked]] = none) -> Result[Void]
  branch = try line({"type": JSON.from("branch"), "parent": JSON.from(leaf)})
  text = branch + try line({"type": JSON.from("ids"), "until": JSON.from(until)})
  for waiting in option_list(snapshot)
    parked = JSON.array(waiting.map { |p| encode_parked(p) })
    text = text + try line({"type": JSON.from("parked_set"), "parked": parked})
  end

  write(file, text)
end

## The tree of the file, reading only the lines after those `known` read when the file grew since: the session's
## file only grows, and only its session writes it. A last line with no newline yet is left for a later read.
def entries(file: Ref, known: Optional[Entries] = none) -> Result[Entries]
  for old in option_list(known)
    size = (try changed(file)).size
    return ok(old) if old.size == size
  end

  read = try file.port.read.call(file.path)
  for old in option_list(known)
    if old.size < read.size
      added = ended(read.lines.drop(old.lines), read.size - old.size)
      return ok(extended(old, added, false).with(size: old.size + bytes_of(added)))
    end
  end

  lines = ended(read.lines, read.size)
  ok((try entries_of(file.path, lines, false)).with(size: bytes_of(lines)))
end

## The user messages of every branch.
def tree(entries: Entries) -> Protocol.SessionTree = Protocol.SessionTree(nodes: turns(entries))

## Where a branch from `entry` starts: before it when it is a user message, at it when it ends a turn (`last` of the
## tree) or is the session's first line; the end of the current branch when none.
def point(entries: Entries, entry: Optional[Int]) -> Result[Point]
  return ok(Point(leaf: entries.leaf)) if entry.none?

  at = entry.unwrap!
  return ok(Point(leaf: at)) if at == entries.start

  for turn in turns(entries)
    return ok(Point(leaf: entries.records[at].parent, text: turn.text)) if turn.id == at
    return ok(Point(leaf: at)) if turn.last == at
  end

  error("no turn starts or ends at entry #{at}", kind: Protocol.KIND_INVALID)
end

## A new session file of `header` (0600) with the records of the branch that ends at `leaf`. Waiting wakes stay
## with the original session: `parked`, `parked_set` and `pending` records are left out, so the copy starts with
## none (nor is it archived), and a job `source` on a kept `user`/`queued` record (or in its wake lists) is dropped
## with them: job ids are per session, so a receipt rebuilt from it would swallow the copy's own first job note. A copy
## that fails is removed.
def copy(file: Ref, dir: String, header: Header, leaf: Int) -> Result[Ref]
  entries = try read_entries(file)
  return error("no entry #{leaf}", kind: Protocol.KIND_INVALID) if not entry?(entries, leaf)

  created = try create(file.port, dir, header)
  kept = branch(entries, leaf).select { |record| not NOT_COPIED.include?(record.kind) }

  text = kept.map { |record| "#{copied_line(record)}\n" }.join("")
  written = copied_content(file, created, text)
  if written.ok?
    # The name belongs to the whole file, so a fork from an earlier entry keeps it too.
    for named in option_list(last_title(entries))
      written = append_title(created, named)
    end
  end

  if not written.ok?
    _ = remove(created)
  end

  try written
  ok(created)
end

## The model from the file beside the session's, and the first user message from the first TITLE_LINES lines in the
## first TITLE_BYTES bytes (none when its line does not end in them).
def listing(file: Ref) -> Result[Listing]
  head = try file.port.head.call(file.path, TITLE_BYTES)
  start = decoded(head)
  title = first_user(start)
  side = side_settings(file)
  ok(
    Listing(
      named: side_field(
        JSON.parse(file.port.read_text.call(title_file(file.path)).unwrap_or("")).unwrap_or(JSON.object({})),
        "title",
      ),
      archived_ms: side_archived(file),
      model: side_field(side, "model"),
      provider: side_field(side, "provider"),
      api: side_field(side, "api"),
      title: title,
      empty: head.size < TITLE_BYTES and not content?(start),
    ),
  )
end

## What the turn shows after `event`: a tool call adds its line, which its end completes (without its output and diff,
## which a history of many calls cannot carry), and a turn that did not end as asked adds how it ended, with the error
## that `events`, the ones before it, tell of the turn.
def shown_after(
  shown: List[Protocol.Message],
  event: Protocol.Event,
  events: List[Logged] = [],
) -> List[Protocol.Message]
  case event
    Protocol.Event.ToolStarted(started) ->
      shown.push(Protocol.Message(role: Protocol.Role.Assistant, text: "", tool: some(started)))
    Protocol.Event.ToolFinished(done) ->
      # The call is among the last lines, the tool calls of the round that runs.
      i = shown.size - 1
      while i >= 0 and shown[i].tool.some?
        if shown[i].tool.unwrap!.call_id == done.call_id and shown[i].tool.unwrap!.session == done.session
          return shown.set(i, shown[i].with(done: some(done.with(output: none, diff: none))))
        end

        i = i - 1
      end

      shown
    Protocol.Event.TurnFinished(finished) if finished.stop_reason != Protocol.StopReason.EndTurn ->
      stop = finished.with(history_size: none)
      failure: Optional[Protocol.Failure] = none
      if finished.stop_reason == Protocol.StopReason.Other("error")
        failure = turn_failure(events)
      end

      shown.push(Protocol.Message(role: Protocol.Role.Assistant, text: "", stop: some(stop), failure: failure))
    _ -> shown
  end
end

## The last error of the turn that the events end in, the one a failed turn ends with; a dropped message is no turn's.
def turn_failure(events: List[Logged]) -> Optional[Protocol.Failure]
  at = events.size - 1
  while at >= 0
    case events[at].event
      Protocol.Event.TurnStarted(_) -> return none
      Protocol.Event.Error(failure) if failure.kind != Protocol.KIND_QUEUE_DROPPED -> return some(failure)
      _ -> nil
    end

    at = at - 1
  end

  none
end

## What the turn shows after a round of the model: its thinking goes before the tool calls it made, the last lines,
## else at the end, and what it said before them (its text, which the turn's answer holds too) is the `lead` of the
## first of them.
def with_thinking(shown: List[Protocol.Message], messages: List[LLM.Message]) -> List[Protocol.Message]
  assistant = messages.select { |m| m.role == LLM.Role.Assistant }
  thought: List[Protocol.Message] = []
  calls: List[String] = []
  said = ""
  for block in assistant.flat_map { |m| m.content }
    case block
      LLM.Block.Thinking(part) if not part.text.strip.empty? ->
        thought = thought.push(Protocol.Message(role: Protocol.Role.Assistant, text: part.text, thinking: true))
      LLM.Block.ToolUse(call) -> calls = calls.push(call.id)
      LLM.Block.Text(part) -> said = "#{said}#{part.text}"
      _ -> nil
    end
  end

  return shown if thought.empty? and (blank?(said) or calls.empty?)

  # A round begins at its first call of its own. The lines of a child session (a subagent's calls, which may come late
  # and carry ids like the parent's) are passed over, never taken for the round's own; a line already taken ends it.
  at = shown.size
  claimed: List[String] = []
  line = shown.size
  while line > 0
    tool = shown[line - 1].tool
    break if tool.none?

    if tool.unwrap!.session.none?
      id = tool.unwrap!.call_id
      break if not of_round?(calls, id) or claimed.include?(id)

      claimed = claimed.push(id)
      at = line - 1
    end

    line = line - 1
  end

  round = shown.drop(at)
  if not blank?(said)
    round = led_first(round, said)
  end

  shown.take(at) + thought + round
end

## The lines of a round that a stop or a failure cut, as `with_thinking` shows one that ended: its thinking before its
## first call of its own and its text as the lead of that call. The round is the last `left.size` lines, the same live
## and on load.
def with_cut(shown: List[Protocol.Message], left: Cut, text: String) -> List[Protocol.Message]
  start = [shown.size - left.size, turn_start(shown)].max.unwrap!
  round = led_first(shown.drop(start), text)
  place = round.size
  for at in (0...round.size).to_a
    if own?(round[at])
      place = at
      break
    end
  end

  lines = shown.take(start) + round.take(place)
  if not left.thought.strip.empty?
    lines = lines.push(Protocol.Message(role: Protocol.Role.Assistant, text: left.thought, thinking: true))
  end

  lines + round.drop(place)
end

# The place after the last user line: a round is never taken from before it, whatever size a file gives it.
def turn_start(shown: List[Protocol.Message]) -> Int
  at = shown.size
  while at > 0
    return at if shown[at - 1].role == Protocol.Role.User

    at = at - 1
  end

  0
end

## Whether a text is nothing to show (empty or only blank): it is no lead and no piece of the answer.
def blank?(text: String) -> Bool = text.strip.empty?

## The first line of a file: the session, without reading the rest.
def header(file: Ref) -> Result[Header] = decode_header(try JSON.parse(try file.port.first_line.call(file.path)))

## The branch that ends at `leaf`, a `Point` of the file; the current one when none.
def load(file: Ref, leaf: Optional[Int] = none) -> Result[Saved]
  read = try file.port.read.call(file.path)
  entries = try entries_of(file.path, read.lines, true)
  end_at = leaf.unwrap_or(entries.leaf)
  return error("no entry #{end_at}", kind: Protocol.KIND_INVALID) if not entry?(entries, end_at)

  header = entries.header
  for prompt in option_list(saved_prompt(file))
    header = header.with(prompt: some(prompt))
  end

  saved = Saved(
    header: header,
    events: [],
    history: [],
    shown: [],
    skipped: entries.skipped,
    open_end: read.size != bytes_of(read.lines),
  )

  for record in branch(entries, end_at)
    case added(saved, json_of(record))
      ok(next_saved) -> saved = next_saved
      error(_) -> saved = saved.with(skipped: saved.skipped + 1)
    end
  end

  whole = totals(saved, entries)
  for title in option_list(whole.title)
    if side_field(side_json(file, title_file(file.path)), "title") != some(title)
      _ = write_title(file, title)
    end
  end

  if side_archived(file) != whole.archived_ms
    _ = write_archived(file, whole.archived_ms)
  end

  ok(whole)
end

## Only user attachments on the current branch, including those before a compaction. Do not replay
## the whole session or refresh its side files just to serve an image.
def user_image(file: Ref, digest: String) -> Result[LLM.ImagePart]
  entries = try read_entries(file)
  for record in branch(entries, entries.leaf)
    next if record.kind != "user"

    for image in attached_of(json_of(record))
      return ok(image.part) if Images.digest(image.part) == some(digest)
    end
  end

  error("image not found")
end

## The records of the branch the file is on now, in order, as JSON.
def branch_records(file: Ref) -> Result[List[JSON.Value]]
  entries = try read_entries(file)
  ok(branch(entries, entries.leaf).map { |record| json_of(record) })
end

## The text of a user message after the output of the commands before it.
def with_shells(shells: List[String], text: String) -> String = (shells + [text]).join("\n\n")

## A command's output as the model gets it, before the next user message.
def shell_context(finished: Protocol.ShellFinished) -> String
  output = finished.output
  if output.strip.empty?
    output = "(no output)"
  end

  "The user ran `#{finished.command}` in the session folder:\n```\n#{output}\n```"
end

def encode_message(message: LLM.Message) -> JSON.Value
  role = case message.role
    LLM.Role.User -> "user"
    LLM.Role.Assistant -> "assistant"
  end

  JSON.object({"role": JSON.from(role), "content": JSON.array(message.content.map { |b| encode_block(b) })})
end

def decode_message(json: JSON.Value) -> Result[LLM.Message]
  role = try role_of(try field(json, "role"))

  content: List[LLM.Block] = []
  for item in try JSON.list(try JSON.get(json, "content"))
    content = content.push(try decode_block(item))
  end

  ok(LLM.Message(role: role, content: content))
end

## What a record says of its images: the type, the size and the name.
def infos_of(json: JSON.Value) -> List[Protocol.ImageInfo]
  case JSON.get(json, "images")
    ok(value) ->
      case JSON.decode(value, List[Protocol.ImageInfo])
        ok(infos) -> infos
        error(_) -> attached_of(json).map { |image| Images.info(image) }
      end

    error(_) -> []
  end
end

private

USER_TEXT = /\A\{"type":"user","text":("(?:[^"\\]|\\.)*")/
ARTIFACT_SUFFIX = ".tool-"
ARTIFACT_BYTES = 1_048_576
ARTIFACT_COUNT = 256
## The job receipts a load remembers, oldest dropped past this many (as `receipt_of` of `turn.agc` keeps live).
JOB_RECEIPTS_MAX = 1024
NOT_COPIED = ["parked", "parked_set", "pending", "archived"]

struct Settings
  model: Optional[String] = none
  effort: Optional[String] = none
  provider: Optional[String] = none
  api: Optional[String] = none
  profile: Optional[String] = none
end

def artifact_path(file: Ref, id: String) -> String = "#{file.path}#{ARTIFACT_SUFFIX}#{id}"

def artifact_id?(id: String) -> Bool = id.length == 64 and id.split("").all? { |c| "0123456789abcdef".include?(c) }

def artifact_ids(file: Ref) -> Result[List[String]]
  parts = file.path.split("/")
  dir = parts.take(parts.size - 1).join("/")
  prefix = "#{parts.last}#{ARTIFACT_SUFFIX}"
  names = try file.port.names.call(dir)
  ok(
    names.select { |n| n.start_with?(prefix) }
      .map { |n| n.slice(prefix.length, n.length - prefix.length) }
      .select(&artifact_id?),
  )
end

def save_artifact(file: Ref, text: String) -> Result[String]
  return error("tool output exceeds the artifact size limit") if text.bytesize > ARTIFACT_BYTES

  id = OpenSSL.Digest.sha256_hexdigest(text.bytes)
  path = artifact_path(file, id)
  return ok(id) if file.port.stat.call(path).ok?

  return error("the session's tool artifact quota is full") if (try artifact_ids(file)).size >= ARTIFACT_COUNT

  try file.port.create.call(path, text)
  ok(id)
end

def read_artifact(file: Ref, id: String) -> Result[String]
  return error("invalid tool output artifact ID") if not artifact_id?(id)

  path = artifact_path(file, id)
  case file.port.stat.call(path)
    ok(info) if info.size <= ARTIFACT_BYTES -> file.port.read_text.call(path)
    _ -> error("tool output artifact is not available in this session")
  end
end

def copied_content(source: Ref, target: Ref, text: String) -> Result[Void]
  for id in try artifact_ids(source)
    if text.include?(id)
      content = try read_artifact(source, id)
      try target.port.create.call(artifact_path(target, id), content)
    end
  end

  write(target, text)
end

def last_title(entries: Entries) -> Optional[String]
  title: Optional[String] = none
  for at in entries.order
    record = entries.records[at]
    if record.kind == "title"
      title = optional_string(json_of(record), "title").map { |named| some(named) }.unwrap_or(title)
    end
  end

  title
end

# Every record of the file with its JSON and its line, for a load or a copy.
def read_entries(file: Ref) -> Result[Entries]
  entries_of(file.path, (try file.port.read.call(file.path)).lines, true)
end

# A line that does not parse, has no `type` or is a branch to an entry that is not before it is skipped. Without
# `whole`, a record keeps only its `text`.
def entries_of(path: String, lines: List[String], whole: Bool) -> Result[Entries]
  skipped = 0
  for at in 0...lines.size
    next if lines[at].empty?

    case JSON.parse(lines[at])
      ok(json) ->
        header = try decode_header(json)
        started = Entries(header: header, start: at, leaf: at, skipped: skipped, lines: at + 1)
        return ok(extended(started, lines.drop(at + 1), whole))
      error(_) -> skipped = skipped + 1
    end
  end

  error("#{path}: no session record")
end

# The entries with the lines that follow the ones they read.
def extended(entries: Entries, lines: List[String], whole: Bool) -> Entries
  records = entries.records
  order = entries.order
  branches = entries.branches
  leaf = entries.leaf
  skipped = entries.skipped
  for i in 0...lines.size
    at = entries.lines + i
    text = lines[i]
    next if text.empty?

    case JSON.parse(text)
      ok(json) ->
        kind = field(json, "type").unwrap_or("")
        target = branch_target(json, at, entries.start, records, branches)
        if kind == "branch" and target.some?
          leaf = target.unwrap!
          branches = branches.put(at, leaf)
        elsif kind != "" and kind != "branch"
          record = Record(at: at, kind: kind, parent: leaf, text: record_text(kind, json))
          if whole
            record = record.with(json: some(json), line: text)
          end

          records = records.put(at, record)
          order = order.push(at)
          leaf = at
        else
          skipped = skipped + 1
        end

      error(_) -> skipped = skipped + 1
    end
  end

  entries.with(
    records: records,
    order: order,
    branches: branches,
    leaf: leaf,
    skipped: skipped,
    lines: entries.lines + lines.size,
  )
end

# The lines that end in a newline, of lines that take `bytes` with their newlines.
def ended(lines: List[String], bytes: Int) -> List[String]
  return lines if bytes_of(lines) == bytes

  lines.take(lines.size - 1)
end

def clipped(text: String) -> String = text.slice(0, [text.length, ANSWER_CHARS].min.unwrap!)

def bytes_of(lines: List[String]) -> Int = lines.map { |text| text.bytesize + 1 }.sum

# What the tree keeps of a record: the text of a user message (a branch puts it back in the editor), the first line
# of an answer cut to ANSWER_CHARS, the name of an event.
def record_text(kind: String, json: JSON.Value) -> String
  case kind
    "user" -> optional_string(json, "typed").unwrap_or(field(json, "text").unwrap_or(""))
    "answer" -> clipped(field(json, "text").unwrap_or("").split("\n")[0])
    "event" -> field(json, "name").unwrap_or("")
    _ -> ""
  end
end

# The entry a branch record names, before it; a branch to a branch is to the entry that one names.
def branch_target(
  json: JSON.Value,
  at: Int,
  start: Int,
  records: Map[Int, Record],
  branches: Map[Int, Int],
) -> Optional[Int]
  parent = JSON.int(JSON.get(json, "parent").unwrap_or(JSON.null())).unwrap_or(-1)
  return none if parent >= at
  return some(parent) if parent == start or records.has_key?(parent)

  branches.get(parent)
end

def entry?(entries: Entries, at: Int) -> Bool = at == entries.start or entries.records.has_key?(at)

def json_of(record: Record) -> JSON.Value = record.json.unwrap_or(JSON.null())

# The records from the session's line to `leaf`, in order.
def branch(entries: Entries, leaf: Int) -> List[Record]
  out: List[Record] = []
  at = leaf
  while at != entries.start
    record = entries.records[at]
    out = out.push(record)
    at = record.parent
  end

  out.reverse
end

# The event ids, the settings and the cost of every branch: ids and approval ids are never given twice, and the model,
# the effort and the cost are the session's whatever branch it is on.
def totals(saved: Saved, entries: Entries) -> Saved
  last_id = 0
  reserved = 0
  approvals = 0
  questions = 0
  users = 0
  started = 0
  usage: Optional[JSON.Value] = none
  settings = Settings()
  title: Optional[String] = none
  archived_ms: Optional[Int] = none
  for at in entries.order
    record = entries.records[at]
    case record.kind
      "event" ->
        name = field(json_of(record), "name").unwrap_or("")
        if Protocol.parse_kind(name).ok?
          last_id = [
            last_id,
            JSON.int(JSON.get(json_of(record), "id").unwrap_or(JSON.null())).unwrap_or(0),
          ].max.unwrap!

          reserved = 0
        end

        if name == "approval_requested"
          approvals = approvals + 1
        end

        if name == "question_asked"
          questions = questions + 1
        end

        if name == "turn_started"
          started = started + 1
        end

        if name == "usage"
          usage = some(json_of(record))
        end

      "user" -> users = users + 1
      "ids" -> reserved = JSON.int(JSON.get(json_of(record), "until").unwrap_or(JSON.null())).unwrap_or(reserved)
      "settings" -> settings = settings_of(json_of(record)).unwrap_or(settings)
      "title" -> title = optional_string(json_of(record), "title").map { |named| some(named) }.unwrap_or(title)
      "archived" -> archived_ms = optional_int(json_of(record), "at_ms")
      _ -> nil
    end
  end

  saved.with(
    title: title,
    archived_ms: archived_ms,
    last_id: last_id,
    reserved: reserved,
    approvals: approvals,
    questions: questions,
    turns: [users, started].max.unwrap!,
    usage: usage_of(usage),
    model: settings.model,
    effort: settings.effort,
    provider: settings.provider,
    api: settings.api,
    profile: settings.profile,
  )
end

def usage_of(json: Optional[JSON.Value]) -> Optional[Protocol.Usage]
  for record in option_list(json)
    data = JSON.encode(JSON.get(record, "data").unwrap_or(JSON.null()))
    case Protocol.decode_event("usage", data)
      ok(Protocol.Event.Usage(usage)) -> return some(usage)
      _ -> nil
    end
  end

  none
end

# The user messages as the nodes of a tree: the message before each on its branch, and the entry that ends its turn
# (its `turn_finished`, so records that follow it later do not move it).
def turns(entries: Entries) -> List[Protocol.TreeNode]
  children: Map[Int, List[Int]] = {}
  for at in entries.order
    parent = entries.records[at].parent
    children = children.put(parent, children.get(parent, []).push(at))
  end

  active = Set.new(branch(entries, entries.leaf).map { |record| record.at })
  users = entries.order.select { |at| entries.records[at].kind == "user" }
  users.map { |at| node(entries, children, active, at) }
end

def node(entries: Entries, children: Map[Int, List[Int]], active: Set[Int], at: Int) -> Protocol.TreeNode
  record = entries.records[at]
  last = at
  answer = ""
  while true
    following = children.get(last, []).select { |child| entries.records[child].kind != "user" }
    break if following.size != 1

    last = following[0]
    if entries.records[last].kind == "answer"
      answer = entries.records[last].text
    end

    break if entries.records[last].kind == "event" and entries.records[last].text == "turn_finished"
  end

  Protocol.TreeNode(
    id: at,
    parent: user_before(entries, record.parent),
    text: record.text,
    answer: answer,
    last: last,
    active: active.include?(at),
  )
end

def user_before(entries: Entries, from: Int) -> Optional[Int]
  at = from
  while at != entries.start
    record = entries.records[at]
    return some(at) if record.kind == "user"

    at = record.parent
  end

  none
end

# The text of bytes that may end inside a character; a byte that is not UTF-8 becomes U+FFFD, line by line, so one bad
# byte spoils only its character.
def decoded(bytes: Bytes) -> String
  # The read may cut the last character (at most 3 of its bytes).
  for cut in 0..3
    case String.from_bytes(bytes.take([bytes.size - cut, 0].max.unwrap!))
      ok(text) -> return text
      error(_) -> nil
    end
  end

  # latin-1 maps each byte to one character and back, so it finds the lines without decoding them.
  lines = bytes.decode("latin-1").unwrap_or("").split("\n")
  lines.map { |line| utf8_line(line.encode("latin-1").unwrap_or("".bytes)) }.join("\n")
end

def utf8_line(bytes: Bytes) -> String
  case String.from_bytes(bytes)
    ok(text) -> text
    error(_) -> replaced(bytes)
  end
end

# Each complete UTF-8 sequence as its character, anything else as U+FFFD for one byte.
def replaced(bytes: Bytes) -> String
  out: List[String] = []
  at = 0
  while at < bytes.size
    size = sequence_size(bytes[at])
    case String.from_bytes(bytes.slice(at, [size, bytes.size - at].min.unwrap!))
      ok(text) if size > 0 ->
        out = out.push(text)
        at = at + size
      _ ->
        out = out.push(String.from_code(0xfffd))
        at = at + 1
    end
  end

  out.join("")
end

def sequence_size(lead: Int) -> Int
  return 1 if lead < 0x80
  return 2 if lead >= 0xc2 and lead < 0xe0
  return 3 if lead >= 0xe0 and lead < 0xf0
  return 4 if lead >= 0xf0 and lead < 0xf5

  0
end

# Whether the records after the header hold a message, a compaction, or the output of a tool or a `!` command.
def content?(start: String) -> Bool
  for text in start.split("\n").drop(1)
    next if text.strip.empty?

    case JSON.parse(text)
      ok(json) ->
        kind = field(json, "type").unwrap_or("")
        return true if CONTENT.include?(kind)

        name = field(json, "name").unwrap_or("")
        return true if kind == "event" and (name.start_with?("tool_") or name.start_with?("shell_"))
      error(_) -> nil
    end
  end

  false
end

def first_user(start: String) -> String
  for text in start.split("\n").take(TITLE_LINES)
    next if not text.include?("\"user\"")

    case JSON.parse(text)
      ok(json) if field(json, "type") == ok("user") -> return field(json, "text").unwrap_or("")
      ok(_) -> nil
      error(_) ->
        # A line cut by the read: a message with images is long, and its text comes first.
        case Regex.match(text, USER_TEXT)
          ok(found) -> return JSON.string(JSON.parse(found.groups[1].text).unwrap_or(JSON.null())).unwrap_or("")
          error(_) -> nil
        end
    end
  end

  ""
end

# A line longer than a load reads is refused.
def line(fields: Map[String, JSON.Value]) -> Result[String]
  text = "#{JSON.encode(JSON.object(fields))}\n"
  return error("a record of #{text.bytesize} bytes is over #{MAX_LINE_BYTES}") if text.bytesize > MAX_LINE_BYTES

  ok(text)
end

def append(file: Ref, fields: Map[String, JSON.Value]) -> Result[Void] = write(file, try line(fields))

def write(file: Ref, text: String) -> Result[Void] = file.port.append.call(file.path, text)

def field(json: JSON.Value, key: String) -> Result[String] = JSON.string(try JSON.get(json, key))

def decode_header(json: JSON.Value) -> Result[Header]
  return error("the first record is not the session") if try field(json, "type") != "session"

  ok(
    Header(
      id: try field(json, "id"),
      cwd: try field(json, "cwd"),
      model: try field(json, "model"),
      created_ms: created_ms_of(json),
      prompt: decoded_prompt(JSON.get(json, "prompt")),
      api: optional_string(json, "api"),
      provider: optional_string(json, "provider"),
      profile: optional_string(json, "profile"),
      parent: optional_string(json, "parent"),
      retained: JSON.bool(JSON.get(json, "retained").unwrap_or(JSON.from(false))).unwrap_or(false),
      ceiling: optional_string(json, "ceiling"),
    ),
  )
end

# A session of an early version has no time: it counts as the oldest.
def created_ms_of(json: JSON.Value) -> Int
  case JSON.get(json, "created_ms")
    ok(value) -> JSON.int(value).unwrap_or(0)
    error(_) -> 0
  end
end

def added(saved: Saved, json: JSON.Value) -> Result[Saved]
  kind = try field(json, "type")
  case kind
    "event" ->
      event = try Protocol.decode_event(try field(json, "name"), JSON.encode(try JSON.get(json, "data")))
      logged = Logged(id: try JSON.int(try JSON.get(json, "id")), event: event)
      started = Protocol.event_kind(event) == Protocol.EventKind.TurnStarted
      shells = saved.shells
      case event
        Protocol.Event.ShellFinished(finished) if finished.context -> shells = shells.push(shell_context(finished))
        _ -> nil
      end

      events = saved.events.push(logged)
      shown = shown_after(saved.shown, event, saved.events)
      ok(
        saved.with(
          events: events,
          shown: shown,
          open_user: saved.open_user and not started,
          reserved: 0,
          shells: shells,
        ),
      )
    "user" ->
      text = try field(json, "text")
      shown_items = [
        Protocol.Message(
          role: Protocol.Role.User,
          text: optional_string(json, "typed").unwrap_or(text),
          id: optional_string(json, "id"),
          images: infos_of(json),
        ),
      ]

      parts = parts_of(json)
      for at in (0...parts.size).to_a
        item = Protocol.Message(
          role: Protocol.Role.User,
          text: parts[at].text,
          id: some(parts[at].id),
          queued: at > 0,
          images: parts[at].images,
        )

        if at == 0
          shown_items = [item]
        else
          shown_items = shown_items.push(item)
        end
      end

      if JSON.bool(JSON.get(json, "shells").unwrap_or(JSON.from(false))).unwrap_or(false)
        text = with_shells(saved.shells, text)
      end

      message = LLM.Message(role: LLM.Role.User, content: Images.blocks(text, attached_of(json)))
      users = saved.users + 1
      parked = saved.parked
      # A user's message (no `source`) takes the parked wakes its own `parked` field names, atomically with
      # starting its turn; a wake's message (with `source`) takes none. An old record without `parked` takes
      # all of them when it is a user's, which is all of them then too since only new records park any.
      if optional_string(json, "source").none?
        taken = wakes_of(json, "parked")
        if JSON.get(json, "parked").ok?
          parked = saved.parked.drop(taken.size)
        else
          parked = []
        end
      end

      pending = saved.pending
      for wake in wakes_of(json, "parked")
        pending = without_pending(pending, wake)
      end

      for wake in wakes_of(json, "pending")
        pending = without_pending(pending, wake)
      end

      for sent in option_list(optional_string(json, "source"))
        for wake in pending
          if wake.source == sent
            pending = without_pending(pending, wake)
            break
          end
        end
      end

      ok(
        saved.with(
          history: saved.history.push(message),
          shown: saved.shown + shown_items,
          users: users,
          open_user: true,
          folded: none,
          marks: saved.marks + marks_of(json),
          shells: [],
          parked: parked,
          pending: pending,
          job_receipts: receipts(saved.job_receipts, optional_string(json, "source")),
        ),
      )
    "parked" ->
      parked = Parked(text: try field(json, "text"), source: try field(json, "source"))
      ok(
        saved.with(
          parked: saved.parked.push(parked),
          pending: without_pending(saved.pending, parked),
          job_receipts: receipts(saved.job_receipts, some(parked.source)),
        ),
      )
    "parked_set" ->
      waiting = try parked_list_of(json)
      known = saved.job_receipts
      for wake in waiting
        known = receipts(known, some(wake.source))
      end

      # The snapshot is the whole live waiting list, so it replaces the `pending` wakes before it as well: one a
      # turn already took in its own user record is not waiting, and a load folds `pending` into the waiting list.
      cleared: List[Parked] = []
      ok(saved.with(parked: waiting, pending: cleared, job_receipts: known))
    "pending" ->
      wake = Parked(text: try field(json, "text"), source: try field(json, "source"))
      ok(saved.with(pending: saved.pending.push(wake), job_receipts: receipts(saved.job_receipts, some(wake.source))))
    "queued" ->
      shown = Protocol.Message(
        role: Protocol.Role.User,
        text: try field(json, "text"),
        id: optional_string(json, "id"),
        queued: true,
        images: infos_of(json),
      )

      text = try field(json, "text")
      source = optional_string(json, "source")
      pending = saved.pending
      for wake in saved.pending
        if wake.text == text and some(wake.source) == source
          pending = without_pending(pending, wake)
          break
        end
      end

      ok(
        saved.with(
          shown: saved.shown.push(shown),
          pending: pending,
          job_receipts: receipts(saved.job_receipts, source),
        ),
      )
    "messages" ->
      messages: List[LLM.Message] = []
      for item in try JSON.list(try JSON.get(json, "messages"))
        messages = messages.push(try decode_message(item))
      end

      shown = with_thinking(saved.shown, messages)
      for left in option_list(cut_of(json))
        shown = with_cut(shown, left, texts_of(messages))
      end

      ok(saved.with(history: saved.history + messages, shown: shown, marks: saved.marks + marks_of(json)))
    "compaction" ->
      compaction = Compaction.Compaction(
        from: try JSON.int(try JSON.get(json, "from")),
        to: try JSON.int(try JSON.get(json, "to")),
        summary: try field(json, "summary"),
        strip_thinking: JSON.bool(JSON.get(json, "strip_thinking").unwrap_or(JSON.from(false))).unwrap_or(false),
      )

      return error("a compaction outside the history") if compaction.to > saved.history.size

      history = Compaction.apply(saved.history, compaction)
      folded = saved.folded
      # An `answer` that is missing or not a list of texts leaves the answer as it was.
      for texts in answer_texts(json)
        folded = some(Folded(texts: texts, at: history.size))
      end

      ok(saved.with(history: history, folded: folded, stripped: false))
    "title" -> ok(saved)
    "archived" -> ok(saved)
    "stripped" -> ok(saved.with(stripped: true))
    "ids" -> ok(saved.with(reserved: try JSON.int(try JSON.get(json, "until"))))
    "settings" ->
      settings = try settings_of(json)
      ok(saved.with(model: settings.model, effort: settings.effort, provider: settings.provider, api: settings.api))
    "answer" ->
      shown = Protocol.Message(role: Protocol.Role.Assistant, text: try field(json, "text"))
      ok(saved.with(shown: saved.shown.push(shown)))
    _ -> error("unknown record #{kind}")
  end
end

def cut_of(json: JSON.Value) -> Optional[Cut]
  left = JSON.get(json, "cut")
  return none if not left.ok?

  size = JSON.int(JSON.get(left.unwrap!, "size").unwrap_or(JSON.from(0))).unwrap_or(0)
  some(Cut(size: size, thought: optional_string(left.unwrap!, "thought").unwrap_or("")))
end

def texts_of(messages: List[LLM.Message]) -> String
  messages.flat_map { |m| m.content }.map { |block| text_block_of(block) }.join("")
end

def text_block_of(block: LLM.Block) -> String
  case block
    LLM.Block.Text(part) -> part.text
    _ -> ""
  end
end

# The lines with `text` as the lead of the first call of their own (not a child's).
def led_first(lines: List[Protocol.Message], text: String) -> List[Protocol.Message]
  for place in (0...lines.size).to_a
    return lines.set(place, lines[place].with(lead: some(text))) if own?(lines[place])
  end

  lines
end

def own?(line: Protocol.Message) -> Bool = line.tool.map { |t| t.session.none? }.unwrap_or(false)

def settings_of(json: JSON.Value) -> Result[Settings]
  effort = optional_string(json, "effort")
  for level in option_list(effort)
    return error("unknown effort #{level}") if not Protocol.EFFORTS.include?(level)
  end

  ok(
    Settings(
      model: some(try field(json, "model")),
      effort: effort,
      provider: optional_string(json, "provider"),
      api: optional_string(json, "api"),
      profile: optional_string(json, "profile"),
    ),
  )
end

def with_marks(fields: Map[String, JSON.Value], marks: List[String]) -> Map[String, JSON.Value]
  return fields if marks.empty?

  fields.put("marks", JSON.from(marks))
end

def encode_part(part: Part) -> JSON.Value
  fields = {"id": JSON.from(part.id), "text": JSON.from(part.text)}
  if not part.images.empty?
    fields = fields.put("images", JSON.from(part.images))
  end

  JSON.object(fields)
end

def encode_image(image: Images.Attached) -> JSON.Value
  fields = {"media_type": JSON.from(image.part.media_type), "data": JSON.from(image.part.data)}
  for name in option_list(image.name)
    fields = fields.put("name", JSON.from(name))
  end

  JSON.object(fields)
end

# The images of a record that carries their bytes; one that does not decode is left out.
def attached_of(json: JSON.Value) -> List[Images.Attached]
  out: List[Images.Attached] = []
  for item in listed(json, "images")
    case field(item, "data")
      ok(data) ->
        kind = field(item, "media_type").unwrap_or("")
        out = out.push(
          Images.Attached(part: LLM.ImagePart(media_type: kind, data: data), name: optional_string(item, "name")),
        )
      error(_) -> nil
    end
  end

  out
end

def listed(json: JSON.Value, key: String) -> List[JSON.Value]
  none_listed: List[JSON.Value] = []
  JSON.list(JSON.get(json, key).unwrap_or(JSON.null())).unwrap_or(none_listed)
end

def encode_parked(parked: Parked) -> JSON.Value
  JSON.object({"text": JSON.from(parked.text), "source": JSON.from(parked.source)})
end

# The line a copy keeps: a `user`/`queued` record with a job `source` loses it (and the job wakes in its
# `parked`/`pending` lists), so the copy rebuilds no job receipt from the original session's jobs. The texts
# stay: they are history, and no other replay reads a copied job source (a copy holds no parked or pending
# wake for it to take or consume).
def copied_line(record: Record) -> String
  return record.line if record.kind != "user" and record.kind != "queued"

  json = json_of(record)
  fields = fields_of(json)
  changed = false
  for sent in option_list(optional_string(json, "source"))
    if sent.start_with?("job:")
      fields = fields.delete("source")
      changed = true
    end
  end

  for key in ["parked", "pending"]
    case JSON.get(json, key)
      ok(value) ->
        case JSON.node(value)
          JSON.Node.Array(items) ->
            kept = items.select { |item| not job_wake?(item) }
            if kept.size != items.size
              fields = fields.put(key, JSON.array(kept))
              changed = true
            end

          _ -> nil
        end

      error(_) -> nil
    end
  end

  return record.line if not changed

  JSON.encode(JSON.object(fields))
end

def job_wake?(json: JSON.Value) -> Bool
  for sent in option_list(optional_string(json, "source"))
    return true if sent.start_with?("job:")
  end

  false
end

def fields_of(json: JSON.Value) -> Map[String, JSON.Value]
  case JSON.node(json)
    JSON.Node.Object(map) -> map
    _ -> {}
  end
end

# The waiting wakes a `parked_set` record keeps; a missing or broken one is an error, so the load skips the
# record and keeps the list it had.
def parked_list_of(json: JSON.Value) -> Result[List[Parked]]
  taken = try JSON.get(json, "parked")
  case JSON.decode(taken, List[Parked])
    ok(waiting) -> ok(waiting)
    error(_) -> error("a parked_set with no parked wakes")
  end
end

def parts_of(json: JSON.Value) -> List[Part]
  parts: List[Part] = []
  none_listed: List[JSON.Value] = []
  for item in JSON.list(JSON.get(json, "parts").unwrap_or(JSON.null())).unwrap_or(none_listed)
    parts = parts.push(
      Part(id: field(item, "id").unwrap_or(""), text: field(item, "text").unwrap_or(""), images: infos_of(item)),
    )
  end

  parts
end

# The wakes a user record took, under `key` (`parked` it took, `pending` it took from its queue); a missing
# or broken list is none.
def wakes_of(json: JSON.Value, key: String) -> List[Parked]
  case JSON.get(json, key)
    ok(value) ->
      case JSON.decode(value, List[Parked])
        ok(taken) -> taken
        error(_) -> []
      end

    error(_) -> []
  end
end

# A `marks` that is missing or not a list of texts is none.
def marks_of(json: JSON.Value) -> List[String]
  case JSON.get(json, "marks")
    ok(value) -> JSON.decode(value, List[String]).unwrap_or([])
    error(_) -> []
  end
end

def without_pending(pending: List[Parked], removed: Parked) -> List[Parked]
  kept: List[Parked] = []
  found = false
  for wake in pending
    if not found and wake == removed
      found = true
    else
      kept = kept.push(wake)
    end
  end

  kept
end

def receipts(known: List[String], source: Optional[String]) -> List[String]
  for sent in option_list(source)
    if sent.start_with?("job:")
      job = sent.slice(4, sent.length - 4)
      return known if known.include?(job)

      kept = known.push(job)
      return kept.drop(kept.size - JOB_RECEIPTS_MAX) if kept.size > JOB_RECEIPTS_MAX

      return kept
    end
  end

  known
end

def answer_texts(json: JSON.Value) -> List[List[String]]
  case JSON.get(json, "answer")
    ok(value) ->
      case JSON.decode(value, List[String])
        ok(texts) -> [texts]
        error(_) -> []
      end

    error(_) -> []
  end
end

def encode_block(block: LLM.Block) -> JSON.Value
  case block
    LLM.Block.Text(part) -> with_replay({"type": JSON.from("text"), "text": JSON.from(part.text)}, part.replay)
    LLM.Block.Thinking(part) ->
      fields = {"type": JSON.from("thinking"), "text": JSON.from(part.text)}
      if not part.source.empty?
        fields = fields.put("source", JSON.from(part.source))
      end

      with_replay(fields, part.replay)
    LLM.Block.ToolUse(call) ->
      kind = case call.kind
        LLM.ToolKind.Function -> "function"
        LLM.ToolKind.Custom -> "custom"
      end

      fields = {
        "type": JSON.from("tool_use"),
        "id": JSON.from(call.id),
        "name": JSON.from(call.name),
        "arguments": JSON.from(call.arguments),
        "input": call.input,
        "kind": JSON.from(kind),
      }

      for problem in option_list(call.input_error)
        fields = fields.put("input_error", JSON.from(problem))
      end

      with_replay(fields, call.replay)
    LLM.Block.Image(part) ->
      JSON.object({"type": JSON.from("image"), "media_type": JSON.from(part.media_type), "data": JSON.from(part.data)})
    LLM.Block.ToolResult(output) ->
      fields = {
        "type": JSON.from("tool_result"),
        "tool_use_id": JSON.from(output.tool_use_id),
        "content": JSON.from(output.content),
        "is_error": JSON.from(output.is_error),
      }

      if not output.images.empty?
        fields = fields.put("images", JSON.array(output.images.map { |part| encode_block(LLM.Block.Image(part)) }))
      end

      JSON.object(fields)
  end
end

def with_replay(fields: Map[String, JSON.Value], replay: Optional[JSON.Value]) -> JSON.Value
  case replay
    some(value) -> JSON.object(fields.put("replay", value))
    none -> JSON.object(fields)
  end
end

def decode_block(json: JSON.Value) -> Result[LLM.Block]
  replay = optional(json, "replay")
  kind = try field(json, "type")
  case kind
    "text" -> ok(LLM.Block.Text(LLM.TextPart(text: try field(json, "text"), replay: replay)))
    "thinking" ->
      source = optional_string(json, "source").unwrap_or("")
      ok(LLM.Block.Thinking(LLM.ThinkingPart(text: try field(json, "text"), replay: replay, source: source)))
    "tool_use" ->
      call = LLM.ToolCall(
        id: try field(json, "id"),
        name: try field(json, "name"),
        arguments: try field(json, "arguments"),
        input: try JSON.get(json, "input"),
        input_error: optional(json, "input_error").map { |v| JSON.string(v).unwrap_or("") },
        kind: try tool_kind_of(try field(json, "kind")),
        replay: replay,
      )

      ok(LLM.Block.ToolUse(call))
    "tool_result" ->
      output = LLM.ToolOutput(
        tool_use_id: try field(json, "tool_use_id"),
        content: try field(json, "content"),
        is_error: try JSON.bool(try JSON.get(json, "is_error")),
        images: attached_of(json).map { |image| image.part },
      )

      ok(LLM.Block.ToolResult(output))
    "image" ->
      ok(LLM.Block.Image(LLM.ImagePart(media_type: try field(json, "media_type"), data: try field(json, "data"))))
    _ -> error("unknown block #{kind}")
  end
end

def role_of(name: String) -> Result[LLM.Role]
  case name
    "user" -> ok(LLM.Role.User)
    "assistant" -> ok(LLM.Role.Assistant)
    _ -> error("unknown role #{name}")
  end
end

def tool_kind_of(name: String) -> Result[LLM.ToolKind]
  case name
    "function" -> ok(LLM.ToolKind.Function)
    "custom" -> ok(LLM.ToolKind.Custom)
    _ -> error("unknown tool kind #{name}")
  end
end

def optional_string(json: JSON.Value, key: String) -> Optional[String]
  case JSON.string(JSON.get(json, key).unwrap_or(JSON.null()))
    ok(text) -> some(text)
    error(_) -> none
  end
end

def optional_int(json: JSON.Value, key: String) -> Optional[Int]
  case JSON.int(JSON.get(json, key).unwrap_or(JSON.null()))
    ok(number) -> some(number)
    error(_) -> none
  end
end

def optional(json: JSON.Value, key: String) -> Optional[JSON.Value]
  case JSON.get(json, key)
    ok(value) -> some(value)
    error(_) -> none
  end
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

# An empty object when the file is missing or broken.
def side_settings(file: Ref) -> JSON.Value = side_json(file, settings_file(file.path))

def side_json(file: Ref, path: String) -> JSON.Value
  JSON.parse(file.port.read_text.call(path).unwrap_or("")).unwrap_or(JSON.object({}))
end

def settings_file(path: String) -> String = "#{path.slice(0, path.length - EXTENSION.length)}#{SETTINGS_EXTENSION}"

def title_file(path: String) -> String = "#{path.slice(0, path.length - EXTENSION.length)}#{TITLE_EXTENSION}"

def archived_file(path: String) -> String = "#{path.slice(0, path.length - EXTENSION.length)}#{ARCHIVED_EXTENSION}"

def side_archived(file: Ref) -> Optional[Int] = optional_int(side_json(file, archived_file(file.path)), "archived_ms")

def write_archived(file: Ref, at: Optional[Int]) -> Result[Void]
  file.port.replace.call(archived_file(file.path), JSON.encode(JSON.object({"archived_ms": JSON.from(at)})))
end

def prompt_file(path: String) -> String = "#{path.slice(0, path.length - EXTENSION.length)}#{PROMPT_EXTENSION}"

def saved_prompt(file: Ref) -> Optional[Prompt]
  case file.port.read_text.call(prompt_file(file.path))
    ok(text) -> decoded_prompt(JSON.parse(text))
    error(_) -> none
  end
end

def decoded_prompt(json: Result[JSON.Value]) -> Optional[Prompt]
  case json
    ok(value) ->
      case JSON.decode(value, Prompt)
        ok(prompt) -> some(prompt)
        error(_) -> none
      end

    error(_) -> none
  end
end

def side_field(side: JSON.Value, name: String) -> Optional[String]
  case field(side, name)
    ok(value) -> some(value)
    error(_) -> none
  end
end

# A tool line of the round of `calls`: one of them, or a call a script among them made (`ID.N`).
def of_round?(calls: List[String], call_id: String) -> Bool
  calls.include?(call_id) or calls.any? { |id| call_id.start_with?("#{id}.") }
end
