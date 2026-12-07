## A popup: a short notice centered over the screen, for information and never for input. While it is open it holds
## every key and the mouse, so what is under it does not change; Esc or `q` closes it. Any panel can show one.

import TUI from "pkg/tui/tui"
import State from "state"

## The popup with `title` and the markdown `lines`.
def shown(app: State.Model, title: String, lines: List[String]) -> State.Model
  app.with(popup: some(State.Popup(title: title, lines: lines)))
end

def closed(app: State.Model) -> State.Model = app.with(popup: none)

## Esc or `q` closes it; every other key and the mouse do nothing.
def on_key(app: State.Model, event: TUI.Event) -> State.Model
  case event
    TUI.Event.Key(TUI.Key.Escape, _) -> closed(app)
    TUI.Event.Char("q", mods) if not mods.ctrl and not mods.alt -> closed(app)
    _ -> app
  end
end
