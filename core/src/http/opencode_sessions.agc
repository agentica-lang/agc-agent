## Translation of Finn sessions and their history to the OpenCode read shapes. Pure: records in, encoded
## strings out, no Bond and no I/O, so the routes in `opencode_app` stay thin wiring.

import Config from "../config/config"
import Protocol from "pkg/protocol/protocol"
import Form from "opencode_form"
import Sessions from "../session/session"
import Types from "opencode_types"
import Wire from "opencode_wire"

MSG_PREFIX = "msg_"
PRJ_PREFIX = "prj_"
SHELL_PREFIX = "sh_"

## The tool names the app renders, for the Finn tools that have one; any other tool keeps its own name.
TOOL_NAMES = {
  "bash": "shell",
  "read_file": "read",
  "write_file": "write",
  "edit_file": "edit",
  "glob": "glob",
  "grep": "grep",
  "apply_patch": "patch",
  "web_fetch": "webfetch",
}

## The input key the app reads for what Finn's summary of a call names: the command, the path or the URL.
TOOL_INPUT_KEYS = {
  "bash": "command",
  "read_file": "path",
  "write_file": "path",
  "edit_file": "path",
  "glob": "path",
  "grep": "path",
  "web_fetch": "url",
}

## One encoded message, for paging by the routes.
struct EncodedMessage
  text: String
end

## One message before encoding: grouping first lets a page encode only its slice. `kind` is `user`, `assistant`
## (a turn's items) or `idle`, the row that closes a turn; `completed` is false for the turn still running.
struct MessageGroup
  kind: String
  first_index: Int
  items: List[Protocol.Message]
  ## The history row of the group's last included item (0 for a live group, whose items come from the stream).
  last_index: Int = 0
  finish: Optional[Protocol.StopReason] = none
  ## The error that a turn that failed met, when its file tells it.
  failure: Optional[Protocol.Failure] = none
  completed: Bool = true
  ## The id of the user message that begins the group, or that the group answers; none for a message saved before ids.
  anchor: Optional[String] = none
  ## The parts and the `finish` of a message of the turn that runs, as the stream told them (no `items` then).
  parts: Optional[List[String]] = none
  finish_name: Optional[String] = none
end

## The OpenCode id of a Finn session, and one id for each: a server-made id (`s3-1a2b3c4d`) gets `ses_` before it, any
## other id that does not start with `ses_` gets `ses_x_`, and an id that starts with `ses_` is its own (a client may
## not pick one that would be another's: `Protocol.valid_session_id?`).
def session_id(finn_id: String) -> String
  return finn_id if finn_id.start_with?(Protocol.SESSION_ID_PREFIX)
  return "#{Protocol.SESSION_ID_PREFIX}#{finn_id}" if Protocol.server_session_id?(finn_id)

  "#{Protocol.SESSION_ID_PREFIX}#{Protocol.OTHER_PREFIX}#{finn_id}"
end

## The Finn id behind an OpenCode session id, the inverse of `session_id`.
def finn_session_id(oc_id: String) -> String
  found = unprefixed(oc_id)
  return found if session_id(found) == oc_id

  ""
end

def unprefixed(oc_id: String) -> String
  return oc_id if not oc_id.start_with?(Protocol.SESSION_ID_PREFIX)

  rest = oc_id.slice(Protocol.SESSION_ID_PREFIX.length, oc_id.length - Protocol.SESSION_ID_PREFIX.length)
  return rest if Protocol.server_session_id?(rest)
  if rest.start_with?(Protocol.OTHER_PREFIX)
    return rest.slice(Protocol.OTHER_PREFIX.length, rest.length - Protocol.OTHER_PREFIX.length)
  end

  oc_id
end

## The stable project id of a session folder: a small hash of its path, no registry to keep in sync.
def project_id(directory: String) -> String
  hash = 5381
  for byte in directory.bytes.to_a
    hash = (hash * 33 + byte) % 1_000_000_007
  end

  "#{PRJ_PREFIX}#{hash}"
end

## The model to name in a session: none when Finn has only the `default` sentinel or no model yet.
def model_of(model: String) -> Optional[String]
  if model.empty? or model == Config.DEFAULT_MODEL
    none
  else
    some(model)
  end
