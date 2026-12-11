import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import H from "support/harness"

def good() -> List[HTTP.Header] = [HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")]

def compat(h: H.Harness, path: String) -> Result[HTTP.Response]
  Exchange.whole("GET", "#{h.compat_url}#{path}", "".bytes, good(), HTTP.ClientOptions(timeout_ms: 10000))
end

def body_of(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

def oc_session(id: String) -> String = "ses_#{id}"

# The session list, one session and the active map answer the OpenCode shapes, translated from Finn ids.
def test_the_session_reads_answer_the_open_code_shapes() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    empty = try body_of(try compat(h, "/api/session"))
    try Test.eq(empty, "{\"data\":[],\"cursor\":{\"previous\":null,\"next\":null}}")
    active = try body_of(try compat(h, "/api/session/active"))
    try Test.eq(active, "{\"data\":{}}")

    id = try H.new_session(h)
    listed = try body_of(try compat(h, "/api/session?location%5Bdirectory%5D=#{h.work}"))
    try Test.assert(listed.include?("\"id\":\"#{oc_session(id)}\""), "the list: #{listed}")
    try Test.assert(listed.include?("\"projectID\":\"prj_"), "the list: #{listed}")

    one = try body_of(try compat(h, "/api/session/#{oc_session(id)}"))
    try Test.assert(one.include?("\"location\":{\"directory\":\"#{h.work}\"}"), "the session: #{one}")

    missing = try compat(h, "/api/session/ses_nope")
    try Test.eq(missing.status, 404)
    missing_body = try body_of(missing)
    try Test.assert(missing_body.include?("SessionNotFoundError"), "the 404: #{missing_body}")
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

    again = try body_of(try compat(h, path))
    try Test.eq(again, all)

    first = try body_of(try compat(h, "#{path}&limit=1"))
    try Test.assert(first.include?("\"type\":\"user\""), "the first page: #{first}")
    try Test.assert(not first.include?("\"type\":\"assistant\""), "the first page: #{first}")
    try Test.assert(first.include?("\"next\":\"1\""), "the first page: #{first}")
    second = try body_of(try compat(h, "#{path}&limit=1&cursor=1"))
    try Test.assert(second.include?("\"type\":\"assistant\""), "the second page: #{second}")

    only_user = try body_of(try compat(h, "#{path}&type=user"))
    try Test.assert(not only_user.include?("\"type\":\"assistant\""), "the user page: #{only_user}")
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
    try Test.eq((try compat(h, "/api/provider/nope")).status, 404)

    agents = try body_of(try compat(h, "/api/agent"))
    try Test.assert(agents.include?("\"id\":\"build\""), "the agents: #{agents}")
    try Test.eq((try compat(h, "/api/agent/nope")).status, 404)

    location = try body_of(try compat(h, "/api/location?location%5Bdirectory%5D=#{h.work}"))
    try Test.assert(location.include?("\"directory\":\"#{h.work}\""), "the location: #{location}")
    try Test.assert(location.include?("\"project\":{\"id\":\"prj_"), "the location: #{location}")

    projects = try body_of(try compat(h, "/api/project"))
    try Test.assert(projects.include?("\"canonical\":\"#{h.work}\""), "the projects: #{projects}")

    config = try body_of(try compat(h, "/api/config"))
    Test.eq(config, "[]")
  end
end
