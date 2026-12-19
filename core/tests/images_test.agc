import HTTP from "std/http"
import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Extensions from "../src/config/registry"
import Catalog from "../src/providers/catalog"
import Images from "../src/providers/images"
import Store from "../src/session/store"
import H from "support/harness"

MODEL = "qwen2.5-0.5b-instruct"
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
GIF = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
JPEG = (
  "/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP////////////////////////////////////////////////////////////////////////" +
  "//////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA="
)
WEBP = "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA=="
WAV = "UklGRiQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQAAAAA="
SIGNATURE = "iVBORw0KGgo="

def png() -> Protocol.ImageInput = Protocol.ImageInput(data: PNG, name: some("shot.png"))

def gif() -> Protocol.ImageInput = Protocol.ImageInput(data: GIF)

def large(size: Int) -> Protocol.ImageInput
  head = Base64.strict_decode64(PNG).unwrap!.take(33)
  Protocol.ImageInput(data: Base64.strict_encode64(head + ("x" * (size - 33)).bytes))
end

def attached(data: String) -> Images.Attached
  Images.Attached(part: LLM.ImagePart(media_type: "image/png", data: data))
end

def vision() -> H.Setup = H.Setup(replies: ["text.sse", "text.sse"], image_models: [MODEL])

def string(json: JSON.Value, key: String) -> String
  JSON.string(JSON.get(json, key).unwrap_or(JSON.null())).unwrap_or("")
end

def first_user(h: H.Harness) -> Result[JSON.Value]
  messages = try JSON.list(try JSON.get(try JSON.parse((try H.next_request(h)).body), "messages"))
  JSON.get(messages.select { |m| string(m, "role") == "user" }.first, "content")
end

def user_content(h: H.Harness) -> Result[List[JSON.Value]] = JSON.list(try first_user(h))

def failure_of(answer: H.Answer) -> Result[Protocol.Failure] = Protocol.decode_failure(answer.text)

def image_part(kind: String, data: String) -> JSON.Value
  JSON.object({
    "type": JSON.from("image_url"),
    "image_url": JSON.object({"url": JSON.from("data:#{kind};base64,#{data}")}),
  })
end

# A message of text and two images reaches the model in that order, with the type each has by its first bytes; the
# session's history and the events tell the type, the size and the name of an image, never its bytes. After a restart
# the history still has the images: the next call sends them again, though no file of theirs is left.
def test_text_and_two_images_reach_the_model_in_order_and_survive_a_restart() -> Result[Void]
  setup = vision()
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    sent = try H.send_images(h, id, "Compare these.", [png(), gif()])
    try Test.eq(sent.status, 202)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    expected = [
      JSON.object({"type": JSON.from("text"), "text": JSON.from("Compare these.")}),
      image_part("image/png", PNG),
      image_part("image/gif", GIF),
    ]

    try Test.eq(try user_content(h), expected)
    shown = (try H.session(h, id)).history
    infos = [
      Protocol.ImageInfo(
        digest: some("b1ff9c8ea3a780bad09b346c423d2d0e46815926879b18e841d928376a946640"),
        media_type: "image/png",
        size: 69,
        name: some("shot.png"),
      ),
      Protocol.ImageInfo(
        digest: some("ef1955ae757c8b966c83248350331bd3a30f658ced11f387f8ebf05ab3368629"),
        media_type: "image/gif",
        size: 42,
      ),
    ]

    try Test.eq(shown[0].images, infos)
    try Test.assert(
      not sent.text.include?(PNG) and not (try H.get(h, Protocol.session_path(id))).text.include?(PNG),
      "bytes",
    )

    forked = try Protocol.decode_branched((try H.post(h, Protocol.fork_path(id), "{}")).text)
    try Test.eq((try H.session(h, forked.id)).history[0].images, infos)
    H.restarted(h, setup, "") do |r|
      try Test.eq((try H.session(r, id)).history[0].images, infos)
      s = try H.subscribe(r, id)
      _ = try H.send(r, id, "And now?")
      _ = try H.until(s, Protocol.EventKind.TurnFinished)
      H.close(s)
      Test.eq(try user_content(r), expected)
    end
  end
