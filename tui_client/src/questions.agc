## The questions of the model that wait and the panel that asks them, one at a time. While it has the keys it takes all
## that a prompt would; when the user was writing a prompt as the questions came, it takes them only after Tab. No key
## answers in the first GUARD_MS after the questions change. Pure.

import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"
import TUI from "pkg/tui/tui"
import Layout from "panel"
import Prompt from "prompt"
import Transcript from "transcript"
import Width from "width"

GUARD_MS = 300
LEAST_OPTIONS = 3

struct Panel
  ## The first one is asked.
  pending: List[Protocol.QuestionAsked] = []
  focused: Bool = false
  ## When the asked one last changed, in monotonic ms.
  shown_at: Int = 0
  ## When the user last went to another question of it: only Enter and Esc, which end one, wait after that.
  moved_at: Int = 0
  guard_ms: Int = GUARD_MS
  ## Whether the panel got its turn on the screen (`appeared`).
  seen: Bool = false
  ## The question on the screen, and what the user gives each one that was shown, in order: at least one while any
  ## waits.
  at: Int = 0
  drafts: List[Draft] = []
  ## The questions whose answer is being sent.
  sending: Optional[String] = none
end

## `row` is the row of the cursor: an option, or after them the user's own answer (`typed`). `marked` are the options
## picked of a question that takes several.
struct Draft
  row: Int = 0
  marked: List[String] = []
  typed: String = ""
  ## The digits that moved the cursor last: they begin the own answer when text follows them, as in "2 servers".
  digits: String = ""
end

## What a key did: the panel after it, and the answer to send for its first questions, if any.
struct Outcome
  panel: Panel
  request: Optional[Protocol.AnswerQuestion] = none
  note: Optional[String] = none
end

def requested(panel: Panel, asked: Protocol.QuestionAsked) -> Panel
  return panel if panel.pending.any? { |p| p.question_id == asked.question_id }

  replaced(panel, panel.pending.push(asked))
end

def resolved(panel: Panel, question_id: String) -> Panel
  replaced(panel, panel.pending.select { |p| p.question_id != question_id })
end

def replaced(panel: Panel, pending: List[Protocol.QuestionAsked]) -> Panel
  before = panel.pending.take(1).map { |p| p.question_id }
  after = pending.take(1).map { |p| p.question_id }
  return panel.with(pending: pending) if after == before

  Panel(pending: pending, guard_ms: panel.guard_ms, drafts: [Draft()])
end

## The panel comes to the screen, for the first time or after what hid it (an approval, a picker). `busy` says that the
## keys are in use elsewhere (a prompt with text, a side panel), which keeps them until Tab; a question that was hidden
## without the keys comes back without them.
def appeared(panel: Panel, busy: Bool, now: Int) -> Panel
  panel.with(focused: not busy and (panel.focused or not panel.seen), shown_at: now, seen: true)
end

## Whether the user is writing an own answer.
def writing?(panel: Panel) -> Bool = panel.focused and not panel.pending.empty? and panel.drafts[panel.at].typed != ""

## Whether the panel takes the key. With the focus it takes those that edit the prompt too, which it hides.
def captures?(panel: Panel, event: TUI.Event) -> Bool
  return false if panel.pending.empty?

  case event
    TUI.Event.Key(TUI.Key.Tab, _) -> true
    TUI.Event.Char(_, _), TUI.Event.Paste(_) -> panel.focused
    TUI.Event.Key(TUI.Key.Ctrl(c), _) -> panel.focused and "adegjkuvw".include?(c)
    TUI.Event.Key(key, _) if panel.focused ->
      [
        TUI.Key.Enter,
        TUI.Key.Escape,
        TUI.Key.Backspace,
        TUI.Key.Delete,
        TUI.Key.Up,
        TUI.Key.Down,
        TUI.Key.Left,
        TUI.Key.Right,
      ].any? { |own| own == key }
    _ -> false
  end
end

