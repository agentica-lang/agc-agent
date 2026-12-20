## The OpenCode v2 wire shapes the compat listener answers: `GET /api/info`, the reads of phase 2 and the
## `{_tag, message}` errors.
## Pure strings, no I/O. The keys are OpenCode's verbatim (camelCase `persistentPty` included), so this is
## encoded by hand instead of with a record codec, whose keys would be Finn's snake_case field names.

import Types from "opencode_types"

struct Info
  version: String
  pid: Int
  urls: List[String]
  tmp: String
end

def encode_info(info: Info) -> String
  urls = info.urls.map { |url| quoted(url) }.join(",")
  head = "{\"version\":#{quoted(info.version)},\"pid\":#{info.pid},\"urls\":[#{urls}]"
  tail = ",\"paths\":{\"tmp\":#{quoted(info.tmp)}},\"capabilities\":{\"persistentPty\":false}}"
  "#{head}#{tail}"
end

def encode_error(tag: String, message: String) -> String = "{\"_tag\":#{quoted(tag)},\"message\":#{quoted(message)}}"

## `MessageNotFoundError`: the session has no message with this id.
def encode_message_not_found(session_id: String, message_id: String) -> String
  base = "{\"_tag\":\"MessageNotFoundError\",\"sessionID\":#{quoted(session_id)},\"messageID\":#{quoted(message_id)}"
  "#{base},\"message\":#{quoted("Message not found: #{message_id}")}}"
end

## `SessionNotFoundError`.
def encode_session_not_found(session_id: String) -> String
  base = "{\"_tag\":\"SessionNotFoundError\",\"sessionID\":#{quoted(session_id)}"
  "#{base},\"message\":#{quoted("Session not found: #{session_id}")}}"
end

## `InvalidRequestError` for a body that does not decode: OpenCode's `kind: "Payload"`.
def encode_payload_error(message: String) -> String
  "{\"_tag\":\"InvalidRequestError\",\"message\":#{quoted(message)},\"kind\":\"Payload\"}"
end

## `InvalidRequestError` for a query that does not decode: OpenCode's `kind: "Query"`.
def encode_query_error(message: String) -> String
  "{\"_tag\":\"InvalidRequestError\",\"message\":#{quoted(message)},\"kind\":\"Query\"}"
end

## `InvalidRequestError` for a part of the path that is not valid: OpenCode's `kind: "Params"`.
def encode_params_error(message: String) -> String
  "{\"_tag\":\"InvalidRequestError\",\"message\":#{quoted(message)},\"kind\":\"Params\"}"
end

## `ConflictError`: `resource` is the id that is already used.
def encode_conflict(message: String, resource: String) -> String
  "{\"_tag\":\"ConflictError\",\"message\":#{quoted(message)},\"resource\":#{quoted(resource)}}"
end

## SessionBusyError: a write that needs the session idle came while it runs.
def encode_session_busy(session_id: String, message: String) -> String
  "{\"_tag\":\"SessionBusyError\",\"sessionID\":#{quoted(session_id)},\"message\":#{quoted(message)}}"
end

## The answer of a prompt: the user item that the inbox holds.
def encode_prompted(session_id: String, message_id: String, text: String, created_ms: Int) -> String
  head = (
    "{\"data\":{\"id\":#{quoted(message_id)},\"sessionID\":#{quoted(session_id)},\"time\":{\"created\":#{created_ms}}"
  )

  "#{head},\"type\":\"user\",\"payload\":{\"text\":#{quoted(text)}},\"delivery\":\"steer\"}}"
end

## The answer of a compact: the compaction item that was asked for, with its delivery.
def encode_compaction(session_id: String, message_id: String, delivery: String, created_ms: Int) -> String
  head = (
    "{\"data\":{\"id\":#{quoted(message_id)},\"sessionID\":#{quoted(session_id)},\"time\":{\"created\":#{created_ms}}"
  )

  "#{head},\"type\":\"compaction\",\"payload\":{},\"delivery\":#{quoted(delivery)}}}"
end