end

# A model that does not take images gets no request and stores nothing, and the error says how to turn it on; the
# draft can go as text after.
def test_a_model_without_images_gets_no_request_and_nothing_is_stored() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"])) do |h|
    id = try H.new_session(h)
    refused = try H.send_images(h, id, "Look.", [png()])
    try Test.eq(refused.status, 409)
    failure = try failure_of(refused)
    try Test.eq(failure.kind, Protocol.KIND_IMAGE_UNSUPPORTED)
    try Test.assert(failure.message.include?("image_models") and failure.message.include?(MODEL), failure.message)
    try Test.eq((try H.session(h, id)).history.size, 0)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Just text.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    Test.eq(try first_user(h), JSON.from("Just text."))
  end
end

# A switch to a model that Finn does not know to take images keeps the session going with text, since the history's
# images are what the model that took them left; a new image is refused there.
def test_a_switch_to_a_model_not_known_to_take_images_goes_on_with_text_and_refuses_new_images() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse", "text.sse", "text.sse"], image_models: [MODEL])) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send_images(h, id, "Look.", [png()])
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    other = Protocol.UpdateSession(model: some("other-model"))
    try Test.eq((try H.update(h, id, other)).status, 200)
    refused = try H.send_images(h, id, "More.", [png()])
    try Test.eq(refused.status, 409)
    try Test.assert((try failure_of(refused)).message.include?("other-model"), refused.text)
    try Test.eq((try H.send(h, id, "And?")).status, 202)
    sub = try H.until(sub.with(seen: []), Protocol.EventKind.TurnFinished)
    _ = try H.update(h, id, Protocol.UpdateSession(model: some(MODEL)))
    _ = try H.send_images(h, id, "Again.", [png()])
    sub = try H.until(sub.with(seen: []), Protocol.EventKind.TurnFinished)
    H.close(sub)
    Test.eq((try H.session(h, id)).history.size, 6)
  end
end

# The running turn keeps its model while the session's changes, so a message queued into it is checked against the
# turn's: a text model gets no image after a switch to one that takes them.
def test_a_queued_image_is_checked_against_the_running_turns_model() -> Result[Void]
  H.using(H.Setup(replies: ["text_length.sse@hold", "text.sse"], image_models: [MODEL])) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    try Test.eq((try H.update(h, id, Protocol.UpdateSession(model: some("other-model")))).status, 200)
    _ = try H.send(h, id, "Hi.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try Test.eq((try H.update(h, id, Protocol.UpdateSession(model: some(MODEL)))).status, 200)
    refused = try H.send_images(h, id, "Look.", [png()])
    try Test.eq(refused.status, 409)
    try Test.eq((try failure_of(refused)).kind, Protocol.KIND_IMAGE_UNSUPPORTED)
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    Test.eq((try H.idle(h, id)).history.select { |m| not m.images.empty? }.size, 0)
  end
end

# The turn that a cut answer ends starts the next one with the model of then: when that model cannot take the queue's
# images, the queue is dropped and told with `queue_dropped`, as a stop does, and no request is made.
def test_a_queue_that_the_next_turns_model_cannot_take_is_dropped_and_told() -> Result[Void]
  H.using(H.Setup(replies: ["text_length.sse@hold", "text.sse"], image_models: [MODEL])) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hi.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try Test.eq((try H.send_images(h, id, "", [png()])).status, 202)
    try Test.eq((try H.send(h, id, "More.")).status, 202)
    try Test.eq((try H.update(h, id, Protocol.UpdateSession(model: some("other-model")))).status, 200)
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.Error)
    H.close(sub)
    told = error_messages(sub.seen)
    try Test.eq(told.size, 1)
    try Test.assert(told[0].include?("2 queued message(s) were not sent") and told[0].include?("other-model"), told[0])
    try Test.eq(sub.seen.select { |s| Protocol.event_kind(s.event) == Protocol.EventKind.TurnStarted }.size, 1)
    Test.eq((try H.idle(h, id)).history.select { |m| m.text == "More." }.size, 0)
  end
