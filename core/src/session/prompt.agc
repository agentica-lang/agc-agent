## The system prompt of a new session: the agent's instructions and the project's `AGENTS.md`; the extensions add to
## it (the catalog of the skills).

import Sandbox from "../tools/sandbox"

MAX_INSTRUCTIONS_BYTES = 65_536
MAX_READ_BYTES = 1_048_576
SYSTEM_PROMPT = <<~TEXT
  You are a coding agent. You work in the session folder with the tools you have: read before you change a file, keep
  changes small, and say briefly what you did. To read, use read_file, glob and grep rather than bash.
  To show the user an image file, write it in your answer as a Markdown image, ![what it is](docs/shot.png), with its
  path from the session folder or its absolute path, and %20 for each space.

  When you have the agent tool and the user asks you to delegate, or to have a different agent or model do something,
  use agent (and agent_send for follow-ups), never an external agent program run through bash. Pick the profile of its
  roster that runs the provider and model the user asked for; when none does, or the child fails to start or to log
  in, say so and ask before you use a different model. When the user names a skill for the subagent, say in its task
  to load that skill first. Subagents run in the background: agent answers with their ids at once and each answer
  comes later as a message of its own, so do not wait or poll for it.
TEXT

def system_prompt(root: String) -> String
  case project_instructions(root)
    ok(text) -> "#{SYSTEM_PROMPT}\n# AGENTS.md of the session folder\n\n#{text}"
    error(_) -> SYSTEM_PROMPT
  end
end

def project_instructions(root: String) -> Result[String]
  path = try Sandbox.resolve(root, "AGENTS.md")
  info = try File.stat(path)
  return error("not a regular file") if info.kind != "file"
  return error("larger than #{MAX_READ_BYTES} bytes") if info.size_bytes > MAX_READ_BYTES

  text = try File.read_text(path)
  return ok(text) if text.bytesize <= MAX_INSTRUCTIONS_BYTES

  kept = text.slice(0, MAX_INSTRUCTIONS_BYTES)
  if kept.bytesize > MAX_INSTRUCTIONS_BYTES
    kept = text.slice(0, MAX_INSTRUCTIONS_BYTES / 4)
  end

  ok("#{kept}\n[AGENTS.md cut: it has #{info.size_bytes} bytes]")
end
