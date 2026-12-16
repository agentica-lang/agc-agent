## The images that a user attaches to a message: the files that `@path` names in it, and the bytes that a client read
## from somewhere else (the clipboard).

import Protocol from "pkg/protocol/protocol"

EXTENSIONS = ["png", "jpg", "jpeg", "gif", "webp"]

## The image files named by the `@path` words of `text`, in order, each once; a relative path is read from `folder`. A
## word that names no image file that can be read, or one over the server's limit for an image, stays text, as every
## other `@` word does.
def image_mentions(text: String, folder: String) -> List[Protocol.ImageInput]
  words = text.replace("\n", " ").replace("\t", " ").split(" ").select { |word| image_word?(word) }
  paths = words.map { |word| path_of(word, folder) }.uniq
  paths.map { |path| read(path) }.select { |read| read.some? }.map { |read| read.unwrap! }
end

## An image from `bytes` with the `name` that its message shows.
def image_of(bytes: Bytes, name: String) -> Protocol.ImageInput
  Protocol.ImageInput(data: Base64.strict_encode64(bytes), name: some(name))
end

private

def image_word?(word: String) -> Bool
  word.start_with?("@") and word.include?(".") and EXTENSIONS.include?(word.split(".").last.downcase)
end

def path_of(word: String, folder: String) -> String
  path = word.slice(1, word.length - 1)
  return path if path.start_with?("/")

  "#{folder}/#{path}"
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