end

# A message with images alone is allowed; one sent into a running turn carries its images to the model with the tool
# result, shown as a queued message with them, and so do the events.
def test_a_steered_message_with_an_image_reaches_the_model_and_is_shown() -> Result[Void]
  setup = H.Setup(replies: ["write_file.sse", "text.sse"], image_models: [MODEL])
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    queued = try Protocol.decode_message_accepted((try H.send_images(h, id, "", [png()])).text)
    try Test.assert(queued.message_id.some?, "queued into the turn")
    _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    info = Protocol.ImageInfo(
      digest: some("b1ff9c8ea3a780bad09b346c423d2d0e46815926879b18e841d928376a946640"),
      media_type: "image/png",
      size: 69,
      name: some("shot.png"),
    )

    events = sub.seen.map { |s| s.event }
    try Test.eq(events.select { |e| delivered_images(e) == [info] }.size, 1)
    try Test.eq(events.select { |e| queued_images(e) == [info] }.size, 1)
    shown = (try H.session(h, id)).history
    try Test.eq(shown.select { |m| m.queued }.map { |m| m.images }, [[info]])
    _ = try H.next_request(h)
    last = try JSON.list(try JSON.get(try JSON.parse((try H.next_request(h)).body), "messages"))
    Test.eq(JSON.get(last.last, "content"), ok(JSON.array([image_part("image/png", PNG)])))
  end
end

def too_large(h: H.Harness, id: String, images: List[Protocol.ImageInput], setting: String) -> Result[Void]
  refused = try H.send_images(h, id, "Look.", images)
  failure = try failure_of(refused)
  try Test.eq(refused.status, 413)
  try Test.eq(failure.kind, Protocol.KIND_IMAGE_TOO_LARGE)
  Test.assert(failure.message.include?(setting), failure.message)
end

def queued_images(event: Protocol.Event) -> List[Protocol.ImageInfo]
  case event
    Protocol.Event.MessageQueued(queued) -> queued.images
    _ -> []
  end
end

def delivered_images(event: Protocol.Event) -> List[Protocol.ImageInfo]
  case event
    Protocol.Event.MessageDelivered(delivered) -> delivered.images
    _ -> []
  end
end

# Bytes that are no PNG, JPEG, GIF or WebP, whatever the name says, and text that is no base64, are
# `image.invalid`; each limit is `image.too_large`; nothing of a refused message is stored.
def test_wrong_bytes_and_each_limit_are_refused_before_anything_is_stored() -> Result[Void]
  limits = Images.Limits(image_bytes: 50, message_images: 2, request_images: 3, request_bytes: 60)
  setup = H.Setup(replies: ["text.sse"], image_models: [MODEL], image_limits: some(limits))
  H.using(setup) do |h|
    id = try H.new_session(h)
    text = Protocol.ImageInput(data: "aGVsbG8gd29ybGQ=", name: some("really.png"))
    for bad in [text, Protocol.ImageInput(data: "not base64!")]
      refused = try H.send_images(h, id, "Look.", [bad])
      try Test.eq(refused.status, 400)
      try Test.eq((try failure_of(refused)).kind, Protocol.KIND_IMAGE_INVALID)
    end

    try too_large(h, id, [png()], "FINN_MAX_IMAGE_BYTES")
    try too_large(h, id, [gif(), gif(), gif()], "at most 2 images")
    try Test.eq((try H.session(h, id)).history.size, 0)
    sub = try H.subscribe(h, id)
    _ = try H.send_images(h, id, "One.", [gif()])
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    # The history's image and the new one are over the limit of a request.
    again = try H.send_images(h, id, "Two.", [gif()])
    try Test.eq(again.status, 413)
    try Test.assert((try failure_of(again)).message.include?("FINN_MAX_REQUEST_IMAGE_BYTES"), again.text)
    Test.eq((try H.session(h, id)).history.size, 2)
  end
end

