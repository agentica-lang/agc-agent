## The files of a session folder for a client's `@` list: breadth first, by name within a folder, without hidden
## files, links, the folders of build output and dependencies, and the paths that `hidden` (a `read_file` deny rule)
## hides. The walk stops at MAX_FILES files, MAX_DIRS folders or `walk_ms`, so a huge tree costs a bounded time; the
## list says when it was cut.
##
## The user's config can name a command that lists the files instead (`listed`). It only proposes paths: those the walk
## would never show go, whatever the command printed.

import Protocol from "pkg/protocol/protocol"
import Shell from "../tools/shell"

MAX_FILES = 5000
MAX_DIRS = 2000
WALK_MS = 2000
## The longest one read of the disk may take.
STEP_MS = 500
SKIPPED_DIRS = ["node_modules", "deps", "target", "dist", "build", "__pycache__"]
## Folders that are not files on a disk: a walk from `/` does not go in.
SYSTEM_DIRS = ["/proc", "/sys", "/dev"]
TIMEOUT = "io.timeout"
COMMAND_MS = 2000
## The most lines and bytes of the command's output that are read; the rest is cut.
MAX_LINES = 20_000
MAX_BYTES = 1_048_576
## How long the leader of the command's group waits to be killed, longer than any read of the output.
LEADER_S = 30

## What a walk found under a folder, relative to it: its files and its folders (not the folder itself).
struct Tree
  files: List[String]
  dirs: List[String]
  truncated: Bool
end

## The paths of the files under `root`, relative to it.
def files(root: String, hidden: Optional[Fn[String, Bool]], walk_ms: Int = WALK_MS) -> Protocol.FileList
  found = tree(root, hidden, true, walk_ms)
  Protocol.FileList(files: found.files, truncated: found.truncated)
end

## The walk of `files`, with the folders it went into. `with_files` false lists no files, so only the folders and the
## time bound them.
def tree(root: String, hidden: Optional[Fn[String, Bool]], with_files: Bool, walk_ms: Int = WALK_MS) -> Tree
  deadline = Time.monotonic_ms + walk_ms
  found: List[String] = []
  dirs = [""]
  at = 0
  cut = false
  while at < dirs.size
    if found.size >= MAX_FILES or Time.monotonic_ms >= deadline
      return Tree(files: found, dirs: dirs.drop(1), truncated: true)
    end

    dir = dirs[at]
    at += 1
    names: List[String] = []
    case Dir.list(under(root, dir), STEP_MS)
      ok(listed) -> names = listed
      error(e) -> cut = cut or e.kind == TIMEOUT
    end

    for name in names
      if found.size >= MAX_FILES or Time.monotonic_ms >= deadline
        return Tree(files: found, dirs: dirs.drop(1), truncated: true)
      end

      next if name.start_with?(".") or SKIPPED_DIRS.include?(name)

      path = under(dir, name)
      next if hides?(hidden, path) or SYSTEM_DIRS.include?(under(root, path))

      case File.lstat(under(root, path), STEP_MS)
        ok(info) if info.kind == "directory" and dirs.size < MAX_DIRS -> dirs = dirs.push(path)
        ok(info) if info.kind == "directory" -> cut = true
        ok(info) if info.kind == "file" and with_files -> found = found.push(path)
        error(e) -> cut = cut or e.kind == TIMEOUT
        _ -> nil
      end
    end
  end

  Tree(files: found, dirs: dirs.drop(1), truncated: cut)
end

## The files of `command` (a program and its arguments, from the user's config) when it is not empty, else of the walk.
## The command runs in `root` as the bash tool runs a command: in its own process group, with a clean environment and
## no input; its standard error is dropped. Its output is read for `command_ms` at most, up to MAX_LINES lines and
## MAX_BYTES bytes, and a path stays only when it is a regular file inside `root`, reached through no link, with a
## printable name that `hidden` hides no part of. Whatever the command started is killed at the end. A command that
## fails or runs out of time gives the walk, with a note that says why.
def listed(
  root: String,
  hidden: Optional[Fn[String, Bool]],
  command: List[String],
  env: Fn[String, Result[String]],
  command_ms: Int = COMMAND_MS,
) -> Protocol.FileList
  return files(root, hidden) if command.empty?

  case proposed(root, command, env, command_ms)
    ok(output) -> kept(root, hidden, output)
    error(e) ->
      files(root, hidden).with(note: "files.command failed, so the built-in walk listed the files: #{e.message}")
  end
