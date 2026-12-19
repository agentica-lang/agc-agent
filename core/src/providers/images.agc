## The images of a message: what the server takes (PNG, JPEG, GIF and WebP, by their first bytes), the limits it
## holds, and whether a model takes them. The bytes of an image never go into an error.

import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Catalog from "catalog"

## The longest line of a session file: a record of a message holds its text and its images as base64. A byte limit
## of the images cannot be over what the line takes of them.
RECORD_BYTES = 16_777_216
MAX_LIMIT_BYTES = (RECORD_BYTES / 4) * 3

## The limits of the server. An image, a message and a request (the history's images with the new ones) each have one.
struct Limits
  image_bytes: Int = Protocol.MAX_IMAGE_BYTES
  message_images: Int = Protocol.MAX_MESSAGE_IMAGES
  request_images: Int = Protocol.MAX_REQUEST_IMAGES
  request_bytes: Int = Protocol.MAX_REQUEST_IMAGE_BYTES
end

## An image that was checked: what the model gets, and the name to show.
struct Attached
  part: LLM.ImagePart
  name: Optional[String] = none
end

## What a model of a provider is known to take.
struct Models
  catalog: Optional[Catalog.Catalog] = none
  provider: String = ""
  ## The models of the config file and of `FINN_IMAGE_MODELS` that take images.
  listed: List[String] = []
  wait_ms: Int = 1500
end

## The images of `inputs`, checked as one message: each is base64 of a PNG, JPEG, GIF or WebP (by its first bytes,
## whatever a client says) within the limits. Errors: `image.invalid`, `image.too_large`.
def read(limits: Limits, inputs: List[Protocol.ImageInput]) -> Result[List[Attached]]
  if inputs.size > limits.message_images
    return refused("a message takes at most #{limits.message_images} images, not #{inputs.size}")
  end

  out: List[Attached] = []
  total = 0
  for at in 0...inputs.size
    given = inputs[at]
    label = "image #{at + 1}"
    if decoded_size(given.data) > limits.image_bytes
      message = "#{label} is over #{limits.image_bytes} bytes"
      return refused(message, "FINN_MAX_IMAGE_BYTES")
    end

    decoded = Base64.strict_decode64(given.data)
    return error("#{label} is not base64", kind: Protocol.KIND_IMAGE_INVALID) if not decoded.ok?

    bytes = decoded.unwrap!
    kind = media_type(bytes)
    return error("#{label} is not a PNG, JPEG, GIF or WebP image", kind: Protocol.KIND_IMAGE_INVALID) if kind.none?

    if not whole?(kind.unwrap!, bytes)
      return error("#{label} ends before its header does", kind: Protocol.KIND_IMAGE_INVALID)
    end

    total = total + bytes.size
    if total > limits.request_bytes
      return refused("the images of a message are over #{limits.request_bytes} bytes", "FINN_MAX_REQUEST_IMAGE_BYTES")
    end

    out = out.push(Attached(part: LLM.ImagePart(media_type: kind.unwrap!, data: given.data), name: given.name))
  end

  ok(out)
end

## Whether the first bytes of the file at `path` are those of an image.
def file?(path: String) -> Result[Bool] = ok((try type_of(path)).some?)

## The media type of the image file at `path` by its first bytes, none when they are not of one.
def type_of(path: String) -> Result[Optional[String]] = ok(media_type(try first_bytes(path, HEAD_BYTES)))

## The text of a tool result that carries `image`.
def note(image: LLM.ImagePart) -> String = "[image: #{image.media_type}, #{decoded_size(image.data)} bytes]"

## The file at `path` as an image that a tool attaches to its result, none when its first bytes are not of one.
## `history` is what the request carries already and `round` the results of the same round, which share a record of the
## session file. Errors: `image.invalid`, `image.too_large`.
def from_file(
  limits: Limits,
  path: String,
  history: List[LLM.Message],
  round: LLM.Message,
) -> Result[Optional[Attached]]
  kind = media_type(try first_bytes(path, HEAD_BYTES))
  return ok(none) if kind.none?

  if (try File.stat(path)).size_bytes > limits.image_bytes
    return refused("the image is over #{limits.image_bytes} bytes", "FINN_MAX_IMAGE_BYTES")
  end

  bytes = try first_bytes(path, limits.image_bytes)
  if not whole?(kind.unwrap!, bytes)
    return error("the image ends before its header does", kind: Protocol.KIND_IMAGE_INVALID)
  end

  if kind == some("image/png") and [side(bytes, 16), side(bytes, 20)].max.unwrap! > MAX_SIDE
    return refused("the image is over #{MAX_SIDE} pixels wide or high: make a smaller copy")
  end

  image = Attached(part: LLM.ImagePart(media_type: kind.unwrap!, data: Base64.strict_encode64(bytes)))
  held = images_of([round]).map { |part| part.data.bytesize }.sum
  if held + image.part.data.bytesize > RECORD_BYTES - ROUND_ROOM
    return refused("the images of these calls are too large together: read this one in a later call")
  end

  if images_of(history.push(round)).size >= READ_IMAGES
    return refused("the request has #{READ_IMAGES} images already: /compact folds those of the history")
  end

  try fit(limits, history.push(round), [], [image])
  ok(some(image))
