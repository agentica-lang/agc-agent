## What a tool is, and what it needs to run.

import Protocol from "pkg/protocol/protocol"

MAX_OUTPUT_CHARS = 30000
## The kind of the error of a call that an extension stopped (`Before`).
BLOCKED = "tool.blocked"

## Whether a call runs, waits for an answer or is refused: the answer of the approval extension.
enum Verdict
  Allow
  Ask
  Deny
end

## Where a managed Git worktree of a child starts: the commit `base_ref` names (the parent's own commit when none).
struct Worktree
  base_ref: Optional[String] = none
end

## A child session: its provider and model (the parent's provider, and its model there, when none), its profile
## (the parent's, when none), and where it works: the parent's folder, `cwd` when given, or a managed Git worktree
## (`worktree`, never both). A worktree isolates the Git changes, not the operating system access. With `retain`,
## the child is a retained subagent: its conversation is kept on disk under the parent's id, so it stays
## discoverable after a server restart (`agent_list`) and resumes with its prior context (`agent_send`); without
## it the child lives in memory, open for follow-up until it is deleted or its parent goes.
struct NewChild
  provider: Optional[String] = none
  model: Optional[String] = none
  profile: Optional[String] = none
  cwd: Optional[String] = none
  worktree: Optional[Worktree] = none
  ## Keep the child's conversation on disk as a retained subagent of its parent (listed by `agent_list`, resumed
  ## by `agent_send`, removed by `agent_delete` or with its parent); without it the child lives in memory.
  retain: Optional[Bool] = none
end

## What an extension tool may do with its session and the sessions it started (its children), as the server's routes
## do: start a child (a child cannot), send a message to a child or to the session itself, stop only a child's
## turn, delete only a child, read the session or a child and watch the session or a child. `stop` and `delete`
## refuse the session itself (`session.not_found`), as they do any other session. A child's ceiling is the parent's
## effective profile when the child starts (a `PATCH` before then counts); it is a snapshot, so a later change of
## the parent leaves the child's tools alone. Ids of other sessions are refused (`session.not_found`).
struct Host
  create: Fn[NewChild, Result[String]]
  send: Fn[String, String, Result[Protocol.MessageAccepted]]
  ## Queues a message into the running turn of a child (id, text, the turn expected), as `send` does, and never starts
  ## one: an empty `turn_id` when the expected turn no longer runs, and then nothing was sent. None takes every child
  ## as idle.
  steer: Optional[Fn[String, String, String, Result[Protocol.MessageAccepted]]] = none
  stop: Fn[String, Result[Bool]]
  ## Stops a child's turn only while it is that turn: `false` when it is over. None stops through `stop`.
  stop_turn: Optional[Fn[String, String, Result[Bool]]] = none
  delete: Fn[String, Result[Void]]
  snapshot: Fn[String, Result[Protocol.Session]]
  watch: Fn[String, List[String], Fn[Seen, Void], Result[Void]]
  ## The ids of the session's retained subagents, oldest first; other sessions have none to list.
  retained: Fn[Result[List[String]]]
  ## Wakes the session itself (or its parent) with `source` kept, as `send` to those ids does; none falls back to
  ## `send`, which wakes with `extension` or `child:ID`.
  wake: Optional[Fn[String, String, String, Result[Protocol.MessageAccepted]]] = none
  ## Wakes the session itself with the answer of its child (own id, child id, the answered turn, text): as `wake`
  ## with `child:ID`, and it lets a child that detached work keeps go. None falls back to `wake`.
  answer: Optional[Fn[String, String, String, String, Result[Protocol.MessageAccepted]]] = none
end

## A background job to start: the session it belongs to, the command (already as the words `env -i` runs it), the
## folder it runs in, its time limit when the call gave one, and who gets the note (`job id`, text) when it ends.
struct JobStart
  session: String
  command: String
  root: String
  words: List[String]
  timeout_ms: Optional[Int]
  notify: Fn[String, String, Result[Void]]
end

