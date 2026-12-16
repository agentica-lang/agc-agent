## The images of a message: what the server takes (PNG, JPEG, GIF and WebP, by their first bytes), the limits it holds,
## and whether a model takes them. The bytes of an image never go into an error.

import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Catalog from "catalog"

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
    return refused(
      "a message takes at most #{limits.message_images} images, not #{inputs.size}",
      "FINN_MAX_MESSAGE_IMAGES",
    )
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

    total = total + bytes.size
    if total > limits.request_bytes
      return refused("the images of a message are over #{limits.request_bytes} bytes", "FINN_MAX_REQUEST_IMAGE_BYTES")
    end

    out = out.push(Attached(part: LLM.ImagePart(media_type: kind.unwrap!, data: given.data), name: given.name))
  end

  ok(out)
end

## Whether a request with `history`, the images `waiting` in the turn's queue and the `added` ones stays within the
## limits. Error `image.too_large`.
def fit(limits: Limits, history: List[LLM.Message], waiting: List[Attached], added: List[Attached]) -> Result[Void]
  held = images_of(history) + (waiting + added).map { |image| image.part }
  if held.size > limits.request_images
    message = "the request would carry #{held.size} images, over #{limits.request_images}"
    return refused(message, "FINN_MAX_REQUEST_IMAGES")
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
    for found in option_list(Catalog.find(catalog, models.provider, model))
      return some(found.images)
    end
  end

  none
end

## The error of `model` taking no images when `held` of them come with the message or the history.
def unsupported(model: String, known: Optional[Bool], history: Bool) -> Result[Void]
  why = "Finn does not know that it takes images"
  if known == some(false)
    why = "the model catalog lists it as text only"
  end

  way = "add it to `image_models` of its provider in the config file or to FINN_IMAGE_MODELS if it does"
  if history
    way = "switch to a model that takes images (/model), or fork the session from before them"
  end

  subject = "the message has images"
  if history
    subject = "the session's history has images"
  end

  error("#{subject} and the model #{model} takes none: #{why}; #{way}", kind: Protocol.KIND_IMAGE_UNSUPPORTED)
end

## The images in `messages`, in order.
def images_of(messages: List[LLM.Message]) -> List[LLM.ImagePart]
  out: List[LLM.ImagePart] = []
  for message in messages
    for block in message.content
      case block
        LLM.Block.Image(part) -> out = out.push(part)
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

## What clients see of an image.
def info(image: Attached) -> Protocol.ImageInfo
  Protocol.ImageInfo(media_type: image.part.media_type, size: decoded_size(image.part.data), name: image.name)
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

def refused[T](what: String, setting: String) -> Result[T]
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
