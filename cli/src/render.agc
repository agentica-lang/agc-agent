## What the client prints, as text: the events, the approval prompt and the history. Pure.

import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"

ESC = 27
ANSWER_HINT = "allow? y = yes, n = no, a = yes for the session"

## What the output line holds: nothing, or the text or the thinking that streams in pieces.
enum Flow
  Idle
  Text
  Thinking
end

## One piece of output. A `Flow.Idle` piece is whole lines; the other flows stream and stay open until a newline.
struct Out
  text: String
  flow: Flow
  closed: Bool
end

struct Style
  thinking: Bool
  color: Bool
end

## What `put` gives: the text to print, and the flow the output is in after it.
struct Written
  text: String
  flow: Flow
end

def line(text: String) -> Out = Out(text: "#{text}\n", flow: Flow.Idle, closed: true)

## The piece an event prints; none for one that shows nothing (the thinking without `--thinking`, and the events the
## client handles itself).
def event(event: Protocol.Event, style: Style) -> Optional[Out]
  case event
    Protocol.Event.TextDelta(delta) -> some(streamed(delta.text, Flow.Text, delta.text))
    Protocol.Event.ThinkingDelta(delta) -> thinking(delta.text, style)
    Protocol.Event.ToolStarted(tool) -> some(line(started(tool)))
    Protocol.Event.ToolFinished(tool) -> some(line(finished(tool)))
    Protocol.Event.ApprovalResolved(resolved) -> some(line(resolution(resolved)))
    Protocol.Event.Usage(usage) -> some(line(counts(usage)))
    Protocol.Event.TurnFinished(done) -> some(line(turn_finished(done)))
    Protocol.Event.Error(failure) -> some(line("[error] #{failure.kind}: #{failure.message}"))
    Protocol.Event.TurnStarted(started) -> woken(started)
    Protocol.Event.ApprovalRequested(_) -> none
    Protocol.Event.QuestionAsked(_) -> none
    Protocol.Event.QuestionResolved(_) -> none
    Protocol.Event.Resync -> none
    Protocol.Event.MessageQueued(queued) -> some(line(queued_line(queued)))
    Protocol.Event.MessageDelivered(delivered) ->
      some(line("[delivered] #{Client.printable(Protocol.shown_text(delivered.text, delivered.images))}"))
    Protocol.Event.ShellStarted(started) -> some(line(shell_started(started)))
    Protocol.Event.ShellFinished(finished) -> some(line(shell_finished(finished)))
    Protocol.Event.Todos(list) -> some(line(todos(list.todos)))
    Protocol.Event.CompactionFinished(_) -> some(line("[compacted] the history folds to a summary"))
  end
end

## A turn a wake starts reads as who answered; any other turn prints nothing.
def woken(started: Protocol.TurnStarted) -> Optional[Out]
  case started.source
    some(source) -> some(line("[#{Client.wake_note(source)}]"))
    none -> none
  end
end

def prompt(request: Protocol.ApprovalRequested) -> Out
  head = "[approval #{request.approval_id}]#{child_of(request.session)} #{request.tool}: #{request.preview}"
  line("#{head}\n#{indented(request.detail)}#{ANSWER_HINT}")
end

## The decision a line of the terminal answers, if it is one.
def answer(text: String) -> Optional[Protocol.Decision]
  case text.strip.downcase
    "y", "yes" -> some(Protocol.Decision.Allow)
    "n", "no" -> some(Protocol.Decision.Deny)
    "a", "always" -> some(Protocol.Decision.AllowSession)
    _ -> none
  end
end

## The question `index` of the ones asked together, with its options numbered.
def question(asked: List[Protocol.Question], index: Int) -> Out
  one = asked[index]
  place = ""
  if asked.size > 1
    place = " #{index + 1}/#{asked.size}"
  end

  lines = ["[question#{place}] #{Client.printable(one.header)}: #{Client.printable(one.question)}"]
  for i in 0...one.options.size
    about = Client.printable(one.options[i].description)
    if not about.empty?
      about = " — #{about}"
    end

    lines = lines.push("  #{i + 1}. #{Client.printable(one.options[i].label)}#{about}")
  end

  line(lines.push(question_hint(one)).join("\n"))
end

def question_hint(question: Protocol.Question) -> String
  return "type the answer (/stop to stop)" if question.options.empty?
  return "answer? numbers such as 1,3, or your own text (/stop to stop)" if question.multiple

  "answer? a number, or your own text (/stop to stop)"
end

## The answer that a line of the terminal gives: the options that its numbers name, else the line itself.
def answer_to(question: Protocol.Question, text: String) -> List[String]
  numbers = text.split(",").map { |part| part.strip.to_i.unwrap_or(0) }
  named = numbers.all? { |n| n >= 1 and n <= question.options.size }
  return [text] if not named or (numbers.size > 1 and not question.multiple)

  numbers.uniq.map { |n| question.options[n - 1].label }
end

def history(messages: List[Protocol.Message], style: Style) -> String
  lines: List[String] = []
  for message in messages
    lines = lines + history_lines(message, style)
  end

  lines.join("\n")
end