## The JSON string of a text, whatever its length.
def quoted(text: String) -> String = JSON.encode(JSON.from(text))

def encode_session_info(info: Types.SessionInfo) -> String
  model_text = ""
  case info.model_id
    some(model_id) -> model_text = ",\"model\":#{encode_model_ref(model_id, info.provider_id.unwrap_or(""))}"
    none -> nil
  end

  tokens = "{\"input\":#{info.tokens_input},\"output\":#{info.tokens_output},"
  cache = "{\"read\":#{info.cache_read},\"write\":#{info.cache_write}}"
  tokens = "#{tokens}\"reasoning\":#{info.tokens_reasoning},\"cache\":#{cache}}"

  time = "{\"created\":#{info.created_ms},\"updated\":#{info.updated_ms}"
  time = "#{time}#{opt_int_field("busy", info.busy_ms)}#{opt_int_field("idle", info.idle_ms)}"
  time = "#{time}#{opt_int_field("archived", info.archived_ms)}}"
  base = "{\"id\":#{quoted(info.id)},\"projectID\":#{quoted(info.project_id)}"
  base = "#{base}#{opt_string_field("agent", info.agent)}#{model_text}#{opt_string_field("outcome", info.outcome)}"
  base = "#{base}#{opt_string_field("parentID", info.parent)}"
  rest = ",\"cost\":#{info.cost},\"tokens\":#{tokens},\"time\":#{time}"
  rest = "#{rest}#{opt_string_field("title", info.title)},\"location\":{\"directory\":#{quoted(info.directory)}}}"
  "#{base}#{rest}"
end

def encode_session_list(infos: List[Types.SessionInfo], previous: Optional[String], next: Optional[String]) -> String
  encoded = infos.map { |info| encode_session_info(info) }.join(",")
  "{\"data\":[#{encoded}],\"cursor\":#{encode_cursor(previous, next)}}"
end

## The `{previous, next}` cursor object of a paged list; each side is an opaque string or an explicit null,
## as the recorded lists carry both keys always.
def encode_cursor(previous: Optional[String], next: Optional[String]) -> String
  previous_text = "null"
  case previous
    some(text) -> previous_text = quoted(text)
    none -> nil
  end

  next_text = "null"
  case next
    some(text) -> next_text = quoted(text)
    none -> nil
  end

  "{\"previous\":#{previous_text},\"next\":#{next_text}}"
end

## A model reference (`Model.Ref`): `id` is the bare model id, with its provider beside it;
## `provider/model` is only the string form `Ref.parse` accepts.
def encode_model_ref(id: String, provider_id: String) -> String
  "{\"id\":#{quoted(id)},\"providerID\":#{quoted(provider_id)}}"
end

def encode_location(info: Types.LocationInfo) -> String
  base = "{\"directory\":#{quoted(info.directory)}"
  case info.project
    some(project) ->
      named = "{\"id\":#{quoted(project.id)},\"directory\":#{quoted(project.directory)}"
      named = "#{named},\"canonical\":#{quoted(project.canonical)}}"
      "#{base},\"project\":#{named}}"

    none -> "#{base}}"
  end
end

## The `{location, data}` wrapper many reads answer with: the location is just its directory.
def encode_location_response(directory: String, data: String) -> String
  "{\"location\":{\"directory\":#{quoted(directory)}},\"data\":#{data}}"
end

## One entry of `fs/list` and `fs/find`: a path relative to the location, with a closing `/` for a folder.
def encode_fs_entry(path: String, directory: Bool) -> String
  kind = "file"
  if directory
    kind = "directory"
  end

  "{\"path\":#{quoted(path)},\"type\":\"#{kind}\"}"
end

## `FileNotFoundError`: the folder that a list names is not there (or is not a folder).
def encode_file_not_found(path: String, message: String) -> String
  "{\"_tag\":\"FileNotFoundError\",\"path\":#{quoted(path)},\"message\":#{quoted(message)}}"
end

