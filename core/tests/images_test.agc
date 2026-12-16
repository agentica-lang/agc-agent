import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Catalog from "../src/providers/catalog"
import Images from "../src/providers/images"
import Store from "../src/session/store"
import H from "support/harness"

MODEL = "qwen2.5-0.5b-instruct"
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
GIF = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"

def png() -> Protocol.ImageInput = Protocol.ImageInput(data: PNG, name: some("shot.png"))

def gif() -> Protocol.ImageInput = Protocol.ImageInput(data: GIF)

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
      Protocol.ImageInfo(media_type: "image/png", size: 69, name: some("shot.png")),
      Protocol.ImageInfo(media_type: "image/gif", size: 42),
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
# draft can go as text after. The same goes for a session whose history has images once the model changes: it is
# refused, never sent without them, until the model takes them again.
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

def test_a_switch_to_a_model_without_images_refuses_the_next_message_and_back_works() -> Result[Void]
  H.using(vision()) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send_images(h, id, "Look.", [png()])
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    other = Protocol.UpdateSession(model: some("other-model"))
    try Test.eq((try H.update(h, id, other)).status, 200)
    refused = try H.send(h, id, "And?")
    try Test.eq(refused.status, 409)
    failure = try failure_of(refused)
    try Test.eq(failure.kind, Protocol.KIND_IMAGE_UNSUPPORTED)
    try Test.assert(failure.message.include?("history"), failure.message)
    try Test.eq((try H.session(h, id)).history.size, 2)
    _ = try H.update(h, id, Protocol.UpdateSession(model: some(MODEL)))
    _ = try H.send(h, id, "And?")
    sub = try H.until(sub.with(seen: []), Protocol.EventKind.TurnFinished)
    H.close(sub)
    Test.eq((try H.session(h, id)).history.size, 4)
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
    info = Protocol.ImageInfo(media_type: "image/png", size: 69, name: some("shot.png"))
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
# `image.invalid`; each
# limit is `image.too_large` and names the setting; nothing of a refused message is stored.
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
    try too_large(h, id, [gif(), gif(), gif()], "FINN_MAX_MESSAGE_IMAGES")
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

# The catalog says a model takes images when `modalities.input` has `image`; a model that says nothing does not.
def test_the_catalog_says_which_models_take_images() -> Result[Void]
  listed = <<~JSON
    {"p": {"models": {
      "sees": {"modalities": {"input": ["text", "image"]}},
      "reads": {"modalities": {"input": ["text"]}},
      "silent": {}}}}
  JSON

  models = try Catalog.parse(listed)
  Test.eq(models.map { |m| [m.id, m.images.to_s] }, [["reads", "false"], ["sees", "true"], ["silent", "false"]])
end
