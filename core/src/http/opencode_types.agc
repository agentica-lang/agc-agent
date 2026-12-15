## The record shapes of the OpenCode compat reads (phase 2): sessions, location, projects, providers,
## models, agents and config entries. Encoded by `opencode_wire`; declared here so every struct
## precedes every function, as the analyzer requires.

## One session as the app reads it (`Session.Info`): ids already translated by the caller.
struct SessionInfo
  id: String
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
