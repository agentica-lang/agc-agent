## The folder routes of the OpenCode compat app: `GET /api/fs/list` (the children of a folder, anywhere the server can
## read) and `GET /api/fs/find` (the folders or files under the location that a query names), which give names only,
## and `GET /api/fs/read/PATH`, which gives an image and no other file. The paths of the answers are relative to the
## location, so a folder outside it starts with `..`, and a folder ends with `/`, as OpenCode writes them. What a deny
## rule of `read_file` hides is hidden here too, by the path as listed and by its real path: the children of a folder
## are judged both ways, and the folder asked for itself, hidden by its spelling, its real path or a folder above it,
## is answered as missing (the location itself never is). A link is not listed among the children; a link named as the
## folder is followed when no deny rule hides it or what is listed through it, and the answers keep the spelling of
## the request.

import Images from "../providers/images"
import Sessions from "../session/session"
import Wire from "opencode_wire"

## The most entries one list answers: once sorted (folders first, then by name), the first of a bigger folder.
MAX_ENTRIES = 5000
## The longest a list reads the entries of a folder, `Dir.list` included; sorting what was read is not counted.
LIST_MS = 2000
## The longest one read of the disk may take.
STEP_MS = 500
DEFAULT_LIMIT = 50
## The largest image that `image` gives.
MAX_READ_BYTES = 20_000_000

## A status and a body, since the refusals are bodies too.
struct Reply
  status: Int
  body: String
end

## One answered name: its path as shown (a folder's ends with `/`) and whether it is a folder.
struct Entry
  path: String
  directory: Bool
end

struct MachinePath
  root: String
  path: String
end

struct Image
  path: String
  media_type: String
end

## The direct children of `requested` (a path, absolute or relative to `location`; empty is the location itself):
## folders first, then files, each by name. A requested folder that a deny rule hides (by its spelling or its real
## path) is answered as missing, like one that does not exist.
def list(sessions: Sessions.Sessions, location: String, requested: String, machine: Bool = false) -> Result[Reply]
  return ok(no_location(location)) if not folder?(location)

  directory = resolved(location, requested)
  deadline = Time.monotonic_ms + LIST_MS
  listed = Dir.list(directory, LIST_MS)
  return ok(missing(requested)) if not listed.ok?

  hidden = try Sessions.hiding(sessions, location)
  # The real path of the folder asked for, once: a child's real path is this joined with its name (the child
  # passed `lstat` as a file or folder, so its last part is no link), never resolved per child.
  real_directory = Path.real(directory).unwrap_or(directory)
  if hidden.call(directory) or (real_directory != directory and hidden.call(real_directory))
    return ok(missing(requested))
  end

  entries: List[Entry] = []
  for name in listed.unwrap!
    break if Time.monotonic_ms >= deadline

    child = joined(directory, name)
    real_child = joined(real_directory, name)
    # A machine listing names absolute paths, so a child is hidden by the deny rules of every session folder that
    # contains it (`denied?`, as `machine_path` judges it), not only by `location`'s: a broader folder's rules
    # would otherwise leak the names of files the ticketed read refuses.
    shown = visible?(hidden, child, real_child)
    if machine and shown
      shown = not Sessions.denied?(sessions, location, child, real_child).unwrap_or(true)
    end

    case File.lstat(child, STEP_MS)
      ok(info) if info.kind == "directory" and shown ->
        entries = entries.push(Entry(path: "#{relative(location, child)}/", directory: true))

      ok(info) if info.kind == "file" and shown ->
        entries = entries.push(Entry(path: relative(location, child), directory: false))

      _ -> nil
    end
  end

  sorted = entries.sort_by { |entry| order_key(entry.path) }.take(MAX_ENTRIES)
  if machine
    shown = sorted.map { |entry| Wire.encode_fs_entry(resolved(location, entry.path), entry.directory) }
    return ok(Reply(status: 200, body: "{\"data\":[#{shown.join(",")}]}"))
  end

  ok(answer(location, sorted))
end

## The folders and files under `location` that match `query`, best first, at most `limit` (a number; empty for 50).
## `kind` is `file`, `directory` or empty for both. The walk is that of the `@` list of a session: it skips the hidden
## entries and the folders of dependencies and build output, and stops at its bounds, so what a huge tree holds past
## them is not found.
def find(
  sessions: Sessions.Sessions,
  location: String,
  query: Optional[String],
  kind: String,
  limit: String,
) -> Result[Reply]
  return ok(no_location(location)) if not folder?(location)
  return ok(refused("query is required")) if query.none?
  return ok(refused("type must be file or directory")) if kind != "" and kind != "file" and kind != "directory"

  wanted = DEFAULT_LIMIT
  if not limit.empty?
    case limit.to_i
      ok(parsed) if parsed > 0 -> wanted = parsed
      _ -> return ok(refused("limit must be a positive number"))
    end
  end

  needle = query.unwrap_or("").strip.downcase
  return ok(answer(location, [])) if needle.empty?

  walked = try Sessions.walk(sessions, location, kind != "directory")
  entries: List[Entry] = []
  if kind != "directory"
    entries = entries + walked.files.map { |file| Entry(path: file, directory: false) }
  end

  if kind != "file"
    entries = entries + walked.dirs.map { |dir| Entry(path: "#{dir}/", directory: true) }
  end

  scored_entries = entries.sort_by { |entry| entry.path }.map { |entry| scored(needle, entry) }
  found = scored_entries.select { |hit| hit.score < NO_MATCH * RANK }
  ok(answer(location, found.sort_by { |hit| hit.score }.take(wanted).map { |hit| hit.entry }))
