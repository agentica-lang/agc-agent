## Translation of Finn sessions and their history to the OpenCode read shapes. Pure: records in, encoded
## strings out, no Bond and no I/O, so the routes in `opencode_app` stay thin wiring.

import Config from "../config/config"
import Protocol from "pkg/protocol/protocol"
import Types from "opencode_types"
import Wire from "opencode_wire"

SES_PREFIX = "ses_"
MSG_PREFIX = "msg_"
PRT_PREFIX = "prt_"
PRJ_PREFIX = "prj_"

## One encoded message, for paging by the routes.
struct EncodedMessage
  text: String
end

## One turn's worth of history items before encoding: grouping first lets a page encode only its slice.
struct MessageGroup
  kind: String
  first_index: Int
  items: List[Protocol.Message]
  finish: Optional[Protocol.StopReason] = none
end

## The OpenCode id of a Finn session; already-prefixed ids pass through.
def session_id(finn_id: String) -> String
  return finn_id if finn_id.start_with?(SES_PREFIX)

  "#{SES_PREFIX}#{finn_id}"
end

## The Finn id behind an OpenCode session id.
def finn_session_id(oc_id: String) -> String
  return oc_id.slice(SES_PREFIX.length, oc_id.length - SES_PREFIX.length) if oc_id.start_with?(SES_PREFIX)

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
def session_info(summary: Protocol.SessionSummary, resolved_model: Optional[String]) -> Types.SessionInfo
  provider = provider_of(summary.provider.unwrap_or(""), summary.api)
  Types.SessionInfo(
    id: session_id(summary.id),
    project_id: project_id(summary.cwd),
    model_id: resolved_model,
    provider_id: provider_opt(provider),
    created_ms: summary.updated_s * 1000,
    updated_ms: summary.updated_s * 1000,
    directory: summary.cwd,
    title: title_of(summary.title),
  )
end

## As `session_info` from a snapshot, with the summary's `updated_s` for its times (the snapshot has none),
## the model the routes resolved for it, and its tokens and cost taken from the last model call.
def snapshot_info(
  snapshot: Protocol.Session,
  updated_s: Int,
  created_ms: Int,
  resolved_model: Optional[String],
) -> Types.SessionInfo
  provider = provider_of(snapshot.provider, snapshot.api)
  tokens = tokens_of(snapshot)
  Types.SessionInfo(
    id: session_id(snapshot.id),
    project_id: project_id(snapshot.cwd),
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
    title: title_of(first_user_text(snapshot.history)),
  )
end

## The messages of a history slice, encoded: user items of their own, assistant items grouped per turn
## into one message whose content holds text, reasoning and tool parts in order. `first_index` is the
## slice's offset in the whole history, so ids stay stable across pages. Times are the fallback given:
## Finn's history items carry none.
def groups_of(history: List[Protocol.Message], first_index: Int) -> List[MessageGroup]
  groups: List[MessageGroup] = []
  kind = ""
  first_at = 0
  items: List[Protocol.Message] = []
  finish: Optional[Protocol.StopReason] = none
  position = 0
  while position < history.size
    item = history[position]
    absolute = first_index + position
    if item.role == Protocol.Role.User
      if not items.empty? or finish.some?
        groups = groups.push(MessageGroup(kind: kind, first_index: first_at, items: items, finish: finish))
        items = []
        finish = none
      end

      groups = groups.push(MessageGroup(kind: "user", first_index: absolute, items: [item]))
    else
      if items.empty? and finish.none?
        kind = "assistant"
        first_at = absolute
      end

      case item.stop
        some(finished) -> finish = some(finished.stop_reason)
        none -> items = items.push(item)
      end
    end

    position = position + 1
  end

  if not items.empty? or finish.some?
    groups = groups.push(MessageGroup(kind: kind, first_index: first_at, items: items, finish: finish))
  end

  groups
end

