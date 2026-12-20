import HTTP from "std/http"
import Testing from "pkg/bond/testing"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Catalog from "../src/providers/catalog"
import OpencodeApp from "../src/http/opencode_app"
import Translate from "../src/http/opencode_sessions"
import Fake from "support/fake_llm"
import H from "support/harness"

def good() -> List[HTTP.Header] = [HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")]

def compat(h: H.Harness, path: String) -> Result[HTTP.Response]
  Exchange.whole("GET", "#{h.compat_url}#{path}", "".bytes, good(), HTTP.ClientOptions(timeout_ms: 10000))
end

def body_of(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

def oc_session(id: String) -> String = "ses_#{id}"

def cursor_next(body: String) -> String
  case body.index_of("\"next\":\"")
    some(start) ->
      rest = body.slice(start + 8, body.length - start - 8)
      case rest.index_of("\"")
        some(end_at) -> rest.slice(0, end_at)
        none -> ""
      end

    none -> ""
  end
end

def cursor_previous(body: String) -> String
  case body.index_of("\"previous\":\"")
    some(start) ->
      rest = body.slice(start + 12, body.length - start - 12)
      case rest.index_of("\"")
        some(end_at) -> rest.slice(0, end_at)
        none -> ""
      end

    none -> ""
  end
end

def in_query(token: String) -> String = token.replace("%", "%25").replace("|", "%7C")

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def object_keys(json: JSON.Value) -> List[String]
  case JSON.node(json)
    JSON.Node.Object(map) -> map.keys.sort
    _ -> []
  end
end

def array_items(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

def int_field(json: JSON.Value, key: String) -> Int = JSON.int(JSON.get(json, key).unwrap_or(JSON.null)).unwrap_or(0)

## The models.dev catalog of the fixtures, served on localhost: body runs with it started and loaded.
def with_catalog(body: Fn[Catalog.Catalog, Result[Void]]) -> Result[Void]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  dir = "#{tmp}/core-compat-catalog-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  json = try Fake.fixture("models_dev/api.json")
  handler = ->(_request: HTTP.Request) {
    ok(HTTP.Response(status: 200, headers: [HTTP.Header(name: "Content-Type", value: "application/json")], body: json))
  }

  http = try HTTP.serve("127.0.0.1", 0, HTTP.app(handler))
  catalog = Catalog.start(
    Catalog.Options(url: "http://127.0.0.1:#{HTTP.local_port(http)}/api.json", cache: "#{dir}/models.json"),
  )

  result = body.call(catalog)
  Catalog.stop(catalog)
  HTTP.close_server(http)
  _ = HTTP.wait(http)
  _ = Path.remove(dir)
  result
end

# The session list, one session and the active map answer the OpenCode shapes, translated from Finn ids.
def test_the_session_reads_answer_the_open_code_shapes() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], compat_password: "secret")) do |h|
    empty = try body_of(try compat(h, "/api/session"))
    try Test.eq(empty, "{\"data\":[],\"cursor\":{\"previous\":null,\"next\":null}}")
    fixture = try JSON.parse(try File.read_text("tests/fixtures/opencode/session.list.json"))
    empty_parsed = try JSON.parse(empty)
    try Test.eq(object_keys(empty_parsed), object_keys(fixture))
    try Test.eq(object_keys(field(empty_parsed, "cursor")), object_keys(field(fixture, "cursor")))
    active = try body_of(try compat(h, "/api/session/active"))
    try Test.eq(active, "{\"data\":{}}")

    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Alpha title.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    listed = try body_of(try compat(h, "/api/session?location%5Bdirectory%5D=#{h.work}"))
    try Test.assert(listed.include?("\"id\":\"#{oc_session(id)}\""), "the list: #{listed}")
    try Test.assert(listed.include?("\"projectID\":\"prj_"), "the list: #{listed}")

    # The server's list carries every key the recorded phase 0 list carries, at every level.
    listed_parsed = try JSON.parse(listed)
    fixture_items = array_items(field(fixture, "data"))
    server_items = array_items(field(listed_parsed, "data"))
    try Test.eq(server_items.size, fixture_items.size)
    try Test.eq(object_keys(listed_parsed), object_keys(fixture))
    try Test.eq(object_keys(field(listed_parsed, "cursor")), object_keys(field(fixture, "cursor")))
    for key in object_keys(fixture_items[0])
      try Test.assert(object_keys(server_items[0]).include?(key), "the list item #{key}: #{listed}")
    end

    for key in ["tokens", "time", "location"]
      try Test.eq(object_keys(field(server_items[0], key)), object_keys(field(fixture_items[0], key)))
    end

    try Test.eq(
      object_keys(field(field(server_items[0], "tokens"), "cache")),
      object_keys(field(field(fixture_items[0], "tokens"), "cache")),
    )

    one = try body_of(try compat(h, "/api/session/#{oc_session(id)}"))
    try Test.assert(one.include?("\"location\":{\"directory\":\"#{h.work}\"}"), "the session: #{one}")
    try Test.assert(
      one.include?("\"model\":{\"id\":\"qwen2.5-0.5b-instruct\",\"providerID\":\"local\"}"),
      "the session: #{one}",
    )

    parsed = try JSON.parse(one)
    data = JSON.get(parsed, "data").unwrap_or(JSON.object({}))
    model = JSON.get(data, "model").unwrap_or(JSON.object({}))
    try Test.eq(JSON.string(JSON.get(model, "id").unwrap_or(JSON.from(""))).unwrap_or(""), "qwen2.5-0.5b-instruct")
    try Test.eq(JSON.string(JSON.get(model, "providerID").unwrap_or(JSON.from(""))).unwrap_or(""), "local")
    tokens = JSON.get(data, "tokens").unwrap_or(JSON.object({}))
    try Test.assert(JSON.get(tokens, "input").ok?, "the tokens: #{one}")
    updated_ms = int_field(field(data, "time"), "updated")
    try Test.assert(updated_ms > 0, "the detail time: #{one}")
    try Test.eq(updated_ms, int_field(field(server_items[0], "time"), "updated"))
    messages = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?order=asc"))
    try Test.assert(messages.include?("\"created\":#{updated_ms}"), "the message times: #{messages}")
    try Test.assert(not messages.include?("\"created\":0"), "the message times: #{messages}")

    missing = try compat(h, "/api/session/ses_nope")
    try Test.eq(missing.status, 404)
    missing_body = try body_of(missing)
    try Test.assert(missing_body.include?("SessionNotFoundError"), "the 404: #{missing_body}")
    searched = try body_of(try compat(h, "/api/session?search=Alpha"))
    try Test.assert(searched.include?(oc_session(id)), "the search: #{searched}")
    unsearched = try body_of(try compat(h, "/api/session?search=Beta"))
    try Test.assert(not unsearched.include?(oc_session(id)), "the search: #{unsearched}")
    projected = try body_of(try compat(h, "/api/session?project=#{Translate.project_id(h.work)}"))
    try Test.assert(projected.include?(oc_session(id)), "the project filter: #{projected}")
    archived = try body_of(try compat(h, "/api/session?archived=true"))
    try Test.eq(archived, "{\"data\":[],\"cursor\":{\"previous\":null,\"next\":null}}")
    try Test.eq(
      try body_of(try compat(h, "/api/session?parentID=#{oc_session(id)}")),
      "{\"data\":[],\"cursor\":{\"previous\":null,\"next\":null}}",
    )

    top_level = try body_of(try compat(h, "/api/session?parentID=null"))
    try Test.assert(top_level.include?(oc_session(id)), "the null parent: #{top_level}")
    try Test.eq((try compat(h, "/api/session?limit=0")).status, 400)
    try Test.eq((try compat(h, "/api/session?order=sideways")).status, 400)
    Test.eq((try compat(h, "/api/session?archived=yes")).status, 400)
  end