## `LocationNotFoundError`: the location that a request names is not a folder.
def encode_location_not_found(directory: String) -> String
  location = "{\"directory\":#{quoted(directory)}}"
  message = quoted("Location not found: #{directory}")
  "{\"_tag\":\"LocationNotFoundError\",\"location\":#{location},\"message\":#{message}}"
end

def encode_project(project: Types.ProjectInfo) -> String
  time = "{\"created\":#{project.created_ms},\"updated\":#{project.updated_ms}"
  time = "#{time},\"active\":#{project.active_ms}}"
  base = "{\"id\":#{quoted(project.id)},\"canonical\":#{quoted(project.canonical)},\"vcs\":#{quoted(project.vcs)}"
  base = "#{base}#{opt_string_field("name", project.name)},\"time\":#{time},\"sandboxes\":[]}"
  base
end

def encode_project_list(projects: List[Types.ProjectInfo]) -> String
  "[#{projects.map { |project| encode_project(project) }.join(",")}]"
end

def encode_provider(provider: Types.ProviderInfo) -> String
  base = "{\"id\":#{quoted(provider.id)}#{opt_string_field("integrationID", provider.integration_id)}"
  base = "#{base},\"name\":#{quoted(provider.name)},\"activation\":#{quoted(provider.activation)}"
  "#{base},\"package\":#{quoted(provider.package)}}"
end

def encode_provider_list(directory: String, providers: List[Types.ProviderInfo]) -> String
  encoded = providers.map { |provider| encode_provider(provider) }.join(",")
  encode_location_response(directory, "[#{encoded}]")
end

def encode_model(model: Types.ModelInfo) -> String
  inputs = model.input_modalities.map { |each| quoted(each) }.join(",")
  outputs = model.output_modalities.map { |each| quoted(each) }.join(",")
  caps = "{\"tools\":#{bool_text(model.tools)},\"input\":[#{inputs}],\"output\":[#{outputs}]"
  caps = "#{caps},\"temperature\":#{bool_text(model.temperature)}}"
  cache_cost = "{\"read\":#{model.cache_read_cost},\"write\":#{model.cache_write_cost}}"
  cost = "[{\"input\":#{model.cost_input},\"output\":#{model.cost_output},\"cache\":#{cache_cost}}]"

  head = (
    "{\"id\":#{quoted(model.id)},\"modelID\":#{quoted(model.model_id)},\"providerID\":#{quoted(model.provider_id)}"
  )

  head = "#{head},\"name\":#{quoted(model.name)},\"capabilities\":#{caps},\"variants\":[]"
  tail = ",\"time\":{\"released\":#{model.released_ms}},\"cost\":#{cost},\"status\":#{quoted(model.status)}"
  limit = "{\"context\":#{model.context},\"output\":#{model.output_limit}}"
  tail = "#{tail},\"enabled\":#{bool_text(model.enabled)},\"limit\":#{limit}}"

  "#{head}#{tail}"
end

def encode_model_list(directory: String, models: List[Types.ModelInfo]) -> String
  encoded = models.map { |model| encode_model(model) }.join(",")
  encode_location_response(directory, "[#{encoded}]")
end

def encode_agent(agent: Types.AgentInfo) -> String
  rules = agent.permissions.map do |rule|
    "{\"action\":#{quoted(rule.action)},\"resource\":#{quoted(rule.resource)},\"effect\":#{quoted(rule.effect)}}"
  end

  request = "{\"settings\":{},\"headers\":{},\"body\":{}}"
  base = "{\"id\":#{quoted(agent.id)},\"name\":#{quoted(agent.name)},\"request\":#{request}"

  base = "#{base}#{opt_string_field("description", agent.description)},\"mode\":#{quoted(agent.mode)}"
  "#{base},\"hidden\":#{bool_text(agent.hidden)},\"permissions\":[#{rules.join(",")}]}"
end

def encode_agent_list(directory: String, agents: List[Types.AgentInfo]) -> String
  encoded = agents.map { |agent| encode_agent(agent) }.join(",")
  encode_location_response(directory, "[#{encoded}]")
end