end

def provider_opt(provider: String) -> Optional[String]
  if provider.empty?
    none
  else
    some(provider)
  end
end

def provider_of(provider: String, api: String) -> String
  return provider if not provider.empty?

  api
end

## `resolved_model` is the model the routes resolved for the session (none when it has none or only the
## `default` sentinel, which is never named).
def session_info(
  summary: Protocol.SessionSummary,
  resolved_model: Optional[String],
  project: String,
) -> Types.SessionInfo
  provider = provider_of(summary.provider.unwrap_or(""), summary.api)
  Types.SessionInfo(
    id: session_id(summary.id),
    parent: summary.parent.map(&session_id),
    project_id: project_id(project),
    model_id: resolved_model,
    provider_id: provider_opt(provider),
    created_ms: summary.updated_s * 1000,
    updated_ms: summary.updated_s * 1000,
    directory: summary.cwd,
    title: title_of(summary.title),
    archived_ms: summary.archived_ms,
  )
end

## As `session_info` from a snapshot, with the summary's `updated_s` for its times (the snapshot has none),
## the model the routes resolved for it, and its tokens and cost taken from the last model call.
def snapshot_info(
  snapshot: Protocol.Session,
  project: String,
  updated_s: Int,
  created_ms: Int,
  resolved_model: Optional[String],
) -> Types.SessionInfo
  provider = provider_of(snapshot.provider, snapshot.api)
  tokens = tokens_of(snapshot)
  Types.SessionInfo(
    id: session_id(snapshot.id),
    parent: snapshot.parent.map(&session_id),
    project_id: project_id(project),
    model_id: resolved_model,
    provider_id: provider_opt(provider),
    cost: snapshot.cost.unwrap_or(0.0),
    tokens_input: tokens[0],
    tokens_output: tokens[1],
    tokens_reasoning: tokens[2],
    cache_read: tokens[3],
    cache_write: tokens[4],
    created_ms: created_ms,
    updated_ms: updated_s * 1000,
    directory: snapshot.cwd,
    title: title_of(snapshot.title.unwrap_or(first_user_text(snapshot.history))),
    archived_ms: snapshot.archived_ms,
    outcome: last_outcome(snapshot.history, snapshot.turn_id.some?),
  )
end

## The messages of a history: user items of their own, the assistant items of a turn as one message whose content
## holds text, reasoning and tool parts in order, and after each finished turn its idle row. `first_index` is the
## slice's offset in the whole history, so ids stay stable across pages. Finn marks no turn end but a stop item, so
## a turn ends where the next user item begins, or with the history unless `running`. The calls of a child session
## are left out: OpenCode shows them in the child's session, and the message of the parent has only the call that
## started the child, so they are no part of it and decide neither its finish nor whether it exists.
def groups_of(history: List[Protocol.Message], first_index: Int, running: Bool = false) -> List[MessageGroup]
  groups: List[MessageGroup] = []
  first_at = 0
  last_at = first_index
  items: List[Protocol.Message] = []
  finish: Optional[Protocol.StopReason] = none
  failure: Optional[Protocol.Failure] = none
  anchor: Optional[String] = none
  begun = false
  position = 0
  while position < history.size
    item = history[position]
    absolute = first_index + position
    if child_call?(item)
      # It is no part of the message, but its place names a message saved before ids, as it did.
      if not begun
        first_at = absolute
        begun = true
      end

      position = position + 1
      next
    end

    if item.role == Protocol.Role.User
      # A message sent into a running turn goes on its execution: only a new turn ends the one before it.
      groups = List.concat(groups, turn_of(first_at, items, finish, failure, anchor, true, not item.queued, last_at))
      items = []
      finish = none
      failure = none
      begun = false
      anchor = item.id.map { |own| app_message_id(own) }
      last_at = absolute
      groups = groups.push(
        MessageGroup(kind: "user", first_index: absolute, items: [item], last_index: absolute, anchor: anchor),
      )
    else
      if not begun
        first_at = absolute
        begun = true
      end

      case item.stop
        some(finished) ->
          finish = some(finished.stop_reason)
          failure = item.failure
        none ->
          items = items.push(item)
          last_at = absolute
      end
    end

    position = position + 1
  end

  List.concat(groups, turn_of(first_at, items, finish, failure, anchor, not running, not running, last_at))
