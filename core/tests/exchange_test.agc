import HTTP from "std/http"
import Exchange from "../src/providers/exchange"

# A request with a method and headers comes back whole; a body over `max_body_bytes` is `http.too_large`, and a
# body that
# stalls halfway is an error, not a short answer.
def test_whole_reads_the_answer_and_refuses_a_body_over_the_limit_or_a_stalled_one() -> Result[Void]
  pieces: Channel[Bytes] = Channel.new(4)
  handler = ->(request: HTTP.Request, _body: HTTP.RequestBody) {
    case request.path
      "/stall" ->
        _ = pieces.send("half".bytes, 0)
        ok(HTTP.Answer.Stream(HTTP.StreamResponse(status: 200, headers: [], body: pieces)))
      _ -> ok(HTTP.Answer.Whole(HTTP.Response(status: 201, headers: [], body: ("x" * 300).bytes)))
    end
  }

  listening = try HTTP.serve("127.0.0.1", 0, handler)
  url = "http://127.0.0.1:#{HTTP.local_port(listening)}"
  headers = [HTTP.Header(name: "Authorization", value: "Bearer t")]
  options = HTTP.ClientOptions(timeout_ms: 5000, max_body_bytes: 300, read_timeout_ms: 300)
  whole = Exchange.whole("POST", "#{url}/whole", "a".bytes, headers, options)
  over = Exchange.whole("GET", "#{url}/whole", "".bytes, headers, options.with(max_body_bytes: 299))
  stalled = Exchange.whole("GET", "#{url}/stall", "".bytes, headers, options)
  pieces.close
  HTTP.close_server(listening)
  _ = HTTP.wait(listening)
  try Test.eq([(try whole).status, (try whole).body.size], [201, 300])
  try Test.eq(kind_of(over), "http.too_large")
  Test.eq(["http.timeout", "net.timeout"].include?(kind_of(stalled)), true)
end

def kind_of(result: Result[HTTP.Response]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.kind
  end
end
