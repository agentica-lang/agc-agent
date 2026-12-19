import HTTP from "std/http"
import Exchange from "../src/providers/exchange"
import Images from "../src/providers/images"
import H from "support/harness"

MODEL = "qwen2.5-0.5b-instruct"
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
GIF = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
AUTH = HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")
JSON_TYPE = HTTP.Header(name: "Content-Type", value: "application/json")

struct Reply
  status: Int
  text: String
end

def call(h: H.Harness, method: String, path: String, body: String) -> Result[Reply]
  options = HTTP.ClientOptions(timeout_ms: 10000)
  got = try Exchange.whole(method, "#{h.compat_url}#{path}", body.bytes, [AUTH, JSON_TYPE], options)
  ok(Reply(status: got.status, text: try String.from_bytes(got.body)))
end

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def array_items(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

def prompt(h: H.Harness, text: String, files: String, id: String = "msg_img00001") -> Result[Reply]
  body = "{\"id\":\"#{id}\",\"text\":\"#{text}\",\"files\":[#{files}]}"
  call(h, "POST", "/api/session/ses_img1/prompt", body)
end

def image(kind: String, data: String, name: String = "") -> String
  named = ""
  if not name.empty?
    named = ",\"name\":\"#{name}\""
  end

  "{\"uri\":\"data:#{kind};base64,#{data}\"#{named}}"
end

def models(h: H.Harness) -> Result[List[JSON.Value]]
  answer = try call(h, "GET", "/api/model", "")
  ok(array_items(field(try JSON.parse(answer.text), "data")))
end

def inputs(model: JSON.Value) -> List[String]
  array_items(field(field(model, "capabilities"), "input")).map { |kind| JSON.string(kind).unwrap_or("") }
end

# A prompt of text and two images, with a file that the text names between them, reaches the model as the text and the
# two images in order (the file is dropped: the model reads it with its tools). The message reads back with a line for
# each image and none of its bytes, and the model that takes images says so.
def test_a_prompt_with_images_reaches_the_model_and_reads_back() -> Result[Void]
  setup = H.Setup(replies: ["text.sse", "text.sse"], compat_password: "secret", image_models: [MODEL])
  H.using(setup) do |h|
    _ = try call(h, "POST", "/api/session", "{\"id\":\"ses_img1\",\"location\":{\"directory\":\"#{h.work}\"}}")
    files = [
      image("image/png", PNG, "shot.png"),
      "{\"uri\":\"file://#{h.work}/a.txt\",\"name\":\"a.txt\",\"mention\":{\"start\":0,\"end\":6,\"text\":\"@a\"}}",
      image("image/gif", GIF),
    ]

    sent = try prompt(h, "Compare these.", files.join(","))
    try Test.eq(sent.status, 200)
    _ = try H.idle(h, "ses_img1")
    request = array_items(field(try JSON.parse((try H.next_request(h)).body), "messages"))
    content = array_items(field(request.select { |m| text_of(m, "role") == "user" }[0], "content"))
    try Test.eq(content.map { |part| text_of(part, "type") }, ["text", "image_url", "image_url"])
    urls = content.drop(1).map { |part| text_of(field(part, "image_url"), "url") }
    try Test.eq(urls, ["data:image/png;base64,#{PNG}", "data:image/gif;base64,#{GIF}"])

    read = try call(h, "GET", "/api/session/ses_img1/message?order=asc", "")
    user = array_items(field(try JSON.parse(read.text), "data"))[0]
    try Test.eq(text_of(user, "text"), "Compare these.\n[Image: shot.png]\n[Image: image/gif]")
    try Test.assert(not read.text.include?(PNG), "the bytes of an image are in a read")
    hash = OpenSSL.Digest.sha256_hexdigest(try Base64.strict_decode64(PNG))
    attachment = array_items(field(user, "files"))[0]
    try Test.eq(text_of(attachment, "uri"), "media:#{hash}")
    route = "#{h.compat_url}/api/experimental/media/#{hash}"
    got = try Exchange.whole("GET", route, "".bytes, [AUTH], HTTP.ClientOptions(timeout_ms: 5000))
    try Test.eq(got.status, 200)
    try Test.eq(HTTP.header_values(got.headers, "content-type"), ["image/png"])
    try Test.eq(Base64.strict_encode64(got.body), PNG)
    missing = try call(h, "GET", "/api/experimental/media/unknown", "")
    try Test.eq(missing.status, 404)
    try Test.eq(text_of(try JSON.parse(missing.text), "_tag"), "FileNotFoundError")
    path = "C:\\\\Users\\\\ana\\\\" + "deep/" * 60 + "shot.png"
    alone = try prompt(h, "", image("image/png", PNG, path), "msg_img00002")
    try Test.eq(alone.status, 200)
    _ = try H.idle(h, "ses_img1")
    again = try call(h, "GET", "/api/session/ses_img1/message?order=asc", "")
    users = array_items(field(try JSON.parse(again.text), "data")).select { |m| text_of(m, "type") == "user" }
    try Test.eq(users.map { |m| text_of(m, "text") }, [text_of(user, "text"), "[Image: shot.png]"])
    offered = (try models(h)).select { |model| text_of(model, "id") == MODEL }
    Test.eq(inputs(offered[0]), ["text", "image"])
  end
end

# After a restart the media index is empty until the messages are read again: reading them rebuilds it from the
# digests of their images, and the bytes are then served by hash as before.
def test_media_serves_after_a_restart_once_the_messages_are_read() -> Result[Void]
  setup = H.Setup(replies: ["text.sse"], compat_password: "secret", image_models: [MODEL])
  H.using(setup) do |h|
    _ = try call(h, "POST", "/api/session", "{\"id\":\"ses_img1\",\"location\":{\"directory\":\"#{h.work}\"}}")
    sent = try prompt(h, "Compare these.", image("image/png", PNG, "shot.png"))
    try Test.eq(sent.status, 200)
    _ = try H.idle(h, "ses_img1")
    hash = OpenSSL.Digest.sha256_hexdigest(try Base64.strict_decode64(PNG))
    H.restarted(h, setup, "") do |r|
      read = try call(r, "GET", "/api/session/ses_img1/message?order=asc", "")
      try Test.eq(read.status, 200)
      try Test.assert(read.text.include?("media:#{hash}"), "the read after the restart: #{read.text}")
      got = try Exchange.whole(
        "GET",
        "#{r.compat_url}/api/experimental/media/#{hash}",
        "".bytes,
        [AUTH],
        HTTP.ClientOptions(timeout_ms: 5000),
      )

      try Test.eq(got.status, 200)
      try Test.eq(HTTP.header_values(got.headers, "content-type"), ["image/png"])
      Test.eq(Base64.strict_encode64(got.body), PNG)
    end
  end
end

# What Finn cannot give the model is a `400` that says why, and nothing of it is stored: a model that takes no images,
# an image over a limit, a data URL that is no base64, a PDF and a `media:` reference.
def test_attachments_that_cannot_reach_the_model_are_refused_with_their_reason() -> Result[Void]
  limits = Images.Limits(image_bytes: 50)
  setup = H.Setup(replies: ["text.sse"], compat_password: "secret", image_limits: some(limits))
  H.using(setup) do |h|
    _ = try call(h, "POST", "/api/session", "{\"id\":\"ses_img1\",\"location\":{\"directory\":\"#{h.work}\"}}")
    try Test.eq((try models(h)).map { |model| inputs(model) }, [["text"]])
    refused = [
      [image("image/gif", GIF, "tiny.gif"), "takes none"],
      [image("image/png", PNG, "shot.png"), "FINN_MAX_IMAGE_BYTES"],
      [image("image/png", "not base64!"), "is not base64"],
      ["{\"uri\":\"data:image/png,abc\"}", "not base64"],
      [image("application/pdf", "JVBERi0="), "application/pdf is not supported"],
      ["{\"uri\":\"data:text/plain;base64,aGk=\"}", "text/plain is not supported"],
      ["{\"uri\":\"media:#{"a" * 64}\"}", "is not supported"],
      ["{\"name\":\"no uri\"}", "Missing key"],
    ]

    for each in refused
      got = try prompt(h, "Look.", each[0])
      parsed = try JSON.parse(got.text)
      try Test.eq([each[0], "#{got.status}", text_of(parsed, "_tag")], [each[0], "400", "InvalidRequestError"])
      try Test.assert(text_of(parsed, "message").include?(each[1]), "#{each[0]}: #{got.text}")
    end

    Test.eq((try H.session(h, "ses_img1")).history.size, 0)
  end
end