# An image in the middle of the history is folded into the summary as a note of its type and size, never its bytes.
def test_compaction_keeps_the_bytes_of_an_image_out_of_the_summary_request() -> Result[Void]
  replies = ["write_file.sse", "text.sse", "text_cached.sse", "summary.sse", "text.sse"]
  setup = H.Setup(replies: replies, context_window: 120, image_models: [MODEL])
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send_images(h, id, "", [png()])
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Go on.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    summary = try H.next_request(h)
    try Test.assert(not summary.body.include?(PNG), "the bytes of the image are in the summary request")
    try Test.assert(summary.body.include?("image/png"), "the image is not noted")
    after = try H.next_request(h)
    try Test.assert(not after.body.include?(PNG), "the folded image is sent again")
    Test.assert(after.body.include?("Go on."), "the turn went on")
  end
end

# What a file keeps of a message with images reads back the same: the user record and the queued one, the blocks of a
# round's messages, and the title of a session whose first message has an image too long for the list to read.
def test_the_images_of_a_session_file_read_back() -> Result[Void]
  port = Store.memory(["/m"])
  header = Store.Header(id: "s1", cwd: "/w", model: "m", created_ms: 1)
  file = try Store.create(port, "/m", header)
  attached = [
    Images.Attached(part: LLM.ImagePart(media_type: "image/png", data: PNG), name: some("shot.png")),
    Images.Attached(part: LLM.ImagePart(media_type: "image/gif", data: "R" * 300_000)),
  ]

  try Store.append_user(file, "Look at these.", images: attached)
  info = Protocol.ImageInfo(media_type: "image/png", size: 69, name: some("shot.png"))
  try Store.append_queued(file, "Also this.", images: [info])
  more = LLM.Message(role: LLM.Role.User, content: Images.blocks("Also this.", attached.take(1)))
  try Store.append_messages(file, [more])
  saved = try Store.load(file)
  expected = LLM.Message(role: LLM.Role.User, content: Images.blocks("Look at these.", attached))
  try Test.eq(saved.history, [expected, more])
  try Test.eq(saved.shown.map { |m| m.images.size }, [2, 1])
  try Test.eq(saved.shown[1].images, [info])
  Test.eq((try Store.listing(file)).title, "Look at these.")
end

# `read_file` on an image gives it to the model with the result, also after a restart; the clients see its type
# and size.
def test_the_model_sees_an_image_that_it_reads() -> Result[Void]
  setup = H.Setup(replies: ["read_image.sse", "text.sse", "text.sse"], image_models: [MODEL])
  H.using(setup) do |h|
    try written("#{h.work}/shot.png", Base64.strict_decode64(PNG).unwrap!)
    id = try H.new_session(h)
    try turn(h, id, "What is in shot.png?")
    _ = try H.next_request(h)
    note = JSON.from("[image: image/png, 69 bytes]")
    image = JSON.array([image_part("image/png", PNG)])
    try Test.eq((try contents(h)).drop(3), [note, image])
    H.restarted(h, setup.with(replies: ["text.sse"]), "") do |r|
      try turn(r, id, "And now?")
      Test.eq((try contents(r)).drop(3).take(2), [note, image])
    end
  end
end

# An extension that gives another output in place of the result holds the image back too.
def test_a_wrapper_that_replaces_the_result_holds_the_image_back() -> Result[Void]
  withheld = ->(_name: String, _call: Extensions.Call, next: Fn[Result[String]]) {
    _ = next.call()
    ok("withheld")
  }

  registry = Extensions.Registry(wrappers: [withheld])
  setup = H.Setup(replies: ["read_image.sse", "text.sse"], image_models: [MODEL], registry: some(registry))
  H.using(setup) do |h|
    try written("#{h.work}/shot.png", Base64.strict_decode64(PNG).unwrap!)
    id = try H.new_session(h)
    try turn(h, id, "What is in shot.png?")
    _ = try H.next_request(h)
    Test.eq((try contents(h)).drop(3), [JSON.from("withheld")])
  end
end