def encode_config_entries(entries: List[Types.ConfigEntry]) -> String
  encoded = entries.map { |entry| "{\"type\":#{quoted(entry.kind)},\"path\":#{quoted(entry.path)}}" }.join(",")
  "[#{encoded}]"
end

## A user message that waits for a turn to read it: an inbox item as `GET /api/session/ID/inbox` lists it.
def encode_inbox_item(id: String, session: String, text: String, created_ms: Int) -> String
  head = "{\"id\":#{quoted(id)},\"sessionID\":#{quoted(session)},\"time\":{\"created\":#{created_ms}}"
  "#{head},\"type\":\"user\",\"payload\":{\"text\":#{quoted(text)}},\"delivery\":\"steer\"}"
end

## `RpcError`: an rpcID or method Finn does not serve. The app reads `type` and `message` and gives up.
def encode_rpc_error(kind: String, message: String) -> String
  "{\"_tag\":\"RpcError\",\"type\":#{quoted(kind)},\"message\":#{quoted(message)}}"
end

def encode_context_step(step: Types.ContextStep) -> String
  base = "{\"seq\":#{step.seq},\"messageID\":#{quoted(step.message_id)},\"prompt\":#{step.prompt}"
  base = "#{base},\"input\":#{step.input},\"output\":#{step.output},\"reasoning\":#{step.reasoning}"
  base = "#{base},\"cacheRead\":#{step.cache_read},\"cacheWrite\":#{step.cache_write},\"delta\":#{step.delta}"
  "#{base},\"label\":#{quoted(step.label)}}"
end

## `SessionContextUsage.Info`: the prompt parts and buckets are empty by construction (the handler has no
## honest split of them), so the answer calls its source `estimated`.
def encode_context_usage(info: Types.ContextUsageInfo) -> String
  model_text = ""
  case info.window_model_id
    some(model_id) -> model_text = ",\"model\":#{encode_model_ref(model_id, info.window_provider_id)}"
    none -> nil
  end

  window = "{\"measured\":#{info.window_measured},\"limit\":#{info.window_limit}"
  window = "#{window},\"lastOutput\":#{info.window_last_output},\"lastReasoning\":#{info.window_last_reasoning}"
  window = "#{window}#{model_text}}"
  last = "{\"input\":#{info.cache_last_input},\"cacheRead\":#{info.cache_last_read}"
  last = "#{last},\"cacheWrite\":#{info.cache_last_write}}"
  session = "{\"input\":#{info.cache_session_input},\"cacheRead\":#{info.cache_session_read}"
  session = "#{session},\"cacheWrite\":#{info.cache_session_write}}"
  cache = "{\"last\":#{last},\"session\":#{session},\"misses\":#{info.cache_misses}}"
  media = "{\"count\":#{info.media_count},\"bytes\":#{info.media_bytes}}"
  prompt = "{\"source\":\"estimated\",\"system\":[],\"tools\":[]}"
  steps = info.steps.map { |step| encode_context_step(step) }.join(",")

  head = "{\"sessionID\":#{quoted(info.session_id)},\"throughSeq\":#{info.through_seq}"
  head = "#{head},\"compacted\":#{bool_text(info.compacted)},\"compactionCount\":#{info.compaction_count}"
  head = "#{head},\"estimatedTotal\":#{info.estimated_total},\"window\":#{window},\"cache\":#{cache}"
  "#{head},\"media\":#{media},\"prompt\":#{prompt},\"buckets\":[],\"steps\":[#{steps}]}"
end

## `SessionContextUsage.RawInfo`: every part is a message of the context, in wire order.
def encode_raw_info(info: Types.RawInfo) -> String
  model_text = ""
  case info.model_id
    some(model_id) -> model_text = ",\"model\":#{encode_model_ref(model_id, info.provider_id)}"
    none -> nil
  end

  parts = info.parts.map do |part|
    base = "{\"index\":#{part.index},\"slot\":\"messages\",\"wire\":#{quoted(part.wire)}"
    base = "#{base},\"role\":#{quoted(part.role)},\"category\":\"chat\",\"title\":#{quoted(part.title)}"
    "#{base},\"chars\":#{part.chars},\"tokens\":#{part.tokens},\"offsetTokens\":#{part.offset_tokens}}"
  end

  head = "{\"sessionID\":#{quoted(info.session_id)},\"throughSeq\":#{info.through_seq},\"source\":\"estimated\""
  "#{head}#{model_text},\"measuredPrompt\":#{info.measured_prompt},\"parts\":[#{parts.join(",")}]}"