## A background job as the tools read it: `state` is `running`, `exited` or `lost` (the server restarted while it
## ran); `status` tells the exit or why it has none, and `ended_ms` is when it ended.
struct JobInfo
  id: String
  command: String
  state: String
  status: String
  started_ms: Int
  ended_ms: Optional[Int] = none
  ## When a restart found the job lost; a lost job's run time freezes there.
  lost_ms: Optional[Int] = none
end

## A page of a job's output to read: at most `limit` bytes from the byte offset `cursor`, or one whole
## character; `ended` when the job writes no more.
struct PageRead
  cursor: Int
  limit: Int
  ended: Bool
end

## A part of a job's output from a byte offset: `cursor` is the offset after it, and `size` the bytes there are.
struct JobPage
  text: String
  cursor: Int
  size: Int
end

## What a `list` of a session's jobs gives: the most recent ones, and how many there are in total.
struct JobListing
  infos: List[JobInfo]
  ## Older jobs that still need to be counted and reachable for a kill.
  older_running: List[JobInfo]
  total: Int
  ## Every job of the session, oldest first, beyond the recent window above: for a reader that enumerates
  ## (a compat listener), not for the model's list. Empty from a port that does not fill it.
  all: List[JobInfo] = []
end

## The background jobs of the server, by the session each belongs to: start one, list a session's, read a job's
## output (from a byte offset, or its tail), wait for one (the text of its end, or of the wait timing out while it
## keeps running), kill one, forget a session's (killing theirs and removing their output files), and stop them all
## when the server stops.
struct Jobs
  start: Fn[JobStart, Result[String]]
  list: Fn[String, Result[JobListing]]
  output: Fn[String, String, Optional[Int], Result[String]]
  ## One job, also one that a list no longer holds.
  info: Fn[String, String, Result[JobInfo]]
  ## The raw output, for a reader that pages through a whole file.
  page: Fn[String, String, PageRead, Result[JobPage]]
  wait: Fn[String, String, Int, Result[String]]
  kill: Fn[String, String, Result[String]]
  forget: Fn[String, Result[Void]]
  ## Refuses new jobs of these sessions while they are deleted, and takes them again after it.
  close: Fn[List[String], Void]
  reopen: Fn[List[String], Void]
  stop_all: Fn[Void]
end

## An event of a session as an observer sees it: `name` is the event's name and `data` its JSON, as `GET
## /v1/sessions/ID/events` sends them, and `root` is the session folder. Among the names with no SSE event:
## `session_started` (`{"id", "new", "parent"}`: created, or loaded from its file), before any event of the
## session, and `session_ended` (`{"id", "reason"}`: `deleted`, `parent_ended` or `stopping`), alone for a session
## deleted before it was loaded; and `job_changed` (the fields of `Sessions.JobEntry`, and never a `parent`), when a
## background job starts and when it ends. `parent` is the session that started this one. More fields may come.
struct Seen
  project_root: Optional[String] = none
  session: String
  root: String
  name: String
  data: JSON.Value
  parent: Optional[String] = none
end

struct Context
  root: String
  env: Fn[String, Result[String]]
  ## The paths (relative to `root`) that `glob` and `grep` leave out: those an approval rule hides.
  hidden: Optional[Fn[String, Bool]] = none
  ## The tools after the base ones (MCP), and those that come later (MCP servers still listing at the start), given
  ## the session folder: the project servers belong to it.
  tools: List[Tool] = []
  late: Optional[Fn[String, List[Tool]]] = none
  ## Folders outside `root` that `read_file` reads too: those of the session's skills.
  read_roots: List[String] = []
  ## A test seam: makes the diff a client shows for a call (the tool and its input) in place of the real one.
  diff: Optional[Fn[String, JSON.Value, String]] = none
  ## What the extensions put around the run of a tool (`Core.wrap_tools`), by the tool's name: never its target or
  ## `asks`, which the approval decides on.
  wrap: Optional[Fn[String, Run, Run]] = none
  ## What the extensions make of the input of a call before anything else sees it (`Core.Event.ToolBefore`).
  before: Optional[Before] = none
  ## The id of the session, none outside one.
  session: Optional[String] = none
  ## The handle of the session for the extension tools; none outside one.
  host: Optional[Host] = none
  ## The background jobs of the server; none outside a server session, where a background `bash` is refused.
  jobs: Optional[Jobs] = none
  ## Attaches the file to the result of the call when it is an image, and gives the text of the result: none for a file
  ## that is no image. No images outside a call of the model itself (a script's, say).
  show_image: Optional[Fn[String, Result[Optional[String]]]] = none
  ## The file tools reach only the session folder; off, any path (the rules of approval still apply).
  confine: Bool = false