end

## `messages` without the images of their tool results, for a model that takes none: their texts name them.
def without_tool_images(messages: List[LLM.Message]) -> List[LLM.Message]
  messages.map { |message| message.with(content: message.content.map(&without_images)) }
end

## Whether a request with `history`, the images `waiting` in the turn's queue and the `added` ones stays within the
## limits. Error `image.too_large`.
def fit(limits: Limits, history: List[LLM.Message], waiting: List[Attached], added: List[Attached]) -> Result[Void]
  held = images_of(history) + (waiting + added).map { |image| image.part }
  if held.size > limits.request_images
    message = "the request would carry #{held.size} images, over #{limits.request_images}"
    return refused(message)
  end

  bytes = held.map { |part| decoded_size(part.data) }.sum
  if bytes > limits.request_bytes
    return refused(
      "the request would carry #{bytes} bytes of images, over #{limits.request_bytes}",
      "FINN_MAX_REQUEST_IMAGE_BYTES",
    )
  end

  ok()
end

## Whether the model takes images: some(true) when the config lists it or the catalog says so, some(false) when the
## catalog lists it without them, none when nothing says.
def takes(models: Models, model: String) -> Optional[Bool]
  return some(true) if models.listed.include?(model)

  for catalog in option_list(models.catalog)
    _ = Catalog.wait(catalog, models.wait_ms)
    for found in option_list(Catalog.find(catalog, catalog_id(models.provider), model))
      return found.images
    end
  end

  none
end

## Where the catalog says which models of `provider` take images. A ChatGPT login has no entry of its own, so that its
## calls have no price; its models are OpenAI's.
def catalog_id(provider: String) -> String
  return "openai" if provider == "chatgpt"

  provider
end

## Whether `model`, of which `known` says whether it takes images, may get them: a model that is known to take them
## does; one that is not known to takes only those that are in the history already, never new ones (`added`); one
## known not to takes none. Error `image.unsupported`.
def unsupported(model: String, known: Optional[Bool], added: Bool) -> Result[Void]
  return ok() if known == some(true) or (known.none? and not added)

  why = "Finn does not know that it takes images"
  if known == some(false)
    why = "the model catalog lists it as text only"
  end

  way = "switch to a model that takes images (/model), or fork the session from before them"
  subject = "the session's history has images"
  if added
    way = "add it to `image_models` of its provider in the config file or to FINN_IMAGE_MODELS if it does"
    subject = "the message has images"
  end

  error("#{subject} and the model #{model} takes none: #{why}; #{way}", kind: Protocol.KIND_IMAGE_UNSUPPORTED)
end

## The index of the last user message that holds text or an image (a task; the tool results hold neither), or the size
## when there is none.
def last_task(history: List[LLM.Message]) -> Int
  at = history.size
  for i in 0...history.size
    if history[i].role == LLM.Role.User and history[i].content.any? { |block| task?(block) }
      at = i
    end
  end

  at
end

## The images that the user sent in `messages`, in order.
def sent_images(messages: List[LLM.Message]) -> List[LLM.ImagePart] = images_of(without_tool_images(messages))

## The images in `messages`, in order, those of the tool results too.
def images_of(messages: List[LLM.Message]) -> List[LLM.ImagePart]
  out: List[LLM.ImagePart] = []
  for message in messages
    for block in message.content
      case block
        LLM.Block.Image(part) -> out = out.push(part)
        LLM.Block.ToolResult(result) -> out = out + result.images
        _ -> nil
      end
    end
  end

  out
end