end

def encode_group(
  group: MessageGroup,
  session_key: String,
  agent: String,
  model_ref_id: Optional[String],
  provider_id: String,
  fallback_ms: Int,
) -> EncodedMessage
  id = id_of(group, session_key)
  if group.kind == "user"
    user = group.items[0]
    return encode_user(id, Protocol.shown_text(user.text, user.images), fallback_ms, user.images)
  end

  if group.kind == "idle"
    return encode_idle(id, outcome_of(group.finish), fallback_ms, error_field(group.finish, group.failure))
  end

  parts = parts_of(group.items, group.completed, fallback_ms)
  finish = finish_text_of(group)
  for live in option_list(group.parts)
    parts = live
    finish = group.finish_name
  end

  finish_text = ""
  case finish
    some(text) -> finish_text = ",\"finish\":#{Wire.quoted(text)}#{error_field(group.finish, group.failure)}"
    none -> nil
  end

  model_text = ""
  case model_ref_id
    some(ref) -> model_text = ",\"model\":#{Wire.encode_model_ref(ref, provider_id)}"
    none -> nil
  end

  time = "{\"created\":#{fallback_ms}}"
  if group.completed
    time = "{\"created\":#{fallback_ms},\"completed\":#{fallback_ms}}"
  end

  head = "{\"id\":#{Wire.quoted(id)},\"time\":#{time},\"type\":\"assistant\""
  head = "#{head},\"agent\":#{Wire.quoted(agent)}#{model_text},\"content\":[#{parts.join(",")}]"
  EncodedMessage(text: "#{head}#{finish_text}}")
end

## The id that the app knows a user message by: its own when it is an `msg_` id, else `msg_~` and the id (the schema of
## the app needs `msg_`, and `~` is in no id that a client may send, so no real id is taken). The ids of an idle row and
## of the end event of its turn are made from it, so the read and the event give one.
def app_message_id(id: String) -> String
  return id if id.start_with?(MSG_PREFIX)

  "#{MSG_PREFIX}~#{id}"
end

## The id every read of a message answers to, whatever its kind: a user message's own, and a reply's and an idle
## row's made from it, so they follow it whatever the history before it does. Without one (a message saved before
## ids) it is made from the place in the history.
def id_of(group: MessageGroup, session_key: String) -> String
  case group.anchor
    some(anchor) if group.kind == "assistant" -> "#{anchor}.a"
    some(anchor) if group.kind == "idle" -> "#{anchor}.idle"
    some(anchor) -> anchor
    none if group.kind == "idle" -> "#{message_id(session_key, group.first_index)}.idle"
    none -> message_id(session_key, group.first_index)
  end
end

def encode_user(id: String, text: String, created_ms: Int, images: List[Protocol.ImageInfo] = []) -> EncodedMessage
  body = "{\"id\":#{Wire.quoted(id)},\"time\":{\"created\":#{created_ms}}"
  files: List[String] = []
  for image in images
    for digest in option_list(image.digest)
      ref = "{\"uri\":\"media:#{digest}\",\"mime\":#{Wire.quoted(image.media_type)}"
      for name in option_list(image.name)
        ref = "#{ref},\"name\":#{Wire.quoted(name)}"
      end

      files = files.push("#{ref}}")
    end
  end

  if not files.empty?
    body = "#{body},\"files\":[#{files.join(",")}]"
  end

  EncodedMessage(text: "#{body},\"text\":#{Wire.quoted(text)},\"type\":\"user\"}")
end

def encode_idle(id: String, outcome: String, created_ms: Int, problem: String) -> EncodedMessage
  body = "{\"id\":#{Wire.quoted(id)},\"time\":{\"created\":#{created_ms}},\"type\":\"idle\""
  EncodedMessage(text: "#{body},\"outcome\":#{Wire.quoted(outcome)}#{problem}}")
end