## A message of the history as it was printed live: a tool call with its end, how a turn ended, the thinking when it is
## shown.
def history_lines(message: Protocol.Message, style: Style) -> List[String]
  if message.thinking
    return [] if not style.thinking

    return ["thinking: #{dimmed(message.text, style)}"]
  end

  case message.tool
    some(tool) ->
      ended = message.done.map { |d| [finished_line(d)] }.unwrap_or([])
      lines = ["[tool]#{child_of(tool.session)} #{tool.name} #{tool.summary}"] + ended
      # A child's calls read as a group under their `agent` call, as they do live.
      return lines.map { |line| "  #{line}" } if tool.session.some?

      return lines
    none -> nil
  end

  case message.stop
    some(done) -> return [turn_finished(done)]
    none -> nil
  end

  ["#{Protocol.role_name(message.role)}: #{Protocol.shown_text(message.text, message.images)}"]
end

## The text to print for `out` when the output is in `flow`: a newline first when the line is open with another flow.
def put(flow: Flow, out: Out) -> Written
  text = out.text
  if flow != Flow.Idle and flow != out.flow
    text = "\n#{text}"
  end

  return Written(text: text, flow: Flow.Idle) if out.closed

  Written(text: text, flow: out.flow)
end

## The model's todo list, one item a line.
def todos(list: List[Protocol.Todo]) -> String
  return "[todos] none" if list.empty?

  (["[todos]"] + Client.todo_lines(list).map { |item| "  #{item}" }).join("\n")
end

private

# What the call would write, one indented line at a time, so the user sees what they approve.
def indented(detail: String) -> String
  return "" if detail == ""

  lines = detail.split("\n").map { |text| "  #{text}\n" }
  lines.join("")
end

def streamed(text: String, flow: Flow, shown: String) -> Out
  Out(text: shown, flow: flow, closed: text.end_with?("\n"))
end

def thinking(text: String, style: Style) -> Optional[Out]
  return none if not style.thinking

  some(streamed(text, Flow.Thinking, dimmed(text, style)))
end

def dimmed(text: String, style: Style) -> String
  return text if not style.color

  esc = String.from_code(ESC)
  "#{esc}[2m#{text}#{esc}[0m"
end

def started(tool: Protocol.ToolStarted) -> String
  case tool.session
    some(id) -> "  [tool] [#{Client.child_label(id)}] #{tool.name} #{tool.summary}"
    none -> "[tool] #{tool.name} #{tool.summary}"
  end
end

def finished(tool: Protocol.ToolFinished) -> String
  line = finished_line(tool)
  return "  #{line}" if tool.session.some?

  line
end

def finished_line(tool: Protocol.ToolFinished) -> String
  state = "ok"
  if not tool.ok
    state = "failed"
  end

  "[tool #{state}]#{child_of(tool.session)} #{tool.summary} (#{tool.duration_ms} ms)"
end

## A queued message as the client prints it: a wake reads as who answered, never as typed text; a parked wake (an
## empty `turn_id`, waiting for the next user message) reads as parked.
def queued_line(queued: Protocol.MessageQueued) -> String
  case queued.source
    some(source) ->
      return "[parked #{Client.wake_note(source)}]" if queued.turn_id == ""

      "[queued #{Client.wake_note(source)}]"
    none -> "[queued] #{Client.printable(Protocol.shown_text(queued.text, queued.images))}"
  end
end

## " [child s2]" for a call of a child session, else "", so lines without one read as before.
def child_of(session: Optional[String]) -> String
  case session
    some(id) -> " [#{Client.child_label(id)}]"
    none -> ""
  end
end

def shell_started(started: Protocol.ShellStarted) -> String
  return "[shell] #{Client.printable(started.command)}" if started.context

  "[shell] #{Client.printable(started.command)} (not for the model)"
end

# The output one printable line at a time, then whether it worked.
def shell_finished(finished: Protocol.ShellFinished) -> String
  lines = finished.output.split("\n").map { |text| Client.printable(text) }
  if lines.size > 0 and lines.last == ""
    lines = lines.take(lines.size - 1)
  end

  state = "ok"
  if not finished.ok
    state = "failed"
  end

  if not finished.context
    state = "#{state}, not for the model"
  end

  lines.push("[shell #{state}] (#{finished.duration_ms} ms)").join("\n")
end

def resolution(resolved: Protocol.ApprovalResolved) -> String
  decision = Protocol.decision_name(resolved.decision)
  "[approval #{resolved.approval_id}] #{decision} (#{Protocol.source_name(resolved.source)})"
end

def counts(usage: Protocol.Usage) -> String
  text = (
    "[usage] input #{usage.input}, output (session) #{usage.output}, cache read #{usage.cache_read}, " +
    "cache write #{usage.cache_write}, context #{usage.context}"
  )

  "#{text}#{child_of(usage.session)}"
end

def turn_finished(done: Protocol.TurnFinished) -> String
  note = Client.stop_note(done)
  return "[turn finished] #{Protocol.stop_reason_name(done.stop_reason)}" if note.empty?

  "[turn finished] #{Protocol.stop_reason_name(done.stop_reason)}: #{note}"
end