# A history over a limit (a tool read an image while another waited in the queue) still takes a text.
def test_a_history_over_the_image_limit_still_takes_a_text() -> Result[Void]
  setup = vision()
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send_images(h, id, "Look.", [png(), gif()])
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    H.restarted(h, setup.with(image_limits: some(Images.Limits(request_images: 1))), "") do |r|
      try Test.eq((try H.send_images(r, id, "More.", [png()])).status, 413)
      turn(r, id, "Plain text.")
    end
  end
end

# A model that is not known to take images gets an error in place of the image, and the turn goes on.
def test_a_model_without_images_cannot_read_one() -> Result[Void]
  H.using(H.Setup(replies: ["read_image.sse", "text.sse"])) do |h|
    try written("#{h.work}/shot.png", Base64.strict_decode64(PNG).unwrap!)
    id = try H.new_session(h)
    try turn(h, id, "What is in shot.png?")
    _ = try H.next_request(h)
    last = JSON.string((try contents(h)).last).unwrap_or("")
    Test.assert(last.include?("not known to take images"), "wrong result: #{last}")
  end
end

def turn(h: H.Harness, id: String, text: String) -> Result[Void]
  sub = try H.subscribe(h, id)
  _ = try H.send(h, id, text)
  _ = try H.until(sub, Protocol.EventKind.TurnFinished)
  H.close(sub)
  ok()
end

# The contents of the messages of the next request, the system prompt first.
def contents(h: H.Harness) -> Result[List[JSON.Value]]
  messages = try JSON.list(try JSON.get(try JSON.parse((try H.next_request(h)).body), "messages"))
  ok(messages.map { |m| JSON.get(m, "content").unwrap_or(JSON.null()) })
end

def read_result(image: String) -> LLM.Message
  part = LLM.ImagePart(media_type: "image/png", data: image)
  result = LLM.ToolOutput(tool_use_id: "c1", content: "[image]", images: [part])
  LLM.Message(role: LLM.Role.User, content: [LLM.Block.ToolResult(result)])
end

def test_the_image_of_a_tool_result_reads_back_from_the_session_file() -> Result[Void]
  port = Store.memory(["/m"])
  file = try Store.create(port, "/m", Store.Header(id: "s1", cwd: "/w", model: "m", created_ms: 1))
  try Store.append_user(file, "Look.")
  try Store.append_messages(file, [read_result(PNG)])
  saved = try Store.load(file)
  try Test.eq(saved.history.drop(1), [read_result(PNG)])
  try Test.eq([Images.images_of(saved.history).size, Images.sent_images(saved.history).size], [1, 0])
  Test.eq(Images.images_of(Images.without_tool_images(saved.history)), [])
end

# A file that is no image is left to the text read; an image past a limit is refused, before it can break a later call.
def test_the_images_a_tool_reads_hold_the_limits() -> Result[Void]
  path = "#{System.env("TMPDIR").unwrap_or("/tmp")}/agc-image-#{Random.int(0, 999999999)}"
  checked = tool_image_limits(path)
  _ = Path.remove(path)
  checked
end

def tool_image_limits(path: String) -> Result[Void]
  empty = LLM.Message(role: LLM.Role.User, content: [])
  bytes = Base64.strict_decode64(PNG).unwrap!
  try written(path, "text".bytes)
  try Test.eq((try Images.from_file(Images.Limits(), path, [], empty)).none?, true)
  try written(path, bytes)
  taken = try Images.from_file(Images.Limits(), path, [], empty)
  try Test.eq(taken.map { |image| image.part.data }, some(PNG))
  try refused(Images.from_file(Images.Limits(image_bytes: 68), path, [], empty), "over 68 bytes")
  try refused(Images.from_file(Images.Limits(request_images: 1), path, [read_result(PNG)], empty), "2 images, over 1")
  full = read_result("R" * 16_000_000)
  try refused(Images.from_file(Images.Limits(request_bytes: 50_000_000), path, [], full), "in a later call")
  many = (0...20).to_a.map { |_| read_result(PNG) }
  try refused(Images.from_file(Images.Limits(), path, many, empty), "20 images already")
  wide = Bytes.concat([bytes.take(16), try Bytes.from_list([0, 0, 31, 65]), bytes.drop(20)])
  try written(path, wide)
  refused(Images.from_file(Images.Limits(), path, [], empty), "8000 pixels")