def encode_group(
  group: MessageGroup,
  session_key: String,
  agent: String,
  model_ref_id: Optional[String],
  provider_id: String,
  fallback_ms: Int,
) -> EncodedMessage
  if group.kind == "user"
    return encode_user(
      message_id(session_key, group.first_index),
      session_id(session_key),
      group.items[0].text,
      fallback_ms,
    )
  end

  parts: List[String] = []
  position = 0
  while position < group.items.size
    item = group.items[position]
    parts = parts.push(encode_part(item, part_id(session_key, group.first_index + position), fallback_ms))
    position = position + 1
  end

  finish_text = ""
  case group.finish
    some(reason) -> finish_text = ",\"finish\":#{Wire.quoted(finish_of(reason))}"
    none -> nil
  end

  model_text = ""
  case model_ref_id
    some(ref) -> model_text = ",\"model\":#{Wire.encode_model_ref(ref, provider_id)}"
    none -> nil
  end

  id = message_id(session_key, group.first_index)
  head = "{\"id\":#{Wire.quoted(id)},\"sessionID\":#{Wire.quoted(session_id(session_key))}"
  head = "#{head},\"time\":{\"created\":#{fallback_ms}},\"type\":\"assistant\""
  head = "#{head},\"agent\":#{Wire.quoted(agent)}#{model_text},\"content\":[#{parts.join(",")}]"
  EncodedMessage(text: "#{head}#{finish_text}}")
end

def encode_user(id: String, session_ref: String, text: String, created_ms: Int) -> EncodedMessage
  body = "{\"id\":#{Wire.quoted(id)},\"sessionID\":#{Wire.quoted(session_ref)}"
  body = "#{body},\"time\":{\"created\":#{created_ms}},\"type\":\"user\",\"text\":#{Wire.quoted(text)}}"

  EncodedMessage(text: body)
end

def encode_part(item: Protocol.Message, id: String, fallback_ms: Int) -> String
  case item.tool
    some(tool) -> return encode_tool_part(item, tool, id, fallback_ms)
    none -> nil
  end

  if item.thinking
    time = "\"time\":{\"created\":#{fallback_ms}}"
    return "{\"type\":\"reasoning\",\"id\":#{Wire.quoted(id)},\"text\":#{Wire.quoted(item.text)},#{time}}"
  end

  "{\"type\":\"text\",\"id\":#{Wire.quoted(id)},\"text\":#{Wire.quoted(item.text)}}"
end

def encode_tool_part(item: Protocol.Message, tool: Protocol.ToolStarted, id: String, fallback_ms: Int) -> String
  state = "{\"status\":\"running\",\"input\":{},\"metadata\":{\"summary\":#{Wire.quoted(tool.summary)}}}"
  case item.done
    some(done) -> state = tool_state(done, tool.summary)
    none -> nil
  end

  base = "{\"type\":\"tool\",\"id\":#{Wire.quoted(id)},\"name\":#{Wire.quoted(tool.name)}"
  base = "#{base},\"time\":{\"created\":#{fallback_ms}},\"state\":#{state}}"
  base
end

def tool_state(done: Protocol.ToolFinished, summary: String) -> String
  text = done.output.unwrap_or(done.summary)
  case done.diff
    some(diff) -> text = "#{text}\n#{diff}"
    none -> nil
  end

  content = "[{\"type\":\"text\",\"text\":#{Wire.quoted(text)}}]"
  metadata = "\"metadata\":{\"summary\":#{Wire.quoted(summary)}}"
  return "{\"status\":\"completed\",\"input\":{},\"content\":#{content},#{metadata}}" if done.ok

  error_body = "{\"type\":\"tool_error\",\"message\":#{Wire.quoted(done.summary)}}"
  "{\"status\":\"error\",\"input\":{},\"error\":#{error_body},\"content\":#{content},#{metadata}}"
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
    Protocol.StopReason.Other(_) -> "unknown"
  end
end

def padded(index: Int) -> String
  digits = "#{index}"
  return digits if digits.length >= 6

  "#{"000000".slice(0, 6 - digits.length)}#{digits}"
end

def message_id(session_key: String, index: Int) -> String = "#{MSG_PREFIX}#{session_key}_#{padded(index)}"

def part_id(session_key: String, index: Int) -> String = "#{PRT_PREFIX}#{session_key}_#{padded(index)}"

## From the last model call: `input` and caches are that call's, `output` is the session sum, and
## `reasoning` stays 0 because Finn's usage has no reasoning split.
def tokens_of(snapshot: Protocol.Session) -> List[Int]
  case snapshot.usage
    some(usage) -> [usage.input, usage.output, 0, usage.cache_read, usage.cache_write]
    none -> [0, 0, 0, 0, 0]
  end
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
