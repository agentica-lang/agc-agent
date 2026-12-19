## The images of a message: what a client sends beside the text, what the replies and events say of them, and the
## limits that the server holds by default (its config can change them).

## The formats the server takes, by the first bytes of the image.
MEDIA_TYPES = ["image/png", "image/jpeg", "image/gif", "image/webp"]
## The most bytes of one image, the most images of one message, and the most images and bytes that one request to the
## model carries (the history's images and the new ones). The strictest provider takes 5 MB of base64 for an image and
## 20 MB for a whole request.
MAX_IMAGE_BYTES = 3_750_000
MAX_MESSAGE_IMAGES = 20
MAX_REQUEST_IMAGES = 100
MAX_REQUEST_IMAGE_BYTES = 12_000_000
## The most bytes of the body of a message with images, base64 and JSON included.
MAX_MESSAGE_BODY_BYTES = 20_971_520

## An image sent beside the text of `POST /v1/sessions/ID/messages`: its bytes in base64 (standard alphabet, padded),
## and a name to show. Its type is the one of its first bytes, whatever a client says.
struct ImageInput
  data: String
  name: Optional[String] = none
end

## What replies and events say of an image: never its bytes. `digest` is the SHA-256 of its bytes (hex), which the
## OpenCode compat layer names as `media:<digest>`; none from a server older than it, or a hand-built info.
struct ImageInfo
  digest: Optional[String] = none
  media_type: String
  ## The bytes of the image, not of its base64.
  size: Int
  name: Optional[String] = none
end

## What a client that draws text alone shows of a message: its text, then a line `[Image: name]` for each image.
def shown_text(text: String, images: List[ImageInfo]) -> String
  notes = images.map { |image| "[Image: #{image.name.unwrap_or(image.media_type)}]" }
  ([text].select { |said| not said.empty? } + notes).join("\n")
end

## The images of a message as a field of its wire record, left out when it has none.
def listed(images: List[ImageInfo]) -> JSON.Field[List[ImageInfo]]
  return JSON.Field.Absent if images.empty?

  JSON.Field.Value(images)
end