end

## The image at `requested` (absolute, or relative to `location`), which the app shows for a Markdown image of a
## message. None for what is missing, not a regular file, no image, over `MAX_READ_BYTES` or hidden by a deny rule.
def image(sessions: Sessions.Sessions, location: String, requested: String) -> Result[Optional[Image]]
  path = resolved(location, requested)
  real = Path.real(path).unwrap_or("")
  return ok(none) if real.empty? or try Sessions.denied?(sessions, location, path, real)

  case File.stat(real, STEP_MS)
    ok(info) if info.kind == "file" and info.size_bytes <= MAX_READ_BYTES ->
      case Images.type_of(real)
        ok(type) -> ok(type.map { |known| Image(path: real, media_type: known) })
        error(_) -> ok(none)
      end

    _ -> ok(none)
  end
end

## Machine paths must stay under an existing session, both as named and after following links.
## Prefer the innermost session so a broader one cannot bypass its deny rules.
def machine_path(sessions: Sessions.Sessions, requested: String, directory: Bool) -> Result[MachinePath]
  if not requested.start_with?("/") or segments(requested).include?("..") or requested.bytes.to_a.include?(0)
    return error("invalid machine path")
  end

  path = resolved("/", requested)
  real = try Path.real(path)
  root = try Sessions.containing_folder(sessions, path, real)
  return error("hidden file") if try Sessions.denied?(sessions, root, path, real)

  info = try File.stat(real, STEP_MS)
  return ok(MachinePath(path: path, root: root)) if directory and info.kind == "directory"

  return error("not a file") if directory or info.kind != "file"

  ok(MachinePath(path: real, root: root))
end

private

## What a query does not match.
NO_MATCH = 3
## A path's length stays under it, so the score is the kind of match first and the length second.
RANK = 100_000

struct Scored
  entry: Entry
  score: Int
end

## Whether neither spelling of a child is denied: the path as listed and its real path.
def visible?(hidden: Fn[String, Bool], child: String, real_child: String) -> Bool
  return false if hidden.call(child)
  return true if real_child == child

  not hidden.call(real_child)
end

def folder?(path: String) -> Bool
  case File.stat(path, STEP_MS)
    ok(info) -> info.kind == "directory"
    error(_) -> false
  end
end

def answer(location: String, entries: List[Entry]) -> Reply
  shown = entries.map { |entry| Wire.encode_fs_entry(entry.path, entry.directory) }
  Reply(status: 200, body: Wire.encode_location_response(location, "[#{shown.join(",")}]"))
end

def no_location(location: String) -> Reply = Reply(status: 404, body: Wire.encode_location_not_found(location))

def missing(requested: String) -> Reply
  shown = requested
  if shown.empty?
    shown = "."
  end

  Reply(status: 404, body: Wire.encode_file_not_found(shown, "Directory not found: #{shown}"))
end

def refused(message: String) -> Reply = Reply(status: 400, body: Wire.encode_query_error(message))

## The folder that `requested` names: absolute, or from `location`, with its `.` and `..` read as text.
def resolved(location: String, requested: String) -> String
  return location if requested.empty?

  named = requested
  if not requested.start_with?("/")
    named = joined(location, requested)
  end

  trimmed = Path.resolve(named).unwrap_or(named)
  return trimmed if trimmed == "/" or not trimmed.end_with?("/")

  trimmed.slice(0, trimmed.length - 1)
end

def joined(dir: String, name: String) -> String
  return "#{dir}#{name}" if dir.end_with?("/")

  "#{dir}/#{name}"
end

## `to` as `path.relative(from, to)` writes it: the folders both share are dropped and each one left of `from` is `..`.
def relative(from: String, to: String) -> String
  start = segments(from)
  target = segments(to)
  shared = 0
  while shared < start.size and shared < target.size and start[shared] == target[shared]
    shared += 1
  end

  ups = start.drop(shared).map { |_| ".." }
  (ups + target.drop(shared)).join("/")
end

def segments(path: String) -> List[String] = path.split("/").select { |part| not part.empty? }

## Folders before files, then by name without regard to case, as OpenCode's locale order does for the common names.
def order_key(path: String) -> String
  rank = "1"
  if path.end_with?("/")
    rank = "0"
  end

  "#{rank}#{path.downcase}\t#{path}"
end

def scored(needle: String, entry: Entry) -> Scored
  Scored(entry: entry, score: tier(needle, entry.path) * RANK + entry.path.length)
end

## 0 for a name that starts with the query, 1 for a path that holds it, 2 for one that holds its letters in order.
def tier(needle: String, path: String) -> Int
  lower = path.downcase
  return 0 if last_segment(lower).start_with?(needle)
  return 1 if lower.include?(needle)
  return 2 if in_order?(needle.chars, lower.chars)

  NO_MATCH
end

def last_segment(path: String) -> String
  parts = segments(path)
  return "" if parts.empty?

  parts[parts.size - 1]
end

def in_order?(needle: List[String], hay: List[String]) -> Bool
  at = 0
  for letter in hay
    break if at >= needle.size

    if letter == needle[at]
      at += 1
    end
  end

  at >= needle.size
end