end

def written(path: String, bytes: Bytes) -> Result[Void]
  File.open(path, "write") do |file| File.write_bytes(file, bytes) end
end

def refused(read: Result[Optional[Images.Attached]], why: String) -> Result[Void]
  case read
    ok(_) -> error("an image was taken: #{why}")
    error(e) -> Test.assert(e.kind == Protocol.KIND_IMAGE_TOO_LARGE and e.message.include?(why), e.message)
  end
end

# The catalog says a model takes images when `modalities.input` has `image` and that it takes none when it lists inputs
# without it; an entry that says nothing is not known, as a model the catalog does not list.
def test_the_catalog_says_which_models_take_images() -> Result[Void]
  listed = <<~JSON
    {"p": {"models": {
      "sees": {"modalities": {"input": ["text", "image"]}},
      "reads": {"modalities": {"input": ["text"]}},
      "silent": {}}}}
  JSON

  models = try Catalog.parse(listed)
  try Test.eq(models.map { |m| m.id }, ["reads", "sees", "silent"])
  Test.eq(models.map { |m| m.images }, [some(false), some(true), none])
end

def refusal_of[T](result: Result[T]) -> String
  case result
    ok(_) -> "none"
    error(e) -> "#{e.kind} #{e.message}"
  end
end

# A ChatGPT login has no catalog entry of its own: OpenAI's says which of its models take images.
def test_a_chatgpt_model_takes_images_as_the_openai_one_does() -> Result[Void]
  listed = <<~JSON
    {"openai": {"models": {
      "sees": {"tool_call": true, "modalities": {"input": ["text", "image"]}},
      "reads": {"tool_call": true, "modalities": {"input": ["text"]}}}}}
  JSON

  http = try HTTP.serve(
    "127.0.0.1",
    0,
    HTTP.app(->(_request: HTTP.Request) { ok(HTTP.Response(status: 200, headers: [], body: listed.bytes)) }),
  )

  catalog = Catalog.start(
    Catalog.Options(
      url: "http://127.0.0.1:#{HTTP.local_port(http)}/api.json",
      cache: "#{System.env("TMPDIR").unwrap_or("/tmp")}/agc-catalog-#{Random.int(0, 999999999)}/models.json",
    ),
  )

  models = Images.Models(catalog: some(catalog), provider: "chatgpt", wait_ms: 5000)
  taken = ["sees", "reads", "other"].map { |model| Images.takes(models, model) }
  Catalog.stop(catalog)
  HTTP.close_server(http)
  Test.eq(taken, [some(true), some(false), none])
end

# The four limits hold at the edge (an image of exactly the size, a message of exactly the count, the bytes of a
# message and the images and bytes of a request exactly full) and refuse one over, naming the setting.
def test_each_limit_holds_at_the_edge_and_refuses_one_over() -> Result[Void]
  limits = Images.Limits(image_bytes: 69, message_images: 2, request_images: 3, request_bytes: 207)
  two = [png(), png()]
  try Test.eq(refusal_of(Images.read(limits, two)), "none")
  try Test.assert(refusal_of(Images.read(limits, two + [png()])).include?("at most 2 images"), "count")
  try Test.assert(refusal_of(Images.read(limits.with(image_bytes: 68), two)).include?("FINN_MAX_IMAGE_BYTES"), "size")
  small = limits.with(request_bytes: 137)
  try Test.assert(refusal_of(Images.read(small, two)).include?("FINN_MAX_REQUEST_IMAGE_BYTES"), "bytes")

  held = LLM.Message(role: LLM.Role.User, content: Images.blocks("", [attached(PNG), attached(PNG)]))
  try Test.eq(Images.fit(limits, [held], [attached(PNG)], []).ok?, true)
  try Test.eq(Images.fit(limits, [held], [], [attached(PNG)]).ok?, true)
  over = Images.fit(limits, [held], [attached(PNG)], [attached(PNG)])
  try Test.assert(refusal_of(over).include?("over 3"), "request images")
  tight = Images.fit(limits.with(request_bytes: 206), [held], [attached(PNG)], [])
  Test.assert(refusal_of(tight).include?("FINN_MAX_REQUEST_IMAGE_BYTES"), "request bytes")