end

## A control character (C0, C1) or a bidi control becomes a space, as `Client.printable` does.
def printable(c: String) -> String
  return " " if Protocol.control?(c.code)

  c
end

private

struct Output
  lines: List[String]
  cut: Bool
end

def proposed(root: String, command: List[String], env: Fn[String, Result[String]], command_ms: Int) -> Result[Output]
  # Not captured: a full pipe holds the command until the lines are read, so a long list is cut, not lost.
  options = Process.Options(chdir: root, pgroup: true, timeout_ms: command_ms + STEP_MS, err: "/dev/null")
  # The leader `sh` runs the command, says how it ended after a token the command cannot know, and stays alive until
  # its group is killed: the group's number is never another's when the kill comes.
  token = "finn-#{Random.int(0, 999_999_999)}-#{Random.int(0, 999_999_999)}"
  wrapper = "t=$1; shift; \"$@\" & wait $!; echo \"$t:$?\"; exec sleep #{LEADER_S} >/dev/null"
  words = ["-i", "--"] + Shell.environment(env) + ["sh", "-c", wrapper, "sh", token] + command
  process = try Process.spawn("/usr/bin/env", words, options)
  _ = Process.close_stdin(process, STEP_MS)
  result = read_output(process, token, Time.monotonic_ms + command_ms)
  _ = Process.signal_group(process, System.Signal.Kill)
  Process.close(process)
  result
end

def read_output(process: Process, token: String, deadline: Int) -> Result[Output]
  lines: List[String] = []
  bytes = 0
  while lines.size < MAX_LINES and bytes < MAX_BYTES
    left = deadline - Time.monotonic_ms
    return error("it did not end in time") if left <= 0

    case Process.poll_line(process, left)
      ok(line) if line.start_with?("#{token}:") ->
        return ended(lines, line.slice(token.length + 1, line.length - token.length - 1))
      ok(line) ->
        lines = lines.push(line)
        bytes += line.bytesize + 1
      # A line that is not UTF-8 names no file the list can show.
      error(e) if e.kind == "text.encoding" -> lines = lines.push("")
      error(e) if e.kind == "process.timeout" -> return error("it did not end in time")
      error(e) -> return error(e.message)
    end
  end

  ok(Output(lines: lines, cut: true))
end

def ended(lines: List[String], code: String) -> Result[Output]
  return error("exit code #{code}") if code != "0"

  ok(Output(lines: lines, cut: false))
end

def kept(root: String, hidden: Optional[Fn[String, Bool]], output: Output) -> Protocol.FileList
  deadline = Time.monotonic_ms + WALK_MS
  real_root = Path.real(root).unwrap_or(root)
  found: List[String] = []
  seen: Map[String, Bool] = {}
  for line in output.lines
    return Protocol.FileList(files: found, truncated: true) if found.size >= MAX_FILES or Time.monotonic_ms >= deadline

    path = relative(line)
    next if seen.has_key?(path)

    seen = seen.put(path, true)
    if allowed?(real_root, hidden, path)
      found = found.push(path)
    end
  end

  Protocol.FileList(files: found, truncated: output.cut)
end

def relative(line: String) -> String
  path = line
  if path.end_with?("\r")
    path = path.slice(0, path.length - 1)
  end

  while path.start_with?("./")
    path = path.slice(2, path.length - 2)
  end

  path
end

def allowed?(real_root: String, hidden: Optional[Fn[String, Bool]], path: String) -> Bool
  parts = path.split("/")
  return false if path == "" or path.start_with?("/") or parts.any? { |p| p == "" or p == "." or p == ".." }
  return false if path.split("").any? { |c| printable(c) != c }

  prefix = ""
  for part in parts
    prefix = under(prefix, part)
    return false if hides?(hidden, prefix)
  end

  inside = under(real_root, path)
  case Path.real(inside)
    ok(real) if real == inside -> nil
    _ -> return false
  end

  case File.stat(inside, STEP_MS)
    ok(info) -> info.kind == "file"
    error(_) -> false
  end
end

def hides?(hidden: Optional[Fn[String, Bool]], path: String) -> Bool
  case hidden
    some(rule) -> rule.call(path)
    none -> false
  end
end

def under(root: String, path: String) -> String
  return path if root == ""
  return root if path == ""
  return "#{root}#{path}" if root.end_with?("/")

  "#{root}/#{path}"
end