## The content of an assistant message from the items of its turn. A tool call carries the text its round said before
## it (`lead`), and the turn's answer, which comes after the calls in the history, holds that text too: the text goes
## back before the call, as the events told it, and leaves the answer. Thinking items next to each other are one part,
## as the events tell it. A history whose answer does not start with its leads is shown as it is.
def parts_of(items: List[Protocol.Message], settled: Bool, fallback_ms: Int) -> List[String]
  answers = items.select { |item| answer?(item) }
  leads = items.select { |item| own_call?(item) and item.lead.some? }.map { |item| item.lead.unwrap! }
  rest: Optional[String] = none
  if not leads.empty? and answers.empty?
    rest = some("")
  elsif not leads.empty? and answers.size == 1
    rest = without_leads(answers[0].text, leads)
  end

  led = rest.some?
  parts: List[String] = []
  called: Map[String, Int] = {}
  thought = ""
  for item in items
    if item.thinking
      thought = "#{thought}#{item.text}"
      next
    end

    if not thought.empty?
      parts = parts.push(text_part("reasoning", thought))
      thought = ""
    end

    case item.tool
      some(tool) ->
        for lead in option_list(item.lead)
          if led
            parts = parts.push(text_part("text", lead))
          end
        end

        seen = called.get(tool.call_id).unwrap_or(0)
        parts = parts.push(encode_tool_part(item, tool, call_id_after(tool.call_id, seen), settled, fallback_ms))
        called = called.put(tool.call_id, seen + 1)
      none ->
        if answer?(item)
          body = rest.unwrap_or(item.text)
          if not body.empty?
            parts = parts.push(text_part("text", body))
          end
        end
    end
  end

  if not thought.empty?
    parts = parts.push(text_part("reasoning", thought))
  end

  parts
end

## The id the app knows a call by within its message: the app finds a tool part by its id, and the rounds of a model
## may repeat one (`call_0`), so the call that an id has had `seen` times before it takes `.seen` after the id.
def call_id_after(call_id: String, seen: Int) -> String
  return call_id if seen == 0

  "#{call_id}.#{seen}"
end

def answer?(item: Protocol.Message) -> Bool
  item.role == Protocol.Role.Assistant and item.tool.none? and not item.thinking and item.stop.none?
end

def own_call?(item: Protocol.Message) -> Bool = item.tool.map { |tool| tool.session.none? }.unwrap_or(false)

def child_call?(item: Protocol.Message) -> Bool = item.tool.map { |tool| tool.session.some? }.unwrap_or(false)

def text_part(kind: String, text: String) -> String = "{\"type\":\"#{kind}\",\"text\":#{Wire.quoted(text)}}"

# The answer once the leads that came before it are taken off (they are joined by a blank line as the answer is), none
# when it does not start with them.
def without_leads(answer: String, leads: List[String]) -> Optional[String]
  joined = leads.join("\n\n")
  return some("") if answer == joined

  glued = "#{joined}\n\n"
  return none if not answer.start_with?(glued)

  some(answer.slice(glued.length, answer.length - glued.length))
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end

def encode_tool_part(
  item: Protocol.Message,
  tool: Protocol.ToolStarted,
  id: String,
  settled: Bool,
  fallback_ms: Int,
) -> String
  input = tool_input(tool)
  answers = item.done.map { |done| done.answers }.unwrap_or(none)
  metadata = "\"metadata\":#{tool_metadata(tool.summary, answers)}"
  state = "{\"status\":\"running\",\"input\":#{input},#{metadata}}"
  if settled
    state = unfinished_state(tool.name == Form.TOOL, input, metadata)
  end

  case item.done
    some(done) -> state = tool_state(done, input, metadata)
    none -> nil
  end

  base = "{\"type\":\"tool\",\"id\":#{Wire.quoted(id)},\"name\":#{Wire.quoted(tool_name(tool.name))}"
  "#{base},\"state\":#{state},\"time\":{\"created\":#{fallback_ms}}}"
end

## The tool's name for the app.
def tool_name(name: String) -> String = TOOL_NAMES.get(name).unwrap_or(name)