## The content of a user message: the text, if any, then the images.
def blocks(text: String, images: List[Attached]) -> List[LLM.Block]
  parts = images.map { |image| LLM.Block.Image(image.part) }
  return [LLM.Block.Text(LLM.TextPart(text: text))] + parts if not text.empty? or parts.empty?

  parts
end

## The bytes that the record of a user message takes in the session file for `texts` and `images`: a text is in the
## record up to three times (the text, what was typed, its part).
def record_bytes(texts: List[String], images: List[Attached]) -> Int
  text = texts.map { |each| JSON.encode(JSON.from(each)).bytesize }.sum
  data = images.map { |image| image.part.data.bytesize + NAME_ROOM }.sum
  text * 3 + data
end

## What clients see of an image.
def info(image: Attached) -> Protocol.ImageInfo
  Protocol.ImageInfo(
    media_type: image.part.media_type,
    size: decoded_size(image.part.data),
    name: image.name,
    digest: digest(image.part),
  )
end

## The SHA-256 of the image bytes, or none when `data` is no strict base64: hashing "" instead would give every
## undecodable part the digest of the empty image, and the compat layer would point its `media:` refs at it.
def digest(image: LLM.ImagePart) -> Optional[String]
  case Base64.strict_decode64(image.data)
    ok(bytes) -> some(OpenSSL.Digest.sha256_hexdigest(bytes))
    error(_) -> none
  end
end

## The bytes that `data`, base64, decodes to.
def decoded_size(data: String) -> Int
  padding = 0
  if data.end_with?("==")
    padding = 2
  elsif data.end_with?("=")
    padding = 1
  end

  (data.bytesize / 4) * 3 - padding
end

private

NAME_ROOM = 512
HEAD_BYTES = 12
PIECE_BYTES = 1_048_576
# What a round's texts may take of its record, beside its images.
ROUND_ROOM = 1_048_576
# Anthropic refuses a larger image, and then every later request of the session, since it stays in the history.
MAX_SIDE = 8000
# Past 20 images in a request, Anthropic refuses those over a smaller size, also the ones that it took before.
READ_IMAGES = 20

def without_images(block: LLM.Block) -> LLM.Block
  case block
    LLM.Block.ToolResult(result) -> LLM.Block.ToolResult(result.with(images: []))
    _ -> block
  end
end

def first_bytes(path: String, size: Int) -> Result[Bytes]
  File.open(path) do |file|
    out: List[Bytes] = []
    left = size
    while left > 0
      piece = try File.read_bytes(file, [left, PIECE_BYTES].min.unwrap!)
      break if piece.empty?

      out = out.push(piece)
      left = left - piece.size
    end

    ok(Bytes.concat(out))
  end
end

# A big-endian 32-bit number: the width of a PNG is at 16 and its height at 20.
def side(bytes: Bytes, at: Int) -> Int = bytes.drop(at).take(4).to_a.reduce(0, ->(sum, byte) { sum * 256 + byte })

def task?(block: LLM.Block) -> Bool
  case block
    LLM.Block.Text(_), LLM.Block.Image(_) -> true
    _ -> false
  end
end

# An image that ends before its header does is a cut file, which a provider refuses.
def whole?(kind: String, bytes: Bytes) -> Bool
  case kind
    "image/png" -> bytes.size >= 33 and bytes.drop(12).take(4) == "IHDR".bytes
    "image/jpeg" -> bytes.size >= 20
    "image/gif" -> bytes.size >= 13
    _ -> bytes.size >= 20 and ["VP8 ", "VP8L", "VP8X"].any? { |chunk| bytes.drop(12).take(4) == chunk.bytes }
  end
end

def refused[T](what: String, setting: String = "") -> Result[T]
  return error(what, kind: Protocol.KIND_IMAGE_TOO_LARGE) if setting.empty?

  error("#{what} (the limit is set by #{setting})", kind: Protocol.KIND_IMAGE_TOO_LARGE)
end

# The first bytes decide, never a name or what a client says.
def media_type(bytes: Bytes) -> Optional[String]
  head = bytes.take(12).to_a
  return some("image/png") if head.take(8) == [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]
  return some("image/jpeg") if head.take(3) == [0xff, 0xd8, 0xff]
  return some("image/gif") if bytes.take(6) == "GIF87a".bytes or bytes.take(6) == "GIF89a".bytes
  return some("image/webp") if bytes.take(4) == "RIFF".bytes and bytes.drop(8).take(4) == "WEBP".bytes

  none
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(x) -> [x]
    none -> []
  end
end