end

def encode_command(command: Types.CommandInfo) -> String
  "{\"name\":#{quoted(command.name)}#{opt_string_field("description", command.description)}}"
end

def encode_skill(skill: Types.SkillInfo) -> String
  autoinvoke_text = ""
  case skill.autoinvoke
    some(flag) -> autoinvoke_text = ",\"autoinvoke\":#{bool_text(flag)}"
    none -> nil
  end

  base = "{\"id\":#{quoted(skill.id)},\"name\":#{quoted(skill.name)}"
  base = "#{base}#{opt_string_field("description", skill.description)}#{autoinvoke_text}"
  "#{base},\"path\":#{quoted(skill.path)},\"content\":#{quoted(skill.content)}}"
end

def encode_mcp_server(server: Types.McpServerInfo) -> String
  status = "{\"status\":#{quoted(server.status)}#{opt_string_field("error", server.error)}}"
  "{\"name\":#{quoted(server.name)},\"status\":#{status}}"
end

## `Job.Shell`, the one background job kind Finn answers.
def encode_job(job: Types.JobInfo) -> String
  base = "{\"kind\":\"shell\",\"id\":#{quoted(job.id)},\"sessionID\":#{quoted(job.session_id)}"
  base = "#{base},\"status\":#{quoted(job.status)},\"shellID\":#{quoted(job.shell_id)}"
  "#{base},\"command\":#{quoted(job.command)},\"time\":#{encode_span(job.started_ms, job.completed_ms)}}"
end

## `Shell.Info` of a background job: no path of its output file and no pid (Finn gives neither).
def encode_shell(shell: Types.ShellInfo) -> String
  base = "{\"id\":#{quoted(shell.id)},\"status\":#{quoted(shell.status)},\"command\":#{quoted(shell.command)}"
  base = "#{base},\"cwd\":#{quoted(shell.cwd)},\"shell\":\"bash\",\"file\":\"\"#{opt_int_field("exit", shell.exit)}"
  base = "#{base},\"metadata\":{\"sessionID\":#{quoted(shell.session_id)}}"
  "#{base},\"time\":#{encode_span(shell.started_ms, shell.completed_ms)}}"
end

## The data of `shell.exited`.
def encode_shell_exited(shell: Types.ShellInfo) -> String
  "{\"id\":#{quoted(shell.id)}#{opt_int_field("exit", shell.exit)},\"status\":#{quoted(shell.status)}}"
end

## `Shell.Output`: one page of the output of a shell command.
def encode_shell_output(text: String, cursor: Int, size: Int) -> String
  "{\"output\":#{quoted(text)},\"cursor\":#{cursor},\"size\":#{size},\"truncated\":false}"
end

## `ShellNotFoundError`.
def encode_shell_not_found(id: String) -> String
  base = "{\"_tag\":\"ShellNotFoundError\",\"id\":#{quoted(id)}"
  "#{base},\"message\":#{quoted("Shell command not found: #{id}")}}"
end

def opt_string_field(name: String, value: Optional[String]) -> String
  case value
    some(text) -> ",\"#{name}\":#{quoted(text)}"
    none -> ""
  end
end

private

def encode_span(started_ms: Int, completed_ms: Optional[Int]) -> String
  "{\"started\":#{started_ms}#{opt_int_field("completed", completed_ms)}}"
end

def opt_int_field(name: String, value: Optional[Int]) -> String
  case value
    some(number) -> ",\"#{name}\":#{number}"
    none -> ""
  end
end

def bool_text(value: Bool) -> String
  if value
    "true"
  else
    "false"
  end
end
