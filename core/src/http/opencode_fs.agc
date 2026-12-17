## The folder routes of the OpenCode compat app: `GET /api/fs/list` (the children of a folder, anywhere the server can
## read) and `GET /api/fs/find` (the folders or files under the location that a query names). Names only, never the
## contents of a file. The paths of the answers are relative to the location, so a folder outside it starts with `..`,
## and a folder ends with `/`, as OpenCode writes them. What a deny rule of `read_file` hides is hidden here too, and a
## link is neither listed nor followed.

import Sessions from "../session/session"
import Wire from "opencode_wire"

## The most entries one list answers: the first of a bigger folder, by name.
MAX_ENTRIES = 5000
## The longest a list reads the entries of a folder.
LIST_MS = 2000
## The longest one read of the disk may take.
STEP_MS = 500
DEFAULT_LIMIT = 50

## A status and a body, since the refusals are bodies too.
struct Reply
  status: Int
  body: String
end

## The direct children of `requested` (a path, absolute or relative to `location`; empty is the location itself):
## folders first, then files, each by name.
def list(sessions: Sessions.Sessions, location: String, requested: String) -> Result[Reply]
  return ok(no_location(location)) if not folder?(location)

  directory = resolved(location, requested)
  listed = Dir.list(directory, LIST_MS)
  return ok(missing(requested)) if not listed.ok?

  hidden = try Sessions.hiding(sessions, location)
  deadline = Time.monotonic_ms + LIST_MS
  entries: List[String] = []
  for name in listed.unwrap!.take(MAX_ENTRIES)
    break if Time.monotonic_ms >= deadline

    child = joined(directory, name)
    case File.lstat(child, STEP_MS)
      ok(info) if info.kind == "directory" and not hidden.call(child) ->
        entries = entries.push("#{relative(location, child)}/")

      ok(info) if info.kind == "file" and not hidden.call(child) -> entries = entries.push(relative(location, child))
      _ -> nil
    end
  end

  ok(answer(location, entries.sort_by { |path| order_key(path) }))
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
  paths: List[String] = []
  if kind != "directory"
    paths = paths + walked.files
  end

  if kind != "file"
    paths = paths + walked.dirs.map { |dir| "#{dir}/" }
  end

  found = paths.sort.map { |path| scored(needle, path) }.select { |hit| hit.score < NO_MATCH * RANK }
  ok(answer(location, found.sort_by { |hit| hit.score }.take(wanted).map { |hit| hit.path }))
end

private

## What a query does not match.
NO_MATCH = 3
## A path's length stays under it, so the score is the kind of match first and the length second.
RANK = 100_000

struct Scored
  path: String
  score: Int
end

def folder?(path: String) -> Bool
  case File.stat(path, STEP_MS)
    ok(info) -> info.kind == "directory"
    error(_) -> false
  end
end

def answer(location: String, entries: List[String]) -> Reply
  shown = entries.map { |path| Wire.encode_fs_entry(path, path.end_with?("/")) }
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

def scored(needle: String, path: String) -> Scored = Scored(path: path, score: tier(needle, path) * RANK + path.length)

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