## A key that the panel takes.
def pressed(panel: Panel, event: TUI.Event, now: Int) -> Outcome
  still = Outcome(panel: panel)
  return still if now - panel.shown_at < panel.guard_ms or (panel.sending.some? and not tab?(event))

  return still if panel.moved_at > 0 and now - panel.moved_at < panel.guard_ms and ends?(event)

  draft = panel.drafts[panel.at]
  question = shown(panel)
  own = own_row?(draft, question)
  case event
    TUI.Event.Key(TUI.Key.Tab, _) -> Outcome(panel: panel.with(focused: not panel.focused, shown_at: now))
    TUI.Event.Key(TUI.Key.Escape, _) -> sent(panel, Protocol.AnswerQuestion(dismiss: some(true)))
    TUI.Event.Key(TUI.Key.Up, _) -> drafted(panel, draft.with(row: [draft.row - 1, 0].max.unwrap!, digits: ""))
    TUI.Event.Key(TUI.Key.Down, _) ->
      drafted(panel, draft.with(row: [draft.row + 1, question.options.size].min.unwrap!, digits: ""))
    TUI.Event.Key(TUI.Key.Left, _) if panel.at > 0 ->
      Outcome(panel: undigited(panel).with(at: panel.at - 1, moved_at: now))
    TUI.Event.Key(TUI.Key.Enter, mods) if not mods.alt -> entered(undigited(panel), now)
    TUI.Event.Key(TUI.Key.Backspace, _) if own ->
      kept = Prompt.previous_char(draft.typed, draft.typed.length)
      drafted(panel, draft.with(typed: draft.typed.slice(0, kept)))
    TUI.Event.Key(TUI.Key.Backspace, _) -> Outcome(panel: undigited(panel))
    TUI.Event.Key(TUI.Key.Ctrl("w"), _) if own ->
      drafted(panel, draft.with(typed: draft.typed.slice(0, Prompt.word_left(draft.typed, draft.typed.length))))
    TUI.Event.Key(TUI.Key.Ctrl("u"), _) if own -> drafted(panel, draft.with(typed: ""))
    TUI.Event.Paste(text) -> typed(panel, Client.printable(text))
    TUI.Event.Char(_, mods) if mods.alt -> still
    TUI.Event.Char(c, _) if own -> typed(panel, c)
    TUI.Event.Char(" ", _) if question.multiple -> drafted(panel, toggled(draft, question))
    TUI.Event.Char(" ", _) if draft.digits == "" -> still
    TUI.Event.Char(c, _) -> numbered(panel, c)
    _ -> still
  end
end

## The reply to an answer. Another client may have answered first: that is not a failure. An answer that was not sent
## leaves the questions waiting.
def answered(panel: Panel, question_id: String, result: Result[Void]) -> Outcome
  done = panel.with(sending: none)
  case result
    ok(_) -> Outcome(panel: resolved(done, question_id))
    error(e) if e.kind == Protocol.KIND_QUESTION_RESOLVED or e.kind == Protocol.KIND_QUESTION_NOT_FOUND ->
      Outcome(panel: resolved(done, question_id), note: some("the question was already answered"))
    error(e) -> Outcome(panel: done, note: some("error: the answer was not sent: #{e.message}"))
  end
end

## The panel in at most `room` rows: the question, its options around the cursor, and the keys. `escapes` says whether
## Esc is the panel's, and not of a side panel that it closes first.
def rows(panel: Panel, width: Int, room: Int, escapes: Bool) -> List[Layout.Row]
  return [] if panel.pending.empty?

  question = shown(panel)
  count = panel.pending[0].questions.size
  place = ""
  if count > 1
    place = " #{panel.at + 1}/#{count}"
  end

  head = "question#{place} · #{Client.printable(question.header)}: #{Client.printable(question.question)}"
  body = ->(left: Int) { options(panel, question, width, left) }
  # However long the question is, the options around the cursor show.
  least = [question.options.size + 1, LEAST_OPTIONS].min.unwrap!
  Layout.fit(head, keys(panel, question, escapes), body, width, room, least)
end

private

def shown(panel: Panel) -> Protocol.Question = panel.pending[0].questions[panel.at]

def own_row?(draft: Draft, question: Protocol.Question) -> Bool = draft.row == question.options.size

def drafted(panel: Panel, draft: Draft) -> Outcome
  Outcome(panel: panel.with(drafts: panel.drafts.take(panel.at).push(draft) + panel.drafts.drop(panel.at + 1)))
end

# A digit goes to the row of that number, or of the number that it makes with the digits before ("12"); any other text
# is an answer.
def numbered(panel: Panel, c: String) -> Outcome
  draft = panel.drafts[panel.at]
  own = shown(panel).options.size + 1
  digits = "#{draft.digits}#{c}"
  number = digits.to_i.unwrap_or(0)
  if number < 1 or number > own
    number = c.to_i.unwrap_or(0)
  end

  return typed(panel, c) if number < 1 or number > own or (number == own and own < 10 and draft.digits != "")

  # The number of the own answer only goes there.
  if number == own
    digits = ""
  end

  drafted(panel, draft.with(row: number - 1, digits: digits))
end

def undigited(panel: Panel) -> Panel = drafted(panel, panel.drafts[panel.at].with(digits: "")).panel

# Text goes to the user's own answer from any row, so Enter after it never picks an option.
def typed(panel: Panel, text: String) -> Outcome
  draft = panel.drafts[panel.at]
  drafted(panel, draft.with(row: shown(panel).options.size, typed: "#{draft.typed}#{draft.digits}#{text}", digits: ""))
end

def ends?(event: TUI.Event) -> Bool
  case event
    TUI.Event.Key(TUI.Key.Enter, _), TUI.Event.Key(TUI.Key.Escape, _) -> true
    _ -> false
  end