## The call's input as far as Finn's summary says it: the summary is the command, path or URL the call is on,
## except when naming it failed (it is then the tool's name) or the URL carries a method and a digest after a tab.
## The questions of a `question` call are whole.
def tool_input(tool: Protocol.ToolStarted) -> String
  for questions in option_list(tool.questions)
    return "{\"questions\":#{JSON.encode(questions)}}"
  end

  name = tool.name
  summary = tool.summary
  key = TOOL_INPUT_KEYS.get(name).unwrap_or("")
  return "{}" if key.empty? or summary.empty? or summary == name
  return "{}" if name == "web_fetch" and summary.include?("\t")

  "{#{Wire.quoted(key)}:#{Wire.quoted(summary)}}"
end

## A call with no result in a turn that is over: it never finished, which the app would otherwise show as running.
def unfinished_state(asks: Bool, input: String, metadata: String) -> String
  error_body = unfinished_error(asks)
  "{\"status\":\"error\",\"input\":#{input},\"error\":#{error_body},#{metadata}}"
end

## A question that ends with its turn was dismissed.
def unfinished_error(asks: Bool) -> String
  message = "The call did not finish before the turn ended"
  if asks
    message = Form.DISMISSED
  end

  "{\"type\":\"tool.execution\",\"message\":#{Wire.quoted(message)}}"
end

## What Finn adds to a call: its summary and, for a `question` that was answered, the answers.
def tool_metadata(summary: String, answers: Optional[List[List[String]]]) -> String
  head = "{\"summary\":#{Wire.quoted(summary)}"
  case answers
    some(given) -> "#{head},\"answers\":#{JSON.encode(given)}}"
    none -> "#{head}}"
  end
end

def tool_state(done: Protocol.ToolFinished, input: String, metadata: String) -> String
  text = done.output.unwrap_or(done.summary)
  case done.diff
    some(diff) -> text = "#{text}\n#{diff}"
    none -> nil
  end

  if done.ok
    content = "[{\"type\":\"text\",\"text\":#{Wire.quoted(text)}}]"
    return "{\"status\":\"completed\",\"input\":#{input},\"content\":#{content},#{metadata}}"
  end

  error_body = "{\"type\":\"tool.execution\",\"message\":#{Wire.quoted(text)}}"
  "{\"status\":\"error\",\"input\":#{input},\"error\":#{error_body},#{metadata}}"
end

## Finn's stop reason as an OpenCode `finish`.
def finish_of(reason: Protocol.StopReason) -> String
  case reason
    Protocol.StopReason.EndTurn -> "stop"
    Protocol.StopReason.MaxTokens -> "length"
    Protocol.StopReason.MaxRounds -> "length"
    Protocol.StopReason.Refusal -> "content-filter"
    Protocol.StopReason.Cancelled -> "error"
    Protocol.StopReason.LoopGuard -> "error"
    Protocol.StopReason.Other(name) if name == "error" -> "error"
    Protocol.StopReason.Other(_) -> "unknown"
  end
end

## How a turn ended: stopped by the user, failed, or ended on its own.
def outcome_of(reason: Optional[Protocol.StopReason]) -> String
  case reason
    some(Protocol.StopReason.Cancelled) -> "interrupted"
    some(Protocol.StopReason.LoopGuard) -> "failed"
    some(Protocol.StopReason.Other(name)) if name == "error" -> "failed"
    _ -> "succeeded"
  end
end

## The outcome of the last finished turn of a history, none before one.
def last_outcome(history: List[Protocol.Message], running: Bool) -> Optional[String]
  outcome: Optional[String] = none
  for group in groups_of(history, 0, running)
    if group.kind == "idle"
      outcome = some(outcome_of(group.finish))
    end
  end

  outcome
end

## The assistant message of a turn's items and, once it is over, its idle row (`idle`: not when a message sent into the
## turn follows, which goes on the same execution).
def turn_of(
  first_at: Int,
  items: List[Protocol.Message],
  finish: Optional[Protocol.StopReason],
  failure: Optional[Protocol.Failure],
  anchor: Optional[String],
  over: Bool,
  idle: Bool,
  last_at: Int = 0,
) -> List[MessageGroup]
  return [] if items.empty? and finish.none?

  assistant = MessageGroup(
    kind: "assistant",
    first_index: first_at,
    items: items,
    last_index: last_at,
    finish: finish,
    failure: failure,
    completed: over,
    anchor: anchor,
  )

  return [assistant] if not (over and idle)

  [
    assistant,
    MessageGroup(
      kind: "idle",
      first_index: first_at,
      items: [],
      last_index: last_at,
      finish: finish,
      failure: failure,
      anchor: anchor,
    ),
  ]
