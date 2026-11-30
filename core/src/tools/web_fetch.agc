## `web_fetch`: an HTTP or HTTPS request for the model, as minibot's `http_request` makes it, for public addresses only.
##
## The request is the `web-fetch` package's `fetch` (its docs say what it refuses and how a page is cut and compacted);
## this module is the tool around it: the schema, the target that the approval rules see, and what a call shows.
## There is no setting that allows private addresses: a local target goes through `bash` (`curl`), which has its own
## approval.

import Spec from "spec"
import WebFetch from "pkg/web-fetch/web_fetch"

export WebFetch.Settings

NAME = "web_fetch"
MAX_HEADERS = WebFetch.MAX_HEADERS

def tool() -> Spec.Tool = tool_with(WebFetch.Settings())

def tool_with(settings: WebFetch.Settings) -> Spec.Tool
  Spec.Tool(
    name: NAME,
    description: (
      "Fetch an HTTP or HTTPS URL on the public internet. Returns status, headers (the first #{MAX_HEADERS}), body, " +
      "content_type, truncated, truncated_chars and processor_used. A body over #{settings.max_bytes} bytes is cut. " +
      "Redirects are not followed. Local and private addresses are refused: use bash (curl) for those."
    ),
    input_schema: JSON.schema(WebFetch.FetchArgs),
    asks: true,
    run: ->(ctx: Spec.Context, input: JSON.Value) { run(settings, ctx, input) },
    target: &target,
  )
end

## What a rule sees of the target of a call of `tool`: for `web_fetch` the URL, up to the tab that starts what tells two
## calls to one URL apart; the target of another tool as it is.
def rule_view(tool: String, target: String) -> String
  return target if tool != NAME

  target.split("\t").take(1).join("")
end

## What a call would send, for the approval: the method and the URL, the headers, and the body or the JSON.
def detail(input: JSON.Value) -> String
  case Spec.args(input, WebFetch.FetchArgs.codec)
    ok(args) ->
      given = args.headers.unwrap_or({})
      lines = ["#{method_of(args)} #{args.url.strip}"] + given.keys.map { |name| "#{name}: #{given[name]}" }
      body = args.body.unwrap_or(args.json.unwrap_or(""))
      if body != ""
        lines = lines + ["", body]
      end

      lines.join("\n")
    error(_) -> ""
  end
end

private

## The target of a call, which the rules and the answers of approval see. It is the URL as a rule matches it (see
## `WebFetch.canonical_url`); a call that does more than read (a method other than GET or HEAD, headers or a body) adds,
## after a tab, its method and a hash of what it sends, so that allowing one call never allows another.
def target(_ctx: Spec.Context, input: JSON.Value) -> Result[String]
  args = try Spec.args(input, WebFetch.FetchArgs.codec)
  url = WebFetch.canonical_url(args.url).unwrap_or(args.url.strip)
  method = method_of(args)
  given = args.headers.unwrap_or({})
  reads = (method == "GET" or method == "HEAD") and given.empty? and not args.body.some? and not args.json.some?
  return ok(url) if reads

  sent = given.keys.sort.map { |name| "#{name.downcase}:#{given[name]}" }.join("\n")
  digest = "#{method}\n#{sent}\n#{args.body.unwrap_or("")}\n#{args.json.unwrap_or("")}"
  ok("#{url}\t#{method} #{OpenSSL.Digest.sha256_hexdigest(digest.bytes)}")
end

def method_of(args: WebFetch.FetchArgs) -> String = WebFetch.method_of(args)

def run(settings: WebFetch.Settings, _ctx: Spec.Context, input: JSON.Value) -> Result[String]
  args = try Spec.args(input, WebFetch.FetchArgs.codec)
  case WebFetch.fetch(settings, args)
    ok(page) -> ok(JSON.encode(JSON.from(page)))
    error(e) -> error(JSON.encode(JSON.from(WebFetch.failure(args, e))))
  end
end
