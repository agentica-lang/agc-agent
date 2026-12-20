## The record shapes of the OpenCode compat reads (phase 2): sessions, location, projects, providers,
## models, agents and config entries. Encoded by `opencode_wire`; declared here so every struct
## precedes every function, as the analyzer requires.

## One session as the app reads it (`Session.Info`): ids already translated by the caller.
struct SessionInfo
  id: String
  parent: Optional[String] = none
  project_id: String
  cost: Float = 0.0
  tokens_input: Int = 0
  tokens_output: Int = 0
  tokens_reasoning: Int = 0
  cache_read: Int = 0
  cache_write: Int = 0
  created_ms: Int = 0
  updated_ms: Int = 0
  directory: String = ""
  agent: Optional[String] = none
  outcome: Optional[String] = none
  busy_ms: Optional[Int] = none
  idle_ms: Optional[Int] = none
  archived_ms: Optional[Int] = none
  title: Optional[String] = none
  model_id: Optional[String] = none
  provider_id: Optional[String] = none
end

## The project a location belongs to (`Location.Info.project`).
struct ProjectRef
  id: String
  directory: String
  canonical: String
end

## `GET /api/location`: the directory and its project.
struct LocationInfo
  directory: String
  project: Optional[ProjectRef] = none
end

## One project of `GET /api/project` (`Project.Info` without the optional icon/commands).
struct ProjectInfo
  id: String
  canonical: String
  vcs: String = "git"
  name: Optional[String] = none
  created_ms: Int = 0
  updated_ms: Int = 0
  active_ms: Int = 0
end

## One provider (`Provider.Info` without compatibility overlays).
struct ProviderInfo
  id: String
  name: String
  activation: String = "auto"
  package: String = ""
  integration_id: Optional[String] = none
end

## One model (`Model.Info` with the schema's own defaults for what Finn does not know).
struct ModelInfo
  id: String
  model_id: String
  provider_id: String
  name: String
  tools: Bool = true
  input_modalities: List[String]
  output_modalities: List[String]
  temperature: Bool = true
  context: Int = 200_000
  output_limit: Int = 32_000
  status: String = "active"
  enabled: Bool = true
  released_ms: Int = 0
  cost_input: Float = 0.0
  cost_output: Float = 0.0
  cache_read_cost: Float = 0.0
  cache_write_cost: Float = 0.0
end

## One permission rule of an agent (`Permission.Rule`).
struct PermissionRule
  action: String
  resource: String
  effect: String
end

## One agent (`Agent.Info` without a model or per-request overrides).
struct AgentInfo
  id: String
  name: String
  mode: String = "primary"
  hidden: Bool = false
  description: Optional[String] = none
  permissions: List[PermissionRule] = []
end

## One config entry (`Config.Entry`): a file the server read its configuration from.
struct ConfigEntry
  kind: String
  path: String
end

## What a sessions-list cursor carries: the page's order and filters with its offset, so following the
## cursor needs no other parameter (the upstream contract). Offsets can shift if a session is updated
## between pages; upstream anchors by id and time instead.
struct SessionCursor
  order: String
  start: Int
  directory: String
  project: String
  search: String
  archived: String
  parent: String
end

## What a messages cursor carries: its order and type filter with its offset.
struct MessagesCursor
  order: String
  start: Int
  kind: String
end

## One step of `SessionContextUsage.Info`: the last model call Finn measured, when it has one.
struct ContextStep
  seq: Int
  message_id: String
  prompt: Int
  input: Int
  output: Int
  reasoning: Int
  cache_read: Int
  cache_write: Int
  delta: Int
  label: String
end

## `SessionContextUsage.Info` as Finn can answer it: `window.measured` is the last call's measured prompt
## (0 when no call was measured) and `estimated_total` is the estimate over the context text either way; the
## prompt parts and the buckets are empty (their source says `estimated`).
struct ContextUsageInfo
  session_id: String
  through_seq: Int
  compacted: Bool
  compaction_count: Int
  estimated_total: Int
  window_measured: Int
  window_limit: Int
  window_last_output: Int
  window_last_reasoning: Int = 0
  window_model_id: Optional[String] = none
  window_provider_id: String = ""
  cache_last_input: Int = 0
  cache_last_read: Int = 0
  cache_last_write: Int = 0
  cache_session_input: Int = 0
  cache_session_read: Int = 0
  cache_session_write: Int = 0
  cache_misses: Int = 0
  media_count: Int = 0
  media_bytes: Int = 0
  steps: List[ContextStep] = []
end

## One part of `SessionContextUsage.RawInfo`: one public message, its wire and its estimated tokens.
struct RawPart
  index: Int
  wire: String
  role: String
  title: String
  chars: Int
  tokens: Int
  offset_tokens: Int
end

## `SessionContextUsage.RawInfo`: the messages of the context, estimated.
struct RawInfo
  session_id: String
  through_seq: Int
  measured_prompt: Int
  parts: List[RawPart]
  model_id: Optional[String] = none
  provider_id: String = ""
end

## One command of `GET /api/command` (`Command.Info`).
struct CommandInfo
  name: String
  description: Optional[String] = none
end

## One skill of `GET /api/skill` (`Skill.Info`).
struct SkillInfo
  id: String
  name: String
  path: String
  content: String
  description: Optional[String] = none
  autoinvoke: Optional[Bool] = none
end

## One MCP server of `GET /api/mcp` (`Mcp.Server`): status is the literal the app expects.
struct McpServerInfo
  name: String
  status: String
  error: Optional[String] = none
end

## One background job of `GET /api/experimental/job` (`Job.Shell`): the only kind Finn has.
struct JobInfo
  id: String
  session_id: String
  status: String
  shell_id: String
  command: String
  started_ms: Int
  completed_ms: Optional[Int] = none
end

## The background job that the id of a shell names.
struct ShellRef
  session: String
  job: String
  started_ms: Int
end

## One shell command (`Shell.Info`): `file` is empty, the output is read with its route.
struct ShellInfo
  id: String
  status: String
  command: String
  cwd: String
  session_id: String
  started_ms: Int
  exit: Optional[Int] = none
  completed_ms: Optional[Int] = none
end