end

## The `finish` of a message: the turn's stop reason, else for a finished turn how its last item ended a step.
def finish_text_of(group: MessageGroup) -> Optional[String]
  case group.finish
    some(reason) -> return some(finish_of(reason))
    none -> nil
  end

  items = trimmed(group.items)
  return none if not group.completed or items.empty?

  if items[items.size - 1].tool.some?
    some("tool-calls")
  else
    some("stop")
  end
end

## The items without the answer that its leads already said whole: a turn that stopped (or a message sent into it) with
## the call that its text led last has no text after the call.
def trimmed(items: List[Protocol.Message]) -> List[Protocol.Message]
  answers = items.select { |item| answer?(item) }
  leads = items.select { |item| own_call?(item) and item.lead.some? }.map { |item| item.lead.unwrap! }
  return items if leads.empty? or answers.size != 1
  return items if without_leads(answers[0].text, leads) != some("")

  items.select { |item| not answer?(item) }
end

## The error of a turn that failed, as the app is told it live (a failed step and execution) and as it reads it: the
## type and the message of what the turn met, which the terminal shows too; `fallback` for a turn that met none (a file
## from before the error was kept).
def error_json(failure: Optional[Protocol.Failure], fallback: String) -> String
  kind = failure.map { |found| found.kind }.unwrap_or("unknown")
  message = failure.map { |found| found.message }.unwrap_or(fallback)
  "{\"type\":#{Wire.quoted(kind)},\"message\":#{Wire.quoted(message)}}"
end

## An interrupted step carries the error the real server records for it, a failed one the error that it met; Finn's
## other stops say no more than `finish`.
def error_field(finish: Optional[Protocol.StopReason], failure: Optional[Protocol.Failure]) -> String
  case finish
    some(Protocol.StopReason.Cancelled) -> ",\"error\":{\"type\":\"aborted\",\"message\":\"Step interrupted\"}"
    some(Protocol.StopReason.Other(name)) if name == "error" -> ",\"error\":#{error_json(failure, "the turn failed")}"
    _ -> ""
  end
end

def padded(index: Int) -> String
  digits = "#{index}"
  return digits if digits.length >= 6

  "#{"000000".slice(0, 6 - digits.length)}#{digits}"
end

## The id of a message saved before ids, from its place: the app orders messages by id and these are older than any
## minted one, so they begin with zeros, which sort before a minted id's time (up to about 20,000 messages).
def message_id(session_key: String, index: Int) -> String = "#{MSG_PREFIX}#{padded(index)}_#{session_key}"

## From the last model call: `input` and caches are that call's, `output` is the session sum, and
## `reasoning` stays 0: OpenCode's `output` excludes reasoning, Finn's session `output` includes it, and Finn keeps
## no session-wide reasoning sum (`call_reasoning` is one call's), so no honest split exists.
def tokens_of(snapshot: Protocol.Session) -> List[Int]
  case snapshot.usage
    some(usage) -> [usage.input, usage.output, 0, usage.cache_read, usage.cache_write]
    none -> [0, 0, 0, 0, 0]
  end
end

## The groups from the `drop_turns`-th user turn on: what a compaction left of the display history, at turn
## granularity (the fold itself only rewrites the history the model reads, never this one). A queued user
## group (a message steered into a running turn) is no turn of its own: it does not count here, and it is
## kept or dropped with the turn it was steered into. With none to drop, all of them.
def context_groups(groups: List[MessageGroup], drop_turns: Int) -> List[MessageGroup]
  out: List[MessageGroup] = []
  seen = 0
  for group in groups
    if group.kind == "user" and not group.items.any? { |item| item.queued }
      seen = seen + 1
    end

    if seen > drop_turns
      out = out.push(group)
    end
  end

  out
end

## Estimated tokens of a text: its characters over four, rounded. An estimate is all a text-only read has where
## the provider measured no prompt; the routes that use it say `estimated` where the schema lets them.
def estimated_tokens(text: String) -> Int = estimated_count(text.length)

