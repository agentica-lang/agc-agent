## One request with the whole answer, up to `max_body_bytes` of its options: `std/http` has no call for a method with
## headers that returns it whole since the pool of connections went away in Agentica 0.40.

import HTTP from "std/http"

def whole(
  method: String,
  url: String,
  body: Bytes,
  headers: List[HTTP.Header],
  options: HTTP.ClientOptions,
) -> Result[HTTP.Response]
  stream = try HTTP.open(method, url, body, headers, options)
  pieces: List[Bytes] = []
  total = 0
  wait = options.read_timeout_ms
  if wait == 0
    wait = 3_600_000
  end

  while total <= options.max_body_bytes
    case stream.body.recv(wait)
      ok(piece) ->
        pieces = pieces.push(piece)
        total = total + piece.size
      error(e) ->
        if e.message == "channel: timed out"
          Task.cancel(stream.done)
          _ = Task.await(stream.done)
          return error("http: the body stalled", kind: "http.timeout")
        end

        break
    end
  end

  if total > options.max_body_bytes
    Task.cancel(stream.done)
    _ = Task.await(stream.done)
    return error("http: the body is over #{options.max_body_bytes} bytes", kind: "http.too_large")
  end

  try Task.await(stream.done)
  ok(HTTP.Response(status: stream.status, headers: stream.headers, body: Bytes.concat(pieces)))
end
