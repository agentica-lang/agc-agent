# Where the view of the transcript stays: still while it grows under a view that was scrolled up, following at its end,
# with a button to go back there and Home and End to the two ends. The model stands alone; no terminal.

import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"
import TUI from "pkg/tui/tui"
import App from "../src/app"
import Args from "../src/args"
import Screen from "../src/screen"
import State from "../src/state"
import Transcript from "../src/transcript"
import Views from "../src/views"

BUTTON = "↓ new messages"
SIX_ROWS = "one\ntwo\nthree\nfour\nfive\nsix"

# A scrolled-up view keeps its rows while notes (what a message from the server adds) arrive under it, and `scroll`
# grows by the rows added. At the end the view follows them.
def test_the_view_stays_on_its_rows_while_the_transcript_grows_and_follows_at_the_end() -> Result[Void]
  following = long_session()
  away = App.update(following, key(TUI.Key.PageUp)).model
  try Test.assert(away.scroll > 0, "scrolled up")
  seen = transcript_rows(away)
  grown = away
  for n in 0...5
    grown = App.update(grown, App.Msg.Note("later #{n}")).model
  end

  try Test.eq(transcript_rows(grown), seen)
  try Test.assert(grown.scroll > away.scroll, "the offset grew with the rows")
  at_end = App.update(following, App.Msg.Note("later")).model
  try Test.eq(at_end.scroll, 0)
  Test.eq(transcript_rows(at_end).last, "later")
end

# The button shows while the view is above the end, and a click on it, or End, brings the view back and hides it.
def test_the_button_shows_above_the_end_and_a_click_or_end_follows_again() -> Result[Void]
  following = long_session()
  try Test.assert(not shown(following), "no button at the end")
  away = App.update(following, key(TUI.Key.PageUp)).model
  try Test.assert(shown(away), "button above the end")
  frame = Views.framed(away)
  clicked = App.update(
    away,
    App.Msg.Key(TUI.Event.Mouse(TUI.Mouse.Left, away.width - 2, frame.area - 1, TUI.Mods())),
  ).model

  try Test.eq(clicked.scroll, 0)
  try Test.assert(not shown(clicked), "button hidden after the click")
  ended = App.update(away, key(TUI.Key.End)).model
  try Test.eq(ended.scroll, 0)
  try Test.assert(not shown(ended), "button hidden after End")
  try Test.eq(App.update(ended, App.Msg.Note("later")).model.scroll, 0)
  # A click on the text, left of the button, does not jump.
  Test.assert(
    App.update(away, App.Msg.Key(TUI.Event.Mouse(TUI.Mouse.Left, 0, frame.area - 1, TUI.Mods()))).model.scroll > 0,
    "text click",
  )
end

# Home goes to the first row, End to the last; with text in the prompt they move its cursor instead.
def test_home_goes_to_the_top_and_end_to_the_bottom_only_on_an_empty_prompt() -> Result[Void]
  following = long_session()
  top = App.update(following, key(TUI.Key.Home)).model
  try Test.assert(transcript_rows(top).first.include?("message 0"), "#{transcript_rows(top)}")
  try Test.assert(shown(top), "button at the top")
  try Test.eq(App.update(top, App.Msg.Note("later")).model.scroll, top.scroll + 2)
  typed = following.with(prompt: "abc", cursor: 1)
  try Test.eq(App.update(typed, key(TUI.Key.Home)).model.scroll, 0)
  try Test.eq(App.update(typed, key(TUI.Key.End)).model.cursor, 3)
  away = App.update(typed, key(TUI.Key.PageUp)).model
  Test.assert(App.update(away, key(TUI.Key.End)).model.scroll > 0, "End moves the cursor, not the view")
end

# The view cannot go above the first row or below the end: a short transcript never leaves its end, and rows
# scrolled past the first one need no wheel turns to come back.
def test_the_view_stays_between_the_first_row_and_the_end() -> Result[Void]
  short = long_session(1)
  try Test.eq(App.update(short, key(TUI.Key.PageUp)).model.scroll, 0)
  long = long_session()
  top = App.update(long, key(TUI.Key.Home)).model
  try Test.eq(App.update(top, key(TUI.Key.PageUp)).model.scroll, top.scroll)
  Test.eq(App.update(App.update(long, key(TUI.Key.PageDown)).model, key(TUI.Key.PageDown)).model.scroll, 0)
end

# The text the model streams grows the last entry, below the view: the view keeps its rows and `scroll` grows.
def test_a_streamed_answer_grows_under_a_view_that_stayed() -> Result[Void]
  streaming = step(long_session(), 1, Protocol.Event.TextDelta(Protocol.TextDelta(text: "first")))
  away = App.update(streaming, key(TUI.Key.PageUp)).model
  seen = transcript_rows(away)
  grown = away
  for n in 2...6
    grown = step(grown, n, Protocol.Event.TextDelta(Protocol.TextDelta(text: "\nmore #{n}")))
  end

  try Test.eq(transcript_rows(grown), seen)
  try Test.eq(grown.scroll, away.scroll + 4)
  try Test.assert(shown(grown), "button while it streams")
  at_end = step(streaming, 2, Protocol.Event.TextDelta(Protocol.TextDelta(text: "\nmore")))
  Test.eq(at_end.scroll, 0)
end

