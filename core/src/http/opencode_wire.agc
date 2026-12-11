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

private

def quoted(text: String) -> String
  escaped = ""
  for index in (0...text.length).to_a
    escaped = "#{escaped}#{escaped_char(text.slice(index, 1))}"
  end

  "\"#{escaped}\""
end

def escaped_char(ch: String) -> String
  return "\\\"" if ch == "\""

  return "\\\\" if ch == "\\"

  return "\\n" if ch == "\n"

  return "\\r" if ch == "\r"

  return "\\t" if ch == "\t"

  bytes = ch.bytes.to_a
  if bytes.size == 1 and bytes[0] < 32
    hex = "0123456789abcdef"
    return "\\u00#{hex.slice(bytes[0] / 16, 1)}#{hex.slice(bytes[0] % 16, 1)}"
  end

  ch
end
