## The OpenCode v2 wire shapes the compat listener answers: `GET /api/info` and the `{_tag, message}` errors.
## Pure strings, no I/O. The keys are OpenCode's verbatim (camelCase `persistentPty` included), so this is
## encoded by hand instead of with a record codec, whose keys would be Finn's snake_case field names.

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

def quoted(text: String) -> String
  escaped = text.replace("\\", "\\\\")
  escaped = escaped.replace("\"", "\\\"")
  escaped = escaped.replace("\n", "\\n")
  escaped = escaped.replace("\r", "\\r")
  escaped = escaped.replace("\t", "\\t")

  "\"#{escaped}\""
end
