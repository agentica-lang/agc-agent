import HTTP from "std/http"
import Testing from "pkg/bond/testing"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import OpencodeApp from "../src/http/opencode_app"
import Translate from "../src/http/opencode_sessions"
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

# The session list, one session and the active map answer the OpenCode shapes, translated from Finn ids.
def test_the_session_reads_answer_the_open_code_shapes() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], compat_password: "secret")) do |h|
    empty = try body_of(try compat(h, "/api/session"))
    try Test.eq(empty, "{\"data\":[],\"cursor\":{}}")
    fixture = try File.read_text("tests/fixtures/opencode/session.list.json")
    try Test.assert(fixture.include?("\"cursor\""), "the recorded phase 0 fixture")
    active = try body_of(try compat(h, "/api/session/active"))
    try Test.eq(active, "{\"data\":{}}")

    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Alpha title.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    listed = try body_of(try compat(h, "/api/session?location%5Bdirectory%5D=#{h.work}"))
    try Test.assert(listed.include?("\"id\":\"#{oc_session(id)}\""), "the list: #{listed}")
    try Test.assert(listed.include?("\"projectID\":\"prj_"), "the list: #{listed}")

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
    try Test.eq(archived, "{\"data\":[],\"cursor\":{}}")
    try Test.eq(try body_of(try compat(h, "/api/session?parentID=#{oc_session(id)}")), "{\"data\":[],\"cursor\":{}}")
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
    try Test.assert(all.include?("\"name\":\"bash\""), "the messages: #{all}")
    try Test.assert(all.include?("Hello"), "the messages: #{all}")
    try Test.assert(all.include?("\"id\":\"qwen2.5-0.5b-instruct\""), "the messages: #{all}")
    try Test.assert(not all.include?("\"type\":\"text\",\"id\""), "the messages: #{all}")

    again = try body_of(try compat(h, path))
    try Test.eq(again, all)

    first = try body_of(try compat(h, "#{path}&limit=1"))
    try Test.assert(first.include?("\"type\":\"user\""), "the first page: #{first}")
    try Test.assert(not first.include?("\"type\":\"assistant\""), "the first page: #{first}")
    next = cursor_next(first)
    try Test.assert(not next.empty?, "the first page: #{first}")
    base = "/api/session/#{oc_session(id)}/message"
    second = try body_of(try compat(h, "#{base}?limit=1&cursor=#{in_query(next)}"))
    try Test.assert(second.include?("\"type\":\"assistant\""), "the second page: #{second}")
    try Test.assert(not second.include?("\"type\":\"user\""), "the second page: #{second}")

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
    try Test.eq(try body_of(try compat(h, "#{base}?type=system")), "{\"data\":[],\"cursor\":{}}")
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

    default = try body_of(try compat(h, "/api/model/default"))
    try Test.assert(default.include?("qwen2.5-0.5b-instruct"), "the default model: #{default}")

    providers = try body_of(try compat(h, "/api/provider"))
    try Test.assert(providers.include?("\"id\":\"local\""), "the providers: #{providers}")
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
    Test.eq((try compat(h, "/api/session?cursor=bogus")).status, 400)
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

# Finn's `default` sentinel for "no model chosen" is never offered as a model, nor chosen as the default.
def test_the_default_model_is_never_the_sentinel() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", model: "default")) do |h|
    models = try body_of(try compat(h, "/api/model"))
    try Test.assert(not models.include?("\"id\":\"default\""), "the models: #{models}")
    default = try body_of(try compat(h, "/api/model/default"))
    try Test.assert(not default.include?("\"id\":\"default\""), "the default model: #{default}")
    id = try H.new_session(h)
    one = try body_of(try compat(h, "/api/session/#{oc_session(id)}"))
    Test.assert(not one.include?("\"model\":{"), "the session: #{one}")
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
    Translate.encode_group(group, "s1", "build", "model", "local", 0).text
  end

  joined = encoded.join("\n")
  try Test.assert(joined.include?("\"summary\":\"edit a file\""), "the messages: #{joined}")
  Test.assert(joined.include?("+ added line"), "the messages: #{joined}")
end
