## The bash tool: a command in its own process group, in the session folder, with a clean environment and no input.
##
## Bash is not a security boundary: the command runs as the user of the server and can do what that user can. Three
## limits to know:
## - `env -i` keeps the server's keys out of the command's own environment, not out of reach: the server is the parent
##   of the command, and `/proc/$PPID/environ` of a process of the same user shows the environment it started with.
## - A timeout and a stop kill the process group. A command that leaves it (`setsid`) outlives them.
## - The files a call reaches are checked before they are used, not as they are used: a command that runs in parallel
##   can swap a folder for a link between the check and the use.

import Protocol from "pkg/protocol/protocol"
import Spec from "spec"

DEFAULT_TIMEOUT_MS = 120000
MAX_TIMEOUT_MS = 600000
KEPT_ENV = ["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "TMPDIR", "TZ", "SHELL"]
DEFAULT_PATH = "/usr/local/bin:/usr/bin:/bin"

struct BashArgs
  command: String
  timeout_ms: Optional[Int]
  ## Run in the background as a job (see `jobs.agc`): no time limit unless `timeout_ms` is given.
  background: Optional[Bool] = none
end

def bash(ctx: Spec.Context, input: JSON.Value) -> Result[String]
  args = try Spec.args(input, BashArgs.codec)
  return start_background(ctx, args) if args.background.unwrap_or(false)

  timeout_ms = args.timeout_ms.unwrap_or(DEFAULT_TIMEOUT_MS)
  return error("timeout_ms must be from 1 to #{MAX_TIMEOUT_MS}") if timeout_ms < 1 or timeout_ms > MAX_TIMEOUT_MS

  options = Process.Options(chdir: ctx.root, pgroup: true, timeout_ms: timeout_ms)
  words = ["-i"] + environment(ctx.env) + ["bash", "-c", args.command]
  process = try Process.spawn_captured("/usr/bin/env", words, options)
  _ = Process.close_stdin(process, 1000)
  result = finish(process, timeout_ms)
  Process.close(process)
  result
end

## A background call: the same command, folder and clean environment as a normal one, run by the jobs of the server
## in its own process group with its output to a file, and no time limit unless the call gives `timeout_ms`. The
## approval of the call already happened, on the same target a normal call has.
def start_background(ctx: Spec.Context, args: BashArgs) -> Result[String]
  for timeout in option_list(args.timeout_ms)
    return error("timeout_ms must be at least 1") if timeout < 1
  end

  jobs = try Spec.jobs_of(ctx)
  session = try Spec.session_of(ctx)

  words = ["-i"] + environment(ctx.env) + ["bash", "-c", args.command]
  id = try jobs.start.call(
    Spec.JobStart(
      session: session,
      command: args.command,
      root: ctx.root,
      words: words,
      timeout_ms: args.timeout_ms,
      notify: ->(job: String, text: String) { note_to(ctx.host, session, job, text) },
    ),
  )

  limit = case args.timeout_ms
    some(ms) -> " with a time limit of #{ms} ms"
    none -> " with no time limit"
  end

  ok(
    "background job #{id} started#{limit}; read it with the job tool (`output`), " +
    "wait for it with `wait`, stop it with `kill`",
  )
end

## Tells the session a job ended: a wake with the job as its source when the host has one (`job:ID`), else a send.
## The answer is the delivery's: an error leaves the job unnotified, for the next startup to tell again.
def note_to(host: Optional[Spec.Host], session: String, id: String, text: String) -> Result[Void]
  for found in option_list(host)
    for wake in option_list(found.wake)
      return sent(wake.call(session, text, "job:#{id}"))
    end

    return sent(found.send.call(session, text))
  end

  error("the session has no host to tell about job #{id}")
end

def sent(result: Result[Protocol.MessageAccepted]) -> Result[Void]
  case result
    ok(_) -> ok()
    error(e) -> error(e.message, kind: e.kind)
  end
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

## `NAME=value` words for `env -i`: only the variables bash needs, so the command's environment has none of the keys of
## the server.
def environment(read: Fn[String, Result[String]]) -> List[String]
  words: List[String] = []
  for name in KEPT_ENV
    case read.call(name)
      ok(value) -> words = words.push("#{name}=#{value}")
      error(_) -> nil
    end
  end

  has_path = words.any? { |word| word.start_with?("PATH=") }
  if has_path
    words
  else
    words.push("PATH=#{DEFAULT_PATH}")
  end
end

private

def finish(process: Process, timeout_ms: Int) -> Result[String]
  case Process.output(process, timeout_ms)
    ok(out) -> report(out, Process.wait(process, 5000))
    error(_) ->
      _ = Process.signal_group(process, System.Signal.Kill)
      partial = Process.read_available(process, 1000).unwrap_or("")
      error("timed out after #{timeout_ms} ms and was killed\n#{partial}")
  end
end

def report(out: Process.Output, exit: Result[Int]) -> Result[String]
  text = "#{out.stdout}#{stderr_part(out.stderr)}#{cut_part(out.truncated)}"
  case exit
    ok(0) -> ok(text)
    ok(code) -> error("exit code #{code}\n#{text}")
    error(e) -> error("the command did not exit: #{e.message}\n#{text}")
  end
end

def stderr_part(stderr: String) -> String
  if stderr == ""
    ""
  else
    "\n[stderr]\n#{stderr}"
  end
end

def cut_part(truncated: Bool) -> String
  if truncated
    "\n[output cut at 1 MiB]"
  else
    ""
  end
end