end

def tab?(event: TUI.Event) -> Bool
  case event
    TUI.Event.Key(TUI.Key.Tab, _) -> true
    _ -> false
  end
end

def toggled(draft: Draft, question: Protocol.Question) -> Draft
  label = question.options[draft.row].label
  return draft.with(marked: draft.marked.select { |one| one != label }, digits: "") if draft.marked.include?(label)

  draft.with(marked: draft.marked.push(label), digits: "")
end

# Enter takes the answer and goes on to the next question, or sends them all. An own answer with no text does nothing.
def entered(panel: Panel, now: Int) -> Outcome
  asked = panel.pending[0].questions
  return Outcome(panel: panel) if given(panel.drafts[panel.at], shown(panel)).empty?

  if panel.at + 1 < asked.size
    next_one = panel.with(at: panel.at + 1, moved_at: now)
    return Outcome(panel: next_one) if next_one.at < panel.drafts.size

    return Outcome(panel: next_one.with(drafts: panel.drafts.push(Draft())))
  end

  answers = (0...asked.size).to_a.map { |i| given(panel.drafts[i], asked[i]) }
  sent(panel, Protocol.AnswerQuestion(answers: some(answers)))
end

# The options marked (in the order of the question) and the own answer; with none of them, the option of the cursor.
def given(draft: Draft, question: Protocol.Question) -> List[String]
  own: List[String] = []
  if not draft.typed.strip.empty?
    own = [draft.typed.strip]
  end

  if question.multiple
    marked = question.options.map { |option| option.label }.select { |label| draft.marked.include?(label) } + own
    return marked if not marked.empty?
  end

  return own if own_row?(draft, question)

  [question.options[draft.row].label]
end

def sent(panel: Panel, request: Protocol.AnswerQuestion) -> Outcome
  Outcome(panel: panel.with(sending: some(panel.pending[0].question_id)), request: some(request))
end

def options(panel: Panel, question: Protocol.Question, width: Int, room: Int) -> List[Layout.Row]
  draft = panel.drafts[panel.at]
  all: List[Layout.Row] = []
  first = 0
  last = 0
  for i in 0..question.options.size
    if i == draft.row
      first = all.size
    end

    all = all + option_rows(draft, question, i, width)
    if i == draft.row
      last = all.size - 1
    end
  end

  # The rows of the option under the cursor are among the ones shown, its first row before the others.
  top = [[last - room + 1, 0].max.unwrap!, first].min.unwrap!
  all.drop(top).take([room, 0].max.unwrap!)
end

def option_rows(draft: Draft, question: Protocol.Question, index: Int, width: Int) -> List[Layout.Row]
  text = "Your own answer: #{Client.printable(draft.typed)}"
  mark = ""
  if index < question.options.size
    option = question.options[index]
    text = Client.printable(option.label)
    if not option.description.empty?
      text = "#{text} — #{Client.printable(option.description)}"
    end

    if question.multiple
      mark = box(draft.marked.include?(option.label))
    end
  elsif question.multiple
    mark = box(not draft.typed.strip.empty?)
  end

  look = Layout.Look.Plain
  if index == draft.row
    look = Layout.Look.Selected
    if index == question.options.size
      text = "#{text}▏"
    end
  end

  lead = " #{index + 1}. #{mark}"
  wrapped = Transcript.wrap(text, width - lead.length)
  (0...wrapped.size).to_a.map do |i|
    before = " " * lead.length
    if i == 0
      before = lead
    end

    Layout.Row(text: Width.cut("#{before}#{wrapped[i]}", width)[0], look: look)
  end
end

def box(marked: Bool) -> String
  return "[x] " if marked

  "[ ] "
end

def keys(panel: Panel, question: Protocol.Question, escapes: Bool) -> List[Layout.Key]
  return [Layout.Key(label: "sending the answer…")] if panel.sending.some?

  held = TUI.Mods()
  tab = some(TUI.Event.Key(TUI.Key.Tab, held))
  return [Layout.Key(label: "Tab to answer", event: tab)] if not panel.focused

  enter = "Enter send"
  if panel.at + 1 < panel.pending[0].questions.size
    enter = "Enter next"
  end

  labels = [Layout.Key(label: enter, event: some(TUI.Event.Key(TUI.Key.Enter, held))), Layout.Key(label: "↑↓ move")]
  if question.multiple
    labels = labels.push(Layout.Key(label: "Space mark"))
  end

  if panel.at > 0
    labels = labels.push(Layout.Key(label: "← back", event: some(TUI.Event.Key(TUI.Key.Left, held))))
  end

  if escapes
    labels = labels.push(Layout.Key(label: "Esc dismiss and stop"))
  end

  labels + [Layout.Key(label: "Tab back to the prompt", event: tab)]
end
