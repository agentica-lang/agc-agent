# Where the view of the transcript stays: still while it grows under a view that was scrolled up, following at its end,
# with a button to go back there and Home and End to the two ends. The model stands alone; no terminal.

import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"
import TUI from "pkg/tui/tui"
import App from "../src/app"
import Args from "../src/args"
import Transcript from "../src/transcript"
import Views from "../src/views"

BUTTON = "↓ new messages"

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

def long_session(count: Int = 30) -> App.Model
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
  model = App.seed(Client.unreachable_backend(), options, Channel.new(1), 40, 10)
  model.with(id: "s1", entries: Transcript.from_history(said))
end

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