def estimated_count(chars: Int) -> Int = (chars + 2) / 4

## The characters of a group as the model reads them: each item's text as shown (a user message with its image
## lines), a tool call by its name and summary, thinking by its text. A call's `lead` repeats the round's answer
## text, which the answer item already counts, so it is not counted twice; a finished call's output is not in
## the shown history, so it contributes nothing here.
def group_chars(group: MessageGroup) -> Int
  chars = 0
  for item in group.items
    if item.role == Protocol.Role.User
      chars = chars + Protocol.shown_text(item.text, item.images).length
    else
      chars = chars + item.text.length
    end

    for started in option_list(item.tool)
      chars = chars + started.name.length + started.summary.length
    end
  end

  chars
end

## The job status the app expects of a Finn job: `state` is `running`, `exited` or `lost`, and `status` is its
## exit line (`exit N`, `killed`, a timeout, or the lost line), so a clean exit completed, a killed or timed
## out job was cancelled, and any other end is an error.
def job_status(state: String, status: String) -> String
  return "running" if state == "running"
  return "error" if state == "lost"
  return "cancelled" if status == "killed" or status.start_with?("timed out")

  if status.start_with?("exit ")
    case status.slice(5, status.length - 5).strip.to_i
      ok(code) if code == 0 -> return "completed"
      _ -> return "error"
    end
  end

  "error"
end

## The status of `Shell.Info` for a Finn job.
def shell_status(state: String, status: String) -> String
  return "running" if state == "running"
  return "killed" if state == "lost" or status == "killed"
  return "timeout" if status.start_with?("timed out")

  "exited"
end

## The exit code that the status of a Finn job tells.
def exit_code(status: String) -> Optional[Int]
  return none if not status.start_with?("exit ")

  case status.slice(5, status.length - 5).strip.to_i
    ok(code) -> some(code)
    error(_) -> none
  end
end

## The id of a background job for the app, as a job and as a shell. Finn numbers the jobs of each session from 1, and
## again when a deleted session is made anew under its id, so the id also names the session and the start.
def shell_id(job: Sessions.JobEntry) -> String = "#{SHELL_PREFIX}#{job.session}_#{job.id}_#{job.started_ms}"

## The session and the job that an id of `shell_id` names; the caller compares the id of the job that it finds.
def shell_ref(id: String) -> Optional[Types.ShellRef]
  return none if not id.start_with?(SHELL_PREFIX)

  parts = id.slice(SHELL_PREFIX.length, id.length - SHELL_PREFIX.length).split("_")
  return none if parts.size < 3

  some(Types.ShellRef(session: parts.take(parts.size - 2).join("_"), job: parts[parts.size - 2]))
end

def job_end(job: Sessions.JobEntry) -> Optional[Int]
  return job.ended_ms if job.ended_ms.some?

  job.lost_ms
end

def job_info(job: Sessions.JobEntry) -> Types.JobInfo
  id = shell_id(job)
  Types.JobInfo(
    id: id,
    session_id: session_id(job.session),
    status: job_status(job.state, job.status),
    shell_id: id,
    command: job.command,
    started_ms: job.started_ms,
    completed_ms: job_end(job),
  )
end

def shell_info(job: Sessions.JobEntry) -> Types.ShellInfo
  Types.ShellInfo(
    id: shell_id(job),
    status: shell_status(job.state, job.status),
    command: job.command,
    cwd: job.folder,
    session_id: session_id(job.session),
    started_ms: job.started_ms,
    exit: exit_code(job.status),
    completed_ms: job_end(job),
  )
end

def first_user_text(history: List[Protocol.Message]) -> String
  for item in history
    return item.text if item.role == Protocol.Role.User
  end

  ""
end

def title_of(text: String) -> Optional[String]
  trimmed = text
  if trimmed.length > 200
    trimmed = trimmed.slice(0, 200)
  end

  cleaned = ""
  for index in (0...trimmed.length).to_a
    ch = trimmed.slice(index, 1)
    bytes = ch.bytes.to_a
    if bytes.size != 1 or bytes[0] >= 32
      cleaned = "#{cleaned}#{ch}"
    end
  end

  if cleaned.empty?
    none
  else
    some(cleaned)
  end
end
