## The images that a user attaches to a message: the files that `@path` names in it, and the bytes that a client read
## from somewhere else (the clipboard).

import Protocol from "pkg/protocol/protocol"

EXTENSIONS = ["png", "jpg", "jpeg", "gif", "webp"]

## The image files named by the `@path` words of `text`, in order, each once; a relative path is read from `folder`
## (the current folder when it is empty). Punctuation around a word does not belong to the path, unless a file with the
## name as written exists. A word that names no image file that can be read, or one over the server's limit for an
## image, stays text, as every other `@` word does, and so do those from the one that passes the limit of a request.
def image_mentions(text: String, folder: String) -> List[Protocol.ImageInput]
  base = folder
  if base == ""
    base = "."
  end

  words = text.replace("\n", " ").replace("\t", " ").split(" ").select { |word| word.include?("@") }
  images: List[Protocol.ImageInput] = []
  seen: List[String] = []
  encoded = 0
  for word in words
    for name in names(word)
      path = path_of(name, base)
      next if seen.include?(path)

      case read(path)
        some(image) ->
          encoded = encoded + image.data.length
          return images if encoded > (Protocol.MAX_REQUEST_IMAGE_BYTES / 3) * 4

          images = images.push(image)
          seen = seen.push(path)
          break
        none -> nil
      end
    end
  end

  images
end

## An image from `bytes` with the `name` that its message shows.
def image_of(bytes: Bytes, name: String) -> Protocol.ImageInput
  Protocol.ImageInput(data: Base64.strict_encode64(bytes), name: some(name))
end

## Whether a message was refused for its images, so that its text alone may still go.
def images_refused?(kind: String) -> Bool
  [Protocol.KIND_IMAGE_UNSUPPORTED, Protocol.KIND_IMAGE_INVALID, Protocol.KIND_IMAGE_TOO_LARGE].include?(kind)
end

private

OPENING = ["(", "[", "{", "\"", "'", "<"]
CLOSING = [".", ",", ";", ":", "!", "?", ")", "]", "}", "\"", "'", ">"]

# What the word may name, as written first, then without the punctuation around it; only an image file's name.
def names(word: String) -> List[String]
  clean = trimmed(word)
  return [] if not clean.start_with?("@") or not EXTENSIONS.include?(clean.split(".").last.downcase)

  found = [clean]
  if word.start_with?("@") and word != clean
    found = [word, clean]
  end

  found.map { |candidate| candidate.slice(1, candidate.length - 1) }
end

def trimmed(word: String) -> String
  chars = word.split("")
  while not chars.empty? and OPENING.include?(chars[0])
    chars = chars.drop(1)
  end

  while not chars.empty? and CLOSING.include?(chars.last)
    chars = chars.take(chars.size - 1)
  end

  chars.join("")
end

def path_of(name: String, folder: String) -> String
  return name if name.start_with?("/")

  "#{folder}/#{name}"
end

def read(path: String) -> Optional[Protocol.ImageInput]
  case File.stat(path)
    ok(info) if info.kind == "file" and info.size_bytes <= Protocol.MAX_IMAGE_BYTES ->
      case File.binread(path)
        ok(bytes) -> some(image_of(bytes, path.split("/").last))
        error(_) -> none
      end

    _ -> none
  end
end
