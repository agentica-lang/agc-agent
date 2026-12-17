## Synthesis of the OpenCode catalog reads from Finn's own: providers and models from `ProviderList`,
## the one `build` agent, and location/project/config shapes. Pure records in, `Types` out.

import Config from "../config/config"
import Protocol from "pkg/protocol/protocol"
import Types from "opencode_types"
import OpencodeSessions from "opencode_sessions"

def providers(list: Protocol.ProviderList) -> List[Types.ProviderInfo]
  list.providers.map { |provider| Types.ProviderInfo(id: provider.name, name: provider.name) }
end

def models(providers: List[Protocol.ProviderInfo]) -> List[Types.ModelInfo]
  all: List[Types.ModelInfo] = []
  for provider in providers
    for model in provider.models
      # `default` is Finn's sentinel for "no model chosen", resolved when a session runs; never offer it.
      if model != Config.DEFAULT_MODEL
        all = all.push(model_info(provider.name, model, provider.images.include?(model)))
      end
    end
  end

  all
end

def model_info(provider_id: String, model: String, images: Bool) -> Types.ModelInfo
  inputs = ["text"]
  if images
    inputs = ["text", "image"]
  end

  Types.ModelInfo(
    id: model,
    model_id: model,
    provider_id: provider_id,
    name: model,
    input_modalities: inputs,
    output_modalities: ["text"],
  )
end

## The default model: the first model of the provider a session names none for, else the first offered.
def default_model(list: Protocol.ProviderList) -> Optional[Types.ModelInfo]
  all = models(list.providers)
  for model in all
    return some(model) if model.provider_id == list.provider
  end

  if all.empty?
    none
  else
    some(all[0])
  end
end

## The listed model of this name, if the catalog offers it.
def model_named(list: Protocol.ProviderList, provider_id: String, name: String) -> Optional[Types.ModelInfo]
  for model in models(list.providers)
    return some(model) if model.provider_id == provider_id and model.model_id == name
  end

  none
end

## The one agent the compat listener offers: the recorded `build` agent, name, description and permissions.
def agent() -> Types.AgentInfo
  Types.AgentInfo(
    id: "build",
    name: "Build",
    description: some("The default agent. Executes tools based on configured permissions."),
    permissions: [
      Types.PermissionRule(action: "*", resource: "*", effect: "allow"),
      Types.PermissionRule(action: "read", resource: "*.env", effect: "ask"),
      Types.PermissionRule(action: "read", resource: "*.env.*", effect: "ask"),
      Types.PermissionRule(action: "read", resource: "*.env.example", effect: "allow"),
      Types.PermissionRule(action: "question", resource: "*", effect: "allow"),
      Types.PermissionRule(action: "browser", resource: "*", effect: "deny"),
      Types.PermissionRule(action: "skill", resource: "browser", effect: "deny"),
    ],
  )
end

def agent_by_id(id: String) -> Optional[Types.AgentInfo]
  return some(agent()) if id == "build"

  none
end

def location(directory: String) -> Types.LocationInfo
  project = Types.ProjectRef(id: OpencodeSessions.project_id(directory), directory: directory, canonical: directory)
  Types.LocationInfo(directory: directory, project: some(project))
end

## Finn does not tell a project's VCS or age here: `git` and zero times are the documented approximation.
def project(directory: String) -> Types.ProjectInfo
  Types.ProjectInfo(id: OpencodeSessions.project_id(directory), canonical: directory)
end

## One project per distinct folder, in first-seen order.
def projects(directories: List[String]) -> List[Types.ProjectInfo]
  seen: List[String] = []
  all: List[Types.ProjectInfo] = []
  for directory in directories
    if not seen.include?(directory)
      seen = seen.push(directory)
      all = all.push(project(directory))
    end
  end

  all
end

## Finn's config file is not named in `Options`, so the compat config answers no entries for now.
def config_entries() -> List[Types.ConfigEntry] = []