end

type Run = Fn[Context, JSON.Value, Result[String]]

## Gets the context, the tool's name and the input of a call, and gives the input it runs on; an error of the kind
## `BLOCKED` when an extension stops it.
type Before = Fn[Context, String, JSON.Value, Result[JSON.Value]]

struct Output
  text: String
  is_error: Bool
end

struct Tool
  name: String
  description: String
  input_schema: JSON.Value
  asks: Bool
  run: Fn[Context, JSON.Value, Result[String]]
  target: Fn[Context, JSON.Value, Result[String]]
end

## A tool of an extension (skills now): the agent runs it with the session's marks, the names the extension noted so
## far, and keeps the mark it answers with.
struct TurnTool
  tool: Tool
  run: Fn[JSON.Value, List[String], TurnOutput]
end

struct TurnOutput
  output: Output
  mark: Optional[String] = none
  ## What the user answered to a call of `question`.
  answers: Optional[List[List[String]]] = none
end

## The input of a call as the record `codec` reads. It is strict: a key the record has not is an error, and so is a
## `null` for a required field or for `path`, so a `null` path is no "default path". A `null` for another optional
## field is the same as leaving it out.
## The background jobs of `ctx`, or why there are none.
def jobs_of(ctx: Context) -> Result[Jobs]
  case ctx.jobs
    some(found) -> ok(found)
    none -> error("background jobs are not available in this session")
  end
end

## `line` without a trailing CR (a line of a CRLF text).
def without_cr(line: String) -> String
  return line.slice(0, line.length - 1) if line.end_with?("\r")

  line
end

## The id of the session `ctx` belongs to, or why it has none.
def session_of(ctx: Context) -> Result[String]
  case ctx.session
    some(found) -> ok(found)
    none -> error("background jobs need a session")
  end
end

def args[T](input: JSON.Value, codec: Codec[T]) -> Result[T]
  case JSON.node(input)
    JSON.Node.Object(fields) ->
      known = codec.members.map { |member| member.name }
      for key in fields.keys
        return error("invalid input: unknown field #{key}") if not known.include?(key)
        return error("invalid input: #{key} is null") if JSON.null?(fields[key]) and not nullable?(codec.members, key)
      end

      decoded(input, codec)
    _ -> error("invalid input: expected a JSON object")
  end
end

def output(result: Result[String], capped: Bool = true) -> Output
  made = case result
    ok(text) -> Output(text: text, is_error: false)
    error(e) -> Output(text: e.message, is_error: true)
  end

  return bounded(made) if capped

  made
end

def bounded(output: Output) -> Output = output.with(text: cap(output.text))

## `ctx` with the tools there are now, so they stay the same for a whole turn.
def snapshot(ctx: Context) -> Context = ctx.with(tools: more_tools(ctx), late: none)

def more_tools(ctx: Context) -> List[Tool]
  case ctx.late
    some(late) -> ctx.tools + late.call(ctx.root)
    none -> ctx.tools
  end
end

private

def nullable?(members: List[StructMember], key: String) -> Bool
  key != "path" and members.any? { |member| member.name == key and member.type.start_with?("Optional") }
end

def decoded[T](input: JSON.Value, codec: Codec[T]) -> Result[T]
  case codec.decode(input)
    ok(value) -> ok(value)
    error(e) -> error("invalid input: #{e.message}")
  end
end

def cap(text: String) -> String
  return text if text.length <= MAX_OUTPUT_CHARS

  shown = text.slice(0, MAX_OUTPUT_CHARS)
  "#{shown}\n[output cut: #{text.length} characters, the first #{MAX_OUTPUT_CHARS} are shown]"
end