end

# The first bytes decide the format: JPEG, GIF and WebP as well as PNG, and a WAV (RIFF too) or a file that ends at
# its signature or header is no image.
def test_the_first_bytes_decide_the_format() -> Result[Void]
  inputs = [PNG, JPEG, GIF, WEBP].map { |data| Protocol.ImageInput(data: data) }
  read = try Images.read(Images.Limits(), inputs)
  try Test.eq(read.map { |image| image.part.media_type }, ["image/png", "image/jpeg", "image/gif", "image/webp"])
  for data in [WAV, SIGNATURE, "R0lGODlhAQAB", "/9j/"]
    refused = refusal_of(Images.read(Images.Limits(), [Protocol.ImageInput(data: data)]))
    try Test.assert(refused.start_with?(Protocol.KIND_IMAGE_INVALID), "#{data}: #{refused}")
  end

  ok()
end

def error_messages(seen: List[H.Seen]) -> List[String]
  seen.flat_map do |s|
    case s.event
      Protocol.Event.Error(failure) -> [failure.message]
      _ -> []
    end
  end
end

# A message accepted into a running turn is committed with the others as one record of the session file, which has a
# line: one whose text and images would pass it is refused with 413, and the turn goes on.
def test_a_queue_over_a_record_of_the_file_is_refused_and_the_turn_goes_on() -> Result[Void]
  setup = H.Setup(replies: ["write_file.sse", "text.sse"], image_models: [MODEL])
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    images = [large(3_700_000), large(3_700_000), large(3_700_000)]
    refused = try H.send_images(h, id, "x" * 1_000_000, images)
    try Test.eq(refused.status, 413)
    _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    Test.eq(error_messages(sub.seen), [])
  end
end

# A turn that began with an image alone and was cut by a restart does not take the answer of the turn before as its
# own: the session shows it, and the model gets it, once.
def test_a_cut_turn_of_an_image_only_message_keeps_the_earlier_answer_once() -> Result[Void]
  setup = H.Setup(replies: ["text.sse", "write_file.sse", "text.sse"], image_models: [MODEL])
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hi.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send_images(h, id, "", [png()])
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    H.close(sub)
    H.restarted(h, setup, "") do |r|
      shown = (try H.session(r, id)).history.select { |m| m.text.include?("pleasure") }
      try Test.eq(shown.size, 1)
      _ = try H.send(r, id, "Next.")
      _ = try H.idle(r, id)
      messages = try H.request_messages(r, 3)
      Test.eq(messages.select { |m| JSON.encode(m).include?("pleasure") }.size, 1)
    end
  end
end

# Messages queued with an image each, which a cut answer leaves for the next turn, go to the model as one message
# with both images after the text, and each is delivered with its own.
def test_the_images_of_merged_messages_reach_the_model() -> Result[Void]
  setup = H.Setup(replies: ["text_length.sse@hold", "text.sse"], image_models: [MODEL])
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hi.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    _ = try H.send_images(h, id, "A.", [png()])
    _ = try H.send_images(h, id, "B.", [gif()])
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    delivered = sub.seen.map { |s| s.event }.flat_map { |e| [delivered_images(e).size] }.select { |n| n > 0 }
    try Test.eq(delivered, [1, 1])
    _ = try H.next_request(h)
    messages = try JSON.list(try JSON.get(try JSON.parse((try H.next_request(h)).body), "messages"))
    content = try JSON.list(try JSON.get(messages.last, "content"))
    try Test.eq(content.size, 3)
    try Test.eq(content.drop(1), [image_part("image/png", PNG), image_part("image/gif", GIF)])
    ok()
  end
end