end

# A finished turn's history groups into user and assistant messages (tool part included), ids are stable
# between calls, and limit/cursor/type page over the messages.
def test_messages_group_the_turn_and_page() -> Result[Void]
  H.using(H.Setup(replies: ["bash_echo.sse", "text.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello with echo.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    asked = try H.approval(sub)
    _ = try H.approve(h, id, asked.approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)

    path = "/api/session/#{oc_session(id)}/message?order=asc"
    all = try body_of(try compat(h, path))
    try Test.assert(all.include?("\"type\":\"user\""), "the messages: #{all}")
    try Test.assert(all.include?("\"type\":\"assistant\""), "the messages: #{all}")
    try Test.assert(all.include?("\"type\":\"tool\""), "the messages: #{all}")
    try Test.assert(all.include?("\"name\":\"shell\""), "the messages: #{all}")
    try Test.assert(all.include?("Hello"), "the messages: #{all}")
    try Test.assert(all.include?("\"id\":\"qwen2.5-0.5b-instruct\""), "the messages: #{all}")
    try Test.assert(not all.include?("sessionID"), "the messages: #{all}")

    again = try body_of(try compat(h, path))
    try Test.eq(again, all)

    first = try body_of(try compat(h, "#{path}&limit=1"))
    try Test.assert(first.include?("\"type\":\"user\""), "the first page: #{first}")
    try Test.assert(not first.include?("\"type\":\"assistant\""), "the first page: #{first}")
    first_items = array_items(field(try JSON.parse(first), "data"))
    try Test.eq(first_items.size, 1)
    try Test.eq(JSON.string(field(first_items[0], "type")).unwrap_or(""), "user")
    next = cursor_next(first)
    try Test.assert(not next.empty?, "the first page: #{first}")
    base = "/api/session/#{oc_session(id)}/message"
    second = try body_of(try compat(h, "#{base}?limit=1&cursor=#{in_query(next)}"))
    try Test.assert(second.include?("\"type\":\"assistant\""), "the second page: #{second}")
    try Test.assert(not second.include?("\"type\":\"user\""), "the second page: #{second}")
    second_items = array_items(field(try JSON.parse(second), "data"))
    try Test.eq(second_items.size, 1)
    try Test.eq(JSON.string(field(second_items[0], "type")).unwrap_or(""), "assistant")
    second_model = field(second_items[0], "model")
    try Test.eq(JSON.string(field(second_model, "id")).unwrap_or(""), "qwen2.5-0.5b-instruct")
    try Test.eq(JSON.string(field(second_model, "providerID")).unwrap_or(""), "local")

    only_user = try body_of(try compat(h, "#{path}&type=user"))
    try Test.assert(not only_user.include?("\"type\":\"assistant\""), "the user page: #{only_user}")

    previous = cursor_previous(second)
    try Test.assert(not previous.empty?, "the second page: #{second}")
    back = try body_of(try compat(h, "#{base}?limit=1&cursor=#{in_query(previous)}"))
    try Test.assert(back.include?("\"type\":\"user\""), "the previous page: #{back}")
    try Test.assert(not back.include?("\"type\":\"assistant\""), "the previous page: #{back}")

    only_assistant = try body_of(try compat(h, "#{base}?type=assistant"))
    try Test.assert(only_assistant.include?("\"type\":\"assistant\""), "the assistant page: #{only_assistant}")
    try Test.assert(not only_assistant.include?("\"type\":\"user\""), "the assistant page: #{only_assistant}")
    try Test.eq((try compat(h, "#{base}?type=bogus")).status, 400)
    try Test.eq((try compat(h, "#{base}?limit=201")).status, 400)
    try Test.eq((try compat(h, "#{base}?cursor=bogus")).status, 400)
    try Test.eq(
      try body_of(try compat(h, "#{base}?type=system")),
      "{\"data\":[],\"cursor\":{\"previous\":null,\"next\":null}}",
    )

    Test.eq((try compat(h, "/api/session/ses_nope/message")).status, 404)
  end
end

# Models, providers, agents, location, projects and config answer from what the server offers.
def test_the_catalog_reads_answer_their_shapes() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    _ = try H.new_session(h)

    models = try body_of(try compat(h, "/api/model"))
    try Test.assert(models.include?("\"location\":{\"directory\":"), "the models: #{models}")
    try Test.assert(models.include?("\"modelID\":"), "the models: #{models}")
    model_items = array_items(field(try JSON.parse(models), "data"))
    try Test.eq(model_items.size, 1)
    try Test.eq(JSON.string(field(model_items[0], "id")).unwrap_or(""), "qwen2.5-0.5b-instruct")
    try Test.eq(JSON.string(field(model_items[0], "modelID")).unwrap_or(""), "qwen2.5-0.5b-instruct")
    try Test.eq(JSON.string(field(model_items[0], "providerID")).unwrap_or(""), "local")

    default = try body_of(try compat(h, "/api/model/default"))
    try Test.assert(default.include?("qwen2.5-0.5b-instruct"), "the default model: #{default}")

    providers = try body_of(try compat(h, "/api/provider"))
    try Test.assert(providers.include?("\"id\":\"local\""), "the providers: #{providers}")
    provider_items = array_items(field(try JSON.parse(providers), "data"))
    try Test.eq(provider_items.map { |item| JSON.string(field(item, "id")).unwrap_or("") }, ["anthropic", "local"])
    for item in provider_items
      try Test.assert(object_keys(item).include?("activation"), "the provider: #{providers}")
      try Test.assert(object_keys(item).include?("package"), "the provider: #{providers}")
    end

    denied = try Exchange.whole(
      "GET",
      "#{h.compat_url}/api/provider",
      "".bytes,
      [],
      HTTP.ClientOptions(timeout_ms: 10000),
    )

    try Test.eq(denied.status, 401)
    one_provider = try body_of(try compat(h, "/api/provider/local"))
    try Test.assert(one_provider.include?("\"id\":\"local\""), "the provider: #{one_provider}")
    try Test.eq((try compat(h, "/api/provider/nope")).status, 404)

    agents = try body_of(try compat(h, "/api/agent"))
    try Test.assert(agents.include?("\"id\":\"build\""), "the agents: #{agents}")
    agent_items = array_items(field(try JSON.parse(agents), "data"))
    try Test.eq(agent_items.size, 1)
    try Test.eq(JSON.string(field(agent_items[0], "name")).unwrap_or(""), "Build")
    try Test.eq(
      JSON.string(field(agent_items[0], "description")).unwrap_or(""),
      "The default agent. Executes tools based on configured permissions.",
    )

    rules = array_items(field(agent_items[0], "permissions"))
    try Test.eq(rules.size, 7)
    try Test.assert(
      agents.include?("\"action\":\"question\",\"resource\":\"*\",\"effect\":\"allow\""),
      "the agent rules: #{agents}",
    )

    try Test.assert(
      agents.include?("\"action\":\"browser\",\"resource\":\"*\",\"effect\":\"deny\""),
      "the agent rules: #{agents}",
    )

    try Test.assert(
      agents.include?("\"action\":\"skill\",\"resource\":\"browser\",\"effect\":\"deny\""),
      "the agent rules: #{agents}",
    )

    one_agent = try body_of(try compat(h, "/api/agent/build"))
    try Test.assert(one_agent.include?("\"id\":\"build\""), "the agent: #{one_agent}")
    try Test.eq((try compat(h, "/api/agent/nope")).status, 404)

    location = try body_of(try compat(h, "/api/location?location%5Bdirectory%5D=#{h.work}"))
    try Test.assert(location.include?("\"directory\":\"#{h.work}\""), "the location: #{location}")
    try Test.assert(location.include?("\"project\":{\"id\":\"prj_"), "the location: #{location}")
    located = try body_of(
      try Exchange.whole(
        "GET",
        "#{h.compat_url}/api/location",
        "".bytes,
        good().push(HTTP.Header(name: "x-opencode-directory", value: h.work)),
        HTTP.ClientOptions(timeout_ms: 10000),
      ),
    )

    try Test.assert(located.include?("\"directory\":\"#{h.work}\""), "the header location: #{located}")

    projects = try body_of(try compat(h, "/api/project"))
    try Test.assert(projects.include?("\"canonical\":\"#{h.work}\""), "the projects: #{projects}")

    config = try body_of(try compat(h, "/api/config"))
    Test.eq(config, "[]")
  end
end

# A sessions cursor carries its order: following it without repeating `order` reaches the other session.
def test_the_session_list_pages_without_repeating_the_order() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    try Dir.mkdir("#{h.work}/other")
    first_id = try H.new_session(h)
    second_id = try H.new_session_in(h, "#{h.work}/other")
    page1 = try body_of(try compat(h, "/api/session?order=asc&limit=1"))
    try Test.assert(
      page1.include?(oc_session(first_id)) or page1.include?(oc_session(second_id)),
      "the first page: #{page1}",
    )

    first_seen = oc_session(second_id)
    if page1.include?(oc_session(first_id))
      first_seen = oc_session(first_id)
    end

    other_seen = oc_session(first_id)
    if page1.include?(oc_session(first_id))
      other_seen = oc_session(second_id)
    end

    next = cursor_next(page1)
    try Test.assert(not next.empty?, "the first page: #{page1}")
    page2 = try body_of(try compat(h, "/api/session?limit=1&cursor=#{in_query(next)}"))
    try Test.assert(page2.include?(other_seen), "the second page: #{page2}")
    try Test.assert(not page2.include?(first_seen), "the second page: #{page2}")

    # Naming a directory or a project lists only the session of that folder, never the other one's.
    in_work = try body_of(try compat(h, "/api/session?location%5Bdirectory%5D=#{h.work}"))
    try Test.assert(in_work.include?(oc_session(first_id)), "in the work folder: #{in_work}")
    try Test.assert(not in_work.include?(oc_session(second_id)), "in the work folder: #{in_work}")
    in_other = try body_of(try compat(h, "/api/session?location%5Bdirectory%5D=#{h.work}/other"))
    try Test.assert(in_other.include?(oc_session(second_id)), "in the other folder: #{in_other}")
    try Test.assert(not in_other.include?(oc_session(first_id)), "in the other folder: #{in_other}")
    work_project = try body_of(try compat(h, "/api/session?project=#{Translate.project_id(h.work)}"))
    try Test.assert(work_project.include?(oc_session(first_id)), "the work project: #{work_project}")
    try Test.assert(not work_project.include?(oc_session(second_id)), "the work project: #{work_project}")
    other_project = try body_of(try compat(h, "/api/session?project=#{Translate.project_id("#{h.work}/other")}"))
    try Test.assert(other_project.include?(oc_session(second_id)), "the other project: #{other_project}")
    try Test.assert(not other_project.include?(oc_session(first_id)), "the other project: #{other_project}")
    Test.eq((try compat(h, "/api/session?cursor=bogus")).status, 400)
  end
end

def session_ids_of(body: String) -> Result[List[String]]
  case JSON.node(field(try JSON.parse(body), "data"))
    JSON.Node.Array(items) ->
      ok(items.map { |item| JSON.string(JSON.get(item, "id").unwrap_or(JSON.from(""))).unwrap_or("") })
    _ -> ok([])
  end
end

# The parent filter pages over the children only: with a root and two children of it, `parentID` with `limit=1`
# gives one child, the cursor gives the second, and no page gives the root as an item.
def test_the_parent_filter_pages_over_the_children_only() -> Result[Void]
  replies = ["agent_subdir.sse", "text.sse", "text.sse", "agent_subdir.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, compat_password: "secret", approvals: false, max_rounds: some(1))
  H.using(setup) do |h|
    try Dir.mkdir("#{h.work}/sub")
    _ = try H.new_session_in(h, h.base)
    root = try H.new_session(h)
    sub = try H.subscribe(h, root)
    _ = try H.send(h, root, "One.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, root, "Two.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    parent = Translate.session_id(root)
    project = Translate.project_id(h.work)
    for query in ["directory=#{h.work}", "project=#{project}"]
      body = try body_of(try compat(h, "/api/session?#{query}"))
      try Test.eq((try session_ids_of(body)).size, 3)
      try Test.eq(body.split("\"projectID\":\"#{project}\"").size, 4)
      try Test.assert(body.include?("#{h.work}/sub"), body)
    end

    base = "/api/session?parentID=#{parent}&limit=1"
    first = try body_of(try compat(h, base))
    first_ids = try session_ids_of(first)
    try Test.eq(first_ids.size, 1)
    try Test.assert(not first_ids.include?(parent), "the root in the first page: #{first}")
    try Test.assert(first.include?("\"parentID\":\"#{parent}\""), "the first page: #{first}")
    path = "/api/session/#{first_ids[0]}?location%5Bdirectory%5D="
    response = try compat(h, "#{path}#{h.work}")
    try Test.eq(response.status, 200)
    try Test.eq((try compat(h, "#{path}#{h.work}/sub")).status, 200)
    try Test.eq((try compat(h, "#{path}#{h.base}")).status, 404)
    detail = try body_of(response)
    try Test.assert(detail.include?("\"projectID\":\"#{project}\""), detail)
    try Test.assert(detail.include?("#{h.work}/sub"), detail)
    next = cursor_next(first)
    try Test.assert(not next.empty?, "the first page: #{first}")
    second = try body_of(try compat(h, "#{base}&cursor=#{in_query(next)}"))
    second_ids = try session_ids_of(second)
    try Test.eq(second_ids.size, 1)
    try Test.assert(second_ids[0] != first_ids[0], "the second page: #{second}")
    try Test.assert(not second_ids.include?(parent), "the root in the second page: #{second}")
    try Test.assert(second.include?("\"parentID\":\"#{parent}\""), "the second page: #{second}")
    Test.eq(cursor_next(second), "")
  end
end

# A session whose folder is gone is not listed, nor counted in a page or its cursor; it is back with its folder.
def test_the_session_list_leaves_out_a_session_whose_folder_is_gone() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    gone = "#{h.work}/gone"
    try Dir.mkdir(gone)
    first_id = try H.new_session(h)
    lost_id = try H.new_session_in(h, gone)
    second_id = try H.new_session(h)
    try Path.remove(gone)

    # Sessions made in the same second have no fixed order: the pages hold the two living ones, in either order.
    page1 = try body_of(try compat(h, "/api/session?limit=1"))
    next = cursor_next(page1)
    try Test.assert(not next.empty?, "the first page: #{page1}")
    page2 = try body_of(try compat(h, "/api/session?limit=1&cursor=#{in_query(next)}"))
    try Test.assert(cursor_next(page2).empty?, "the second page: #{page2}")
    both = "#{page1}#{page2}"
    try Test.assert(both.include?(oc_session(first_id)) and both.include?(oc_session(second_id)), "pages: #{both}")
    try Test.assert(not both.include?(oc_session(lost_id)), "a lost session: #{both}")

    projects = try body_of(try compat(h, "/api/project"))
    try Test.assert(not projects.include?(Translate.project_id(gone)), "a lost project: #{projects}")

    try Dir.mkdir(gone)
    back = try body_of(try compat(h, "/api/session"))
    Test.assert(back.include?(oc_session(lost_id)), "the session is back: #{back}")
  end
end

def test_active_in_the_root_location_includes_a_running_child_in_another_folder() -> Result[Void]
  replies = ["agent_subdir.sse", "text.sse@hold", "text.sse@hold", "text.sse@hold", "text.sse"]
  H.using(H.Setup(replies: replies, approvals: false, compat_password: "secret")) do |h|
    try Dir.mkdir("#{h.work}/sub")
    root = try H.new_session(h)
    other = try H.new_session_in(h, h.base)
    a = try H.subscribe(h, root)
    b = try H.subscribe(h, other)
    _ = try H.send(h, root, "Go.")
    _ = try H.next_request(h)
    _ = try H.send(h, other, "Wait.")
    for _i in 1..3
      _ = try H.next_request(h)
    end

    children = try session_ids_of(try body_of(try compat(h, "/api/session?parentID=#{oc_session(root)}")))
    active = try body_of(try compat(h, "/api/session/active?location%5Bdirectory%5D=#{h.work}"))
    global = try body_of(try compat(h, "/api/session/active?directory=#{h.work}&project=other"))
    for _i in 1..3
      H.release(h)
    end

    H.close(a)
    H.close(b)
    try Test.eq(children.size, 1)
    try Test.assert(global.include?(oc_session(other)), global)
    try Test.assert(active.include?(children[0]), active)
    Test.assert(not active.include?(oc_session(other)), active)
  end
end

# While a turn waits for its approval the session is in the active map; when it ends the map is empty again.
def test_active_lists_the_running_session() -> Result[Void]
  H.using(H.Setup(replies: ["bash_echo.sse", "text.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Echo it.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    active = try body_of(try compat(h, "/api/session/active"))
    try Test.assert(active.include?("\"#{oc_session(id)}\":{\"type\":\"running\"}"), "the active sessions: #{active}")

    asked = try H.approval(sub)
    _ = try H.approve(h, id, asked.approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    done = try body_of(try compat(h, "/api/session/active"))
    Test.eq(done, "{\"data\":{}}")
  end
end

# A turn that does not end as asked carries its `finish`, not an empty text part for the stop item.
def test_a_non_end_turn_finish_is_the_finish_not_an_empty_part() -> Result[Void]
  H.using(H.Setup(replies: ["text_length.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write at length.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    body = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?order=asc"))
    try Test.assert(body.include?("\"finish\":\"length\""), "the messages: #{body}")
    Test.assert(not body.include?("\"text\":\"\""), "the messages: #{body}")
  end
end

# Finn's `default` sentinel for "no model chosen" is never offered as a model, nor chosen as the default;
# with no model offered at all, the default read answers the not-found shape, not a location without data.
def test_the_default_model_is_never_the_sentinel() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", model: "default")) do |h|
    models = try body_of(try compat(h, "/api/model"))
    try Test.assert(not models.include?("\"id\":\"default\""), "the models: #{models}")
    try Test.eq(array_items(field(try JSON.parse(models), "data")).size, 0)
    missing = try compat(h, "/api/model/default")
    try Test.eq(missing.status, 404)
    default = try body_of(missing)
    try Test.assert(default.include?("ModelNotFoundError"), "the default model: #{default}")
    try Test.assert(not default.include?("\"id\":\"default\""), "the default model: #{default}")
    id = try H.new_session(h)
    one = try body_of(try compat(h, "/api/session/#{oc_session(id)}"))
    Test.assert(not one.include?("\"model\":{"), "the session: #{one}")
  end
end

# The default model is the one last picked, stored with the login choice: after a login and picking the catalog's
# second model for its provider, the read names that model, not the server's first of the provider.
def test_the_default_model_is_the_model_last_picked() -> Result[Void]
  with_catalog do |catalog|
    try Test.assert(Catalog.wait(catalog, 10_000), "the catalog did not load")
    listed = Catalog.models(catalog, "openai")
    try Test.assert(listed.size >= 2, "the catalog models: #{listed}")
    picked = listed[1]
    setup = H.Setup(
      replies: ["models_small.json"],
      logins: ["openai"],
      catalog: some(catalog),
      compat_password: "secret",
    )

    H.using(setup) do |h|
      answer = try H.post(h, Protocol.auth_path("openai"), Protocol.encode_login(Protocol.Login(key: "sk-1")))
      try Test.eq(answer.status, 200)
      _id = try H.new_session_in(h, h.work, none, some("openai"), model: some(picked), remember: true)
      response = try compat(h, "/api/model/default")
      try Test.eq(response.status, 200)
      default = try body_of(response)
      data = field(try JSON.parse(default), "data")
      try Test.eq(JSON.string(field(data, "id")).unwrap_or(""), picked)
      Test.eq(JSON.string(field(data, "providerID")).unwrap_or(""), "openai")
    end
  end
end

# A session that names no model of its own names a model of its own provider in its messages, never the
# server provider's first model paired with its provider; a provider that offers no model names none at all.
def test_messages_name_a_model_of_the_sessions_own_provider() -> Result[Void]
  try H.using(H.Setup(replies: ["text.sse"], providers: ["other"], compat_password: "secret")) do |h|
    id = try H.new_session_in(h, h.work, none, some("other"), model: some("default"))
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hello.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    body = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?order=asc"))
    try Test.assert(body.include?("\"model\":{\"id\":\"m1\",\"providerID\":\"other\"}"), "the messages: #{body}")
    try Test.assert(not body.include?("qwen2.5-0.5b-instruct"), "the messages: #{body}")
    detail = try body_of(try compat(h, "/api/session/#{oc_session(id)}"))
    try Test.assert(detail.include?("\"model\":{\"id\":\"m1\",\"providerID\":\"other\"}"), "the detail: #{detail}")
    listed = try body_of(try compat(h, "/api/session"))
    try Test.assert(listed.include?("\"model\":{\"id\":\"m1\",\"providerID\":\"other\"}"), "the list: #{listed}")
    Test.assert(not listed.include?("qwen2.5-0.5b-instruct"), "the list: #{listed}")
  end

  H.using(H.Setup(replies: ["text.sse"], presets: ["fireworks"], compat_password: "secret")) do |h|
    id = try H.new_session_in(h, h.work, none, some("fireworks"), model: some("default"))
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hello.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    body = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?order=asc"))
    try Test.assert(body.include?("\"type\":\"assistant\""), "the messages: #{body}")
    try Test.assert(not body.include?("\"id\":\"default\""), "the messages: #{body}")
    try Test.assert(not body.include?("\"model\":{"), "the messages: #{body}")
    Test.assert(not body.include?("qwen2.5-0.5b-instruct"), "the messages: #{body}")
  end
end

# A session whose provider is not offered any more still answers its messages, naming no model, not an error.
def test_messages_answer_for_a_session_whose_provider_is_gone() -> Result[Void]
  setup = H.Setup(replies: ["text.sse"], providers: ["other"], compat_password: "secret")
  H.using(setup) do |h|
    id = try H.new_session_in(h, h.work, none, some("other"), model: some("default"))
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hello.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    gone = setup.with(providers: [])
    H.restarted(h, gone, "") do |r|
      response = try compat(r, "/api/session/#{oc_session(id)}/message?order=asc")
      try Test.eq(response.status, 200)
      body = try body_of(response)
      try Test.assert(not body.include?("\"id\":\"default\""), "the messages: #{body}")
      Test.assert(not body.include?("\"model\":{"), "the messages: #{body}")
    end
  end
end

# A read that names a location only sees the sessions of that folder: detail and messages answer 404 for a
# session of another folder, and active leaves it out; unscoped reads stay global.
def test_a_named_location_scopes_detail_messages_and_active() -> Result[Void]
  H.using(H.Setup(replies: ["bash_echo.sse", "text.sse"], compat_password: "secret")) do |h|
    try Dir.mkdir("#{h.work}/other")
    id = try H.new_session_in(h, "#{h.work}/other")
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Echo it.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)

    active_elsewhere = try body_of(try compat(h, "/api/session/active?location%5Bdirectory%5D=#{h.work}"))
    try Test.assert(not active_elsewhere.include?(oc_session(id)), "the active sessions: #{active_elsewhere}")
    active_here = try body_of(try compat(h, "/api/session/active?location%5Bdirectory%5D=#{h.work}/other"))
    try Test.assert(active_here.include?(oc_session(id)), "the active sessions: #{active_here}")
    active_unscoped = try body_of(try compat(h, "/api/session/active"))
    try Test.assert(active_unscoped.include?(oc_session(id)), "the active sessions: #{active_unscoped}")

    detail_elsewhere = try compat(h, "/api/session/#{oc_session(id)}?location%5Bdirectory%5D=#{h.work}")
    try Test.eq(detail_elsewhere.status, 404)
    try Test.assert((try body_of(detail_elsewhere)).include?("SessionNotFoundError"), "the detail elsewhere")
    try Test.eq((try compat(h, "/api/session/#{oc_session(id)}")).status, 200)
    try Test.eq((try compat(h, "/api/session/#{oc_session(id)}?location%5Bdirectory%5D=#{h.work}/other")).status, 200)
    try Test.eq((try compat(h, "/api/session/#{oc_session(id)}?location%5Bdirectory%5D=#{h.work}/other/")).status, 200)
    try Test.eq(
      (try compat(h, "/api/session/#{oc_session(id)}/message?location%5Bdirectory%5D=#{h.work}/other/")).status,
      200,
    )

    bare_here = try body_of(try compat(h, "/api/session?directory=#{h.work}/other/"))
    try Test.assert(bare_here.include?(oc_session(id)), "the bare directory: #{bare_here}")
    bare_elsewhere = try body_of(try compat(h, "/api/session?directory=#{h.work}/"))
    try Test.assert(not bare_elsewhere.include?(oc_session(id)), "the bare directory: #{bare_elsewhere}")

    try Test.eq(
      (try compat(h, "/api/session/#{oc_session(id)}/message?location%5Bdirectory%5D=#{h.work}")).status,
      404,
    )

    try Test.eq((try compat(h, "/api/session/#{oc_session(id)}/message")).status, 200)

    asked = try H.approval(sub)
    _ = try H.approve(h, id, asked.approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    try Test.eq(
      (try compat(h, "/api/session/#{oc_session(id)}/message?location%5Bdirectory%5D=#{h.work}/other")).status,
      200,
    )

    Test.eq((try compat(h, "/api/session/#{oc_session(id)}/message?location%5Bdirectory%5D=#{h.work}")).status, 404)
  end
end

# A tmp path with a quote, a backslash and a tab is escaped in the info body, not copied raw.
def test_info_escapes_the_tmp_path() -> Result[Void]
  app = OpencodeApp.app("secret", [], "/tmp/a\"b\\c\td")
  response = Testing.request(app, "GET", "/api/info", good())
  try Test.eq(response.status, 200)
  body = try body_of(response)
  Test.assert(body.include?("\"tmp\":\"/tmp/a\\\"b\\\\c\\td\""), "the info body: #{body}")
end

# A tool part keeps the finished call's diff in its content, not just the output's first lines.
def test_a_tool_part_keeps_the_diff() -> Result[Void]
  tool = Protocol.ToolStarted(call_id: "call_1", name: "apply_patch", summary: "edit a file")
  done = Protocol.ToolFinished(
    call_id: "call_1",
    ok: true,
    summary: "edited",
    duration_ms: 3,
    output: some("edited"),
    diff: some("+ added line"),
  )

  history = [
    Protocol.Message(role: Protocol.Role.User, text: "Edit it."),
    Protocol.Message(role: Protocol.Role.Assistant, text: "", tool: some(tool), done: some(done)),
  ]

  encoded = Translate.groups_of(history, 0).map do |group|
    Translate.encode_group(group, "s1", "build", some("model"), "local", 0).text
  end

  joined = encoded.join("\n")
  try Test.assert(joined.include?("\"summary\":\"edit a file\""), "the messages: #{joined}")
  Test.assert(joined.include?("+ added line"), "the messages: #{joined}")
end

# A thinking item encodes as a reasoning part, as the recorded ones, which carry no id.
def test_a_thinking_item_is_a_reasoning_part() -> Result[Void]
  history = [
    Protocol.Message(role: Protocol.Role.User, text: "Think it over."),
    Protocol.Message(role: Protocol.Role.Assistant, text: "something to consider", thinking: true),
    Protocol.Message(role: Protocol.Role.Assistant, text: "Done thinking."),
  ]

  encoded = Translate.groups_of(history, 0).map do |group|
    Translate.encode_group(group, "s1", "build", some("model"), "local", 7).text
  end

  joined = encoded.join("\n")
  try Test.assert(
    joined.include?("\"content\":[{\"type\":\"reasoning\",\"text\":\"something to consider\"}"),
    "the messages: #{joined}",
  )

  Test.assert(joined.include?("{\"type\":\"text\",\"text\":\"Done thinking.\"}]"), "the messages: #{joined}")
end

# A forged cursor past the end of the list answers InvalidCursorError, and a huge limit on a later page
# does not overflow the next-cursor math.
def test_forged_cursors_answer_invalid_cursor_not_a_crash() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    _ = try H.new_session_in(h, h.work)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hello.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)

    forged = try compat(h, "/api/session?cursor=#{in_query("desc|9223372036854775807|||||")}")
    try Test.eq(forged.status, 400)
    try Test.assert((try body_of(forged)).include?("InvalidCursorError"), "the forged session cursor")

    forged_messages = try compat(
      h,
      "/api/session/#{oc_session(id)}/message?cursor=#{in_query("asc|9223372036854775807|")}",
    )

    try Test.eq(forged_messages.status, 400)
    try Test.assert((try body_of(forged_messages)).include?("InvalidCursorError"), "the forged message cursor")

    # A forged cursor at exactly the end of a non-empty list is invalid too: the server never issues one
    # (`next_start` is none there), but `start == size` must not answer an empty 200 page.
    sessions_all = try body_of(try compat(h, "/api/session?limit=100"))
    sessions_size = array_items(field(try JSON.parse(sessions_all), "data")).size
    try Test.assert(sessions_size > 0, "the sessions: #{sessions_all}")
    at_end = try compat(h, "/api/session?cursor=#{in_query("desc|#{sessions_size}|||||")}")
    try Test.eq(at_end.status, 400)
    try Test.assert((try body_of(at_end)).include?("InvalidCursorError"), "the at-end session cursor")

    messages_all = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?order=asc"))
    messages_size = array_items(field(try JSON.parse(messages_all), "data")).size
    try Test.assert(messages_size > 0, "the messages: #{messages_all}")
    at_end_messages = try compat(
      h,
      "/api/session/#{oc_session(id)}/message?cursor=#{in_query("asc|#{messages_size}|")}",
    )

    try Test.eq(at_end_messages.status, 400)
    try Test.assert((try body_of(at_end_messages)).include?("InvalidCursorError"), "the at-end message cursor")

    # The legitimate last page (its start is inside the list) still answers.
    first_messages = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?order=asc&limit=1"))
    messages_next = cursor_next(first_messages)
    try Test.assert(not messages_next.empty?, "the first messages page: #{first_messages}")
    last_page = try compat(h, "/api/session/#{oc_session(id)}/message?limit=1&cursor=#{in_query(messages_next)}")
    try Test.eq(last_page.status, 200)
    try Test.assert((try body_of(last_page)).include?("\"type\":\"assistant\""), "the last messages page")

    page1 = try body_of(try compat(h, "/api/session?order=asc&limit=1"))
    next = cursor_next(page1)
    try Test.assert(not next.empty?, "the first page: #{page1}")
    huge = try compat(h, "/api/session?limit=9223372036854775807&cursor=#{in_query(next)}")
    try Test.eq(huge.status, 200)
    Test.assert((try body_of(huge)).include?(oc_session(id)), "the huge-limit page")
  end
end

# A repeated `x-opencode-directory` header takes its first non-empty value, never silently unscoped.
def test_a_repeated_directory_header_takes_its_first_value() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    try Dir.mkdir("#{h.work}/other")
    id = try H.new_session_in(h, "#{h.work}/other")

    elsewhere_first = try Exchange.whole(
      "GET",
      "#{h.compat_url}/api/session/#{oc_session(id)}",
      "".bytes,
      good()
        .push(HTTP.Header(name: "x-opencode-directory", value: h.work))
        .push(HTTP.Header(name: "x-opencode-directory", value: "#{h.work}/other")),
      HTTP.ClientOptions(timeout_ms: 10000),
    )

    try Test.eq(elsewhere_first.status, 404)

    here_first = try Exchange.whole(
      "GET",
      "#{h.compat_url}/api/session/#{oc_session(id)}",
      "".bytes,
      good()
        .push(HTTP.Header(name: "x-opencode-directory", value: "#{h.work}/other"))
        .push(HTTP.Header(name: "x-opencode-directory", value: h.work)),
      HTTP.ClientOptions(timeout_ms: 10000),
    )

    try Test.eq(here_first.status, 200)

    # An empty first value is skipped, as an empty query value is: the folder that follows scopes the read.
    empty_first = try Exchange.whole(
      "GET",
      "#{h.compat_url}/api/session/#{oc_session(id)}",
      "".bytes,
      good()
        .push(HTTP.Header(name: "x-opencode-directory", value: ""))
        .push(HTTP.Header(name: "x-opencode-directory", value: h.work)),
      HTTP.ClientOptions(timeout_ms: 10000),
    )

    try Test.eq(empty_first.status, 404)

    empty_then_here = try Exchange.whole(
      "GET",
      "#{h.compat_url}/api/session/#{oc_session(id)}",
      "".bytes,
      good()
        .push(HTTP.Header(name: "x-opencode-directory", value: ""))
        .push(HTTP.Header(name: "x-opencode-directory", value: "#{h.work}/other")),
      HTTP.ClientOptions(timeout_ms: 10000),
    )

    Test.eq(empty_then_here.status, 200)
  end
end

# With the server's model given as the `default` sentinel, a new session takes the first model its
# provider lists instead of storing the sentinel.
def test_a_default_model_takes_the_first_model_the_provider_lists() -> Result[Void]
  H.using(
    H.Setup(replies: [], providers: ["other"], provider: "other", model: "default", compat_password: "secret"),
  ) do |h|
    id = try H.new_session(h)
    shown = try H.session(h, id)
    Test.eq(shown.model, "m1")
  end
end