# A call above the view that finishes with output grows in place: the rows it adds are above the view, so the view
# stays on the text it shows and `scroll` does not move.
def test_an_entry_that_grows_above_the_view_does_not_move_it() -> Result[Void]
  started = step(long_session(0).with(tools: true), 1, Protocol.Event.ToolStarted(call()))
  filled = started
  for n in 0...30
    filled = App.update(filled, App.Msg.Note("note #{n}")).model
  end

  away = App.update(filled, key(TUI.Key.PageUp)).model
  seen = transcript_rows(away)
  done = step(away, 2, Protocol.Event.ToolFinished(finished(SIX_ROWS)))
  try Test.assert(
    Transcript.size(done.entries, done.width, State.folds(done)) >
    Transcript.size(away.entries, away.width, State.folds(away)) + 4,
    "the call grew",
  )

  try Test.eq(transcript_rows(done), seen)
  Test.eq(done.scroll, away.scroll)
end

# A call in the view that a click collapses takes rows from below the top of the view: the top row stays where it is.
def test_a_collapse_below_the_top_of_the_view_keeps_the_top_row() -> Result[Void]
  base = long_session(0, 20).with(tools: true)
  for n in 0...20
    base = App.update(base, App.Msg.Note("note #{n}")).model
  end

  base = step(step(base, 1, Protocol.Event.ToolStarted(call())), 2, Protocol.Event.ToolFinished(finished(SIX_ROWS)))
  for n in 0...2
    base = App.update(base, App.Msg.Note("after #{n}")).model
  end

  away = App.update(base, key(TUI.Key.PageUp)).model
  seen = transcript_rows(away)
  y = (0...seen.size).to_a.select { |at| seen[at].include?("$ ls") }.first
  down = App.update(away, App.Msg.Key(TUI.Event.Mouse(TUI.Mouse.Left, 3, y, TUI.Mods()))).model
  collapsed = App.update(down, App.Msg.Key(TUI.Event.Mouse(TUI.Mouse.Release, 3, y, TUI.Mods()))).model
  try Test.assert(collapsed.scroll < away.scroll, "the call lost rows")
  try Test.eq(transcript_rows(collapsed).take(y + 1), seen.take(y + 1))
  Test.assert(shown(collapsed), "still above the end")
end

# The view does not move for what the fold keys or a new width do to the rows: `scroll` stays as it was.
def test_a_resize_or_a_fold_key_leaves_scroll_alone() -> Result[Void]
  away = App.update(long_session(), key(TUI.Key.PageUp)).model
  narrow = App.update(away, App.Msg.Key(TUI.Event.Resize(8, 10))).model
  try Test.assert(
    Transcript.size(narrow.entries, narrow.width, State.folds(narrow)) >
    Transcript.size(away.entries, away.width, State.folds(away)),
    "the rows wrapped",
  )

  try Test.eq(narrow.scroll, away.scroll)
  folded = App.update(away, ctrl("t")).model
  try Test.assert(folded.entries.size > away.entries.size, "a note says what changed")
  Test.eq(folded.scroll, away.scroll)
end

# The button covers its own columns only: every cell of the row left of it, a styled blank too, is as it was
# without it.
def test_the_button_leaves_the_rest_of_its_row_as_it_was() -> Result[Void]
  styled = App.update(long_session(), key(TUI.Key.PageUp)).model
  if Views.framed(styled).transcript.last.spans.empty?
    styled = App.update(styled, App.Msg.Key(TUI.Event.Mouse(TUI.Mouse.WheelUp, 0, 0, TUI.Mods()))).model
  end

  frame = Views.framed(styled)
  try Test.assert(not frame.transcript.last.spans.empty?, "a row of text is under the button")
  try Test.assert(frame.below, "the row is under the button")
  left = styled.width - 16
  last = frame.area - 1
  # A plain blank is a cell only where the button put it.
  drawn = ->(f: Screen.Frame) {
    cells = TUI.layout(Screen.view(f, styled.theme), styled.width, styled.height)
    cells.select { |cell| cell.y == last and cell.x < left and not (cell.char == " " and cell.style == TUI.Style()) }
  }

  try Test.eq(drawn.call(frame), drawn.call(frame.with(below: false)))
  Test.assert(drawn.call(frame).size > 0, "the row has cells left of the button")
end

def long_session(count: Int = 30, height: Int = 10) -> App.Model
  options = Args.Options(
    state_dir: none,
    server_command: none,
    session: none,
    cwd: none,
    model: none,
    api: none,
    thinking: false,
  )

  said = (0...count).to_a.map { |n| Protocol.Message(role: Protocol.Role.User, text: "message #{n}") }
  model = App.seed(Client.unreachable_backend(), options, Channel.new(1), 40, height)
  model.with(id: "s1", entries: Transcript.from_history(said), generation: 1, turn: true, serving: "local/m")
end

def step(app: App.Model, id: Int, event: Protocol.Event) -> App.Model
  App.update(app, App.Msg.Stream(1, [Client.Item.Event(some(id), event)])).model
end

def call() -> Protocol.ToolStarted = Protocol.ToolStarted(call_id: "c1", name: "bash", summary: "ls")

def finished(output: String) -> Protocol.ToolFinished
  Protocol.ToolFinished(call_id: "c1", ok: true, summary: "ok", duration_ms: 1, output: some(output))
end

def ctrl(letter: String) -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Ctrl(letter), TUI.Mods()))

def key(event: TUI.Key) -> App.Msg = App.Msg.Key(TUI.Event.Key(event, TUI.Mods()))

def screen(model: App.Model) -> List[String]
  cells = TUI.layout(App.view(model), model.width, model.height)
  (0...model.height).to_a.map do |y| cells.select { |cell| cell.y == y }.map { |cell| cell.char }.join("").strip end
end

# The rows of the transcript, as the screen shows them; the button is cut off the end of the last one.
def transcript_rows(model: App.Model) -> List[String]
  area = Views.framed(model).area
  screen(model).take(area).map { |row| row.replace(" #{BUTTON} ", "").strip }
end

def shown(model: App.Model) -> Bool = screen(model).any? { |row| row.include?(BUTTON) }
