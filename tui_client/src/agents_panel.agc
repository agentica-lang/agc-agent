## `/agents` as a modal with a cursor: the session's child subagents, Up and Down (or j and k) move the cursor, Enter
## opens a read-only transcript of the selected child, `s` stops a running child after confirmation, and Esc closes
## the modal (or returns to the roster from the transcript view).

import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"
import TUI from "pkg/tui/tui"
import Keymap from "keymap"
import Side from "side"
import Sides from "sides"
import State from "state"
import Transcript from "transcript"
import Width from "width"

TITLE = "Subagents"
LIST_KEYS = "j/k Enter view s stop Esc close"
CONFIRM_KEYS = "y/Enter confirm n/Esc cancel"
TRANSCRIPT_KEYS = "j/k PgUp/PgDn Esc back"

## Whether the session should poll `list_agents` on the status heartbeat.
def polls?(app: State.Model) -> Bool = not app.id.empty? and (app.turn or not State.running_agents(app.agents).empty?)

## The next `list_agents` poll on `StatusTick`, when needed and none is in flight.
def tick(app: State.Model) -> State.Model
  return app if not polls?(app)

  refresh(app)
end

## Starts an async `list_agents` fetch for the current session when none is in flight.
def refresh(app: State.Model) -> State.Model
  return app if app.reading_agents or app.id.empty?

  backend = app.backend
  id = app.id
  opened = app.opened
  State.effect(
    app.with(reading_agents: true),
    TUI.Cmd.Run(-> { State.Msg.AgentsRead(opened, backend.list_agents.call(id)) }),
  )
end

## Opens the `/agents` modal immediately and triggers an async `list_agents` fetch.
def opened(app: State.Model) -> State.Model
  return State.noted(app, "no active session") if app.id.empty?

  shown = Sides.shown(app, Side.of(TITLE, []))
  panel = State.AgentsPanel(loading_list: true)
  dialog = Sides.resized(shown.with(agents_panel: some(panel)), app.screen_width, app.height)
  refresh(drawn(dialog))
end

## Handles a key or mouse event while the `/agents` modal is open.
def on_key(app: State.Model, raw: TUI.Event) -> State.Model
  panel = app.agents_panel.unwrap!
  event = Keymap.translated(app.keys, raw)

  for stop_id in State.option_list(panel.confirming_stop)
    return on_confirm_key(app, panel, stop_id, event)
  end

  return on_transcript_key(app, panel, event) if panel.view == "transcript"

  on_list_key(app, panel, event)
end

## Updates `app.agents` (and redraws the modal if open) when `list_agents` finishes.
def read(app: State.Model, result: Result[Protocol.AgentList]) -> State.Model
  settled = app.with(reading_agents: false)
  case result
    ok(list) -> apply_list(settled, list.agents)
    error(e) -> apply_list_error(settled, e)
  end
end

## Updates the child transcript view when `backend.session.call(child_id)` finishes.
def transcript_read(app: State.Model, serial: Int, child_id: String, result: Result[Protocol.Session]) -> State.Model
  for panel in State.option_list(app.agents_panel)
    return app if serial != app.side_serial or panel.view != "transcript" or panel.child_id != child_id

    updated = case result
      ok(session) -> panel.with(loading_child: false, child_session: some(session), child_error: none)
      error(e) -> panel.with(loading_child: false, child_error: some(e.message))
    end

    return top(drawn(app.with(agents_panel: some(updated))))
  end

  app
end

## Handles the reply to `backend.stop_agent.call(session_id, child_id)` and refreshes the roster.
def stopped(app: State.Model, _serial: Int, child_id: String, result: Result[Bool]) -> State.Model
  noted = case result
    ok(true) -> State.noted(app, "stopped subagent #{Client.printable(child_id)}")
    ok(_) -> State.noted(app, "subagent #{Client.printable(child_id)} is not running")
    error(e) -> State.noted(app, "error: stop subagent #{Client.printable(child_id)}: #{Client.printable(e.message)}")
  end

  refresh(noted)
end

## Redraws the modal lines (e.g. after a terminal resize).
def redrawn(app: State.Model) -> State.Model = drawn(app)

private

def plain?(mods: TUI.Mods) -> Bool = not mods.ctrl and not mods.alt

def on_confirm_key(app: State.Model, panel: State.AgentsPanel, stop_id: String, event: TUI.Event) -> State.Model
  case event
    TUI.Event.Char(c, mods) if plain?(mods) and c.downcase == "y" -> confirm_stop(app, panel, stop_id)
    TUI.Event.Key(TUI.Key.Enter, mods) if not mods.alt -> confirm_stop(app, panel, stop_id)
    TUI.Event.Char(c, mods) if plain?(mods) and c.downcase == "n" -> cancel_stop(app, panel)
    TUI.Event.Key(TUI.Key.Escape, _) -> cancel_stop(app, panel)
    _ -> app
  end
end

def on_transcript_key(app: State.Model, panel: State.AgentsPanel, event: TUI.Event) -> State.Model
  case event
    TUI.Event.Key(TUI.Key.Up, _) -> Sides.moved(app, -1)
    TUI.Event.Key(TUI.Key.Down, _) -> Sides.moved(app, 1)
    TUI.Event.Char("k", mods) if plain?(mods) -> Sides.moved(app, -1)
    TUI.Event.Char("j", mods) if plain?(mods) -> Sides.moved(app, 1)
    TUI.Event.Key(TUI.Key.PageUp, _) -> Sides.paged(app, -1)
    TUI.Event.Key(TUI.Key.PageDown, _) -> Sides.paged(app, 1)
    TUI.Event.Mouse(TUI.Mouse.WheelUp, _, _, _) -> Sides.moved(app, -3)
    TUI.Event.Mouse(TUI.Mouse.WheelDown, _, _, _) -> Sides.moved(app, 3)
    TUI.Event.Key(TUI.Key.Escape, _), TUI.Event.Key(TUI.Key.Backspace, _) ->
      back = panel.with(view: "", child_id: "", loading_child: false, child_session: none, child_error: none)
      drawn(app.with(agents_panel: some(back)))
    _ -> app
  end
end

def on_list_key(app: State.Model, panel: State.AgentsPanel, event: TUI.Event) -> State.Model
  case event
    TUI.Event.Key(TUI.Key.Up, _) -> step(app, panel, -1)
    TUI.Event.Key(TUI.Key.Down, _) -> step(app, panel, 1)
    TUI.Event.Char("k", mods) if plain?(mods) -> step(app, panel, -1)
    TUI.Event.Char("j", mods) if plain?(mods) -> step(app, panel, 1)
    TUI.Event.Key(TUI.Key.PageUp, _) -> Sides.paged(app, -1)
    TUI.Event.Key(TUI.Key.PageDown, _) -> Sides.paged(app, 1)
    TUI.Event.Mouse(TUI.Mouse.WheelUp, _, _, _) -> Sides.moved(app, -3)
    TUI.Event.Mouse(TUI.Mouse.WheelDown, _, _, _) -> Sides.moved(app, 3)
    TUI.Event.Key(TUI.Key.Enter, mods) if not mods.alt -> open_transcript(app, panel)
    TUI.Event.Char("s", mods) if plain?(mods) -> ask_stop(app, panel)
    TUI.Event.Key(TUI.Key.Escape, _) -> Sides.closed(app)
    _ -> app
  end
end

def selected_agent(app: State.Model, panel: State.AgentsPanel) -> Optional[Protocol.AgentSummary]
  return none if app.agents.empty?

  index = [[panel.cursor, 0].max.unwrap!, app.agents.size - 1].min.unwrap!
  some(app.agents[index])
end

def step(app: State.Model, panel: State.AgentsPanel, by: Int) -> State.Model
  last = [app.agents.size - 1, 0].max.unwrap!
  cursor = [[panel.cursor + by, 0].max.unwrap!, last].min.unwrap!
  drawn(app.with(agents_panel: some(panel.with(cursor: cursor))))
end

def open_transcript(app: State.Model, panel: State.AgentsPanel) -> State.Model
  for agent in State.option_list(selected_agent(app, panel))
    backend = app.backend
    opened_id = app.opened
    serial = app.side_serial
    child_id = agent.id
    next_panel = panel.with(
      view: "transcript",
      child_id: child_id,
      loading_child: true,
      child_session: none,
      child_error: none,
    )

    shown = top(drawn(app.with(agents_panel: some(next_panel))))
    return State.effect(
      shown,
      TUI.Cmd.Run(-> { State.Msg.AgentTranscriptRead(opened_id, serial, child_id, backend.session.call(child_id)) }),
    )
  end

  app
end

def ask_stop(app: State.Model, panel: State.AgentsPanel) -> State.Model
  for agent in State.option_list(selected_agent(app, panel))
    return app if agent.state != "running"

    return drawn(app.with(agents_panel: some(panel.with(confirming_stop: some(agent.id)))))
  end

  app
end

def confirm_stop(app: State.Model, panel: State.AgentsPanel, stop_id: String) -> State.Model
  backend = app.backend
  session_id = app.id
  opened_id = app.opened
  serial = app.side_serial
  next_app = drawn(app.with(agents_panel: some(panel.with(confirming_stop: none))))
  State.effect(
    next_app,
    TUI.Cmd.Run(
      -> { State.Msg.AgentStopped(opened_id, serial, stop_id, backend.stop_agent.call(session_id, stop_id)) },
    ),
  )
end

def cancel_stop(app: State.Model, panel: State.AgentsPanel) -> State.Model
  drawn(app.with(agents_panel: some(panel.with(confirming_stop: none))))
end

def apply_list(app: State.Model, agents: List[Protocol.AgentSummary]) -> State.Model
  updated = app.with(agents: agents)
  for panel in State.option_list(updated.agents_panel)
    selected_id = selected_agent(app, panel).map { |a| a.id }.unwrap_or("")
    cursor = 0
    for at in 0...agents.size
      if agents[at].id == selected_id
        cursor = at
      end
    end

    next_panel = panel.with(cursor: cursor, loading_list: false)
    return drawn(updated.with(agents_panel: some(next_panel)))
  end

  updated
end

def apply_list_error(app: State.Model, failure: Error) -> State.Model
  for panel in State.option_list(app.agents_panel)
    noted = State.noted(app, "error: subagents were not read: #{Client.printable(failure.message)}")
    return drawn(noted.with(agents_panel: some(panel.with(loading_list: false))))
  end

  app
end

def drawn(app: State.Model) -> State.Model
  for panel in State.option_list(app.agents_panel)
    for side in State.option_list(app.side)
      title = title_of(app, panel)
      keys = keys_of(panel)
      lines = lines_of(app, panel)
      shown = app.with(side: some(Side.retitled(side, title, keys, lines, false)))
      return shown if panel.view != "" or app.agents.empty?

      return Sides.revealed(shown, panel.cursor)
    end
  end

  app
end

def title_of(app: State.Model, panel: State.AgentsPanel) -> String
  return TITLE if panel.view != "transcript"

  case app.agents.find { |a| a.id == panel.child_id }
    ok(agent) ->
      place = place_of(agent, app.cwd)
      parts = ["Subagent #{Client.printable(agent.id)}", Client.printable(agent.state)]
      if not place.empty?
        parts = parts.push(place)
      end

      parts.join(" · ")
    error(_) -> "Subagent #{Client.printable(panel.child_id)}"
  end
end

def keys_of(panel: State.AgentsPanel) -> String
  return CONFIRM_KEYS if panel.confirming_stop.some?
  return TRANSCRIPT_KEYS if panel.view == "transcript"

  LIST_KEYS
end

def lines_of(app: State.Model, panel: State.AgentsPanel) -> List[String]
  return transcript_lines(app, panel) if panel.view == "transcript"

  roster_lines(app, panel)
end

def roster_lines(app: State.Model, panel: State.AgentsPanel) -> List[String]
  rows: List[String] = []
  for stop_id in State.option_list(panel.confirming_stop)
    rows = rows.push("Stop #{Client.printable(stop_id)}? Press y/Enter to confirm or n/Esc to cancel.")
  end

  if app.agents.empty?
    return rows.push("loading subagents...") if panel.loading_list

    return rows.push("no subagents in this session")
  end

  for index in 0...app.agents.size
    row = format_agent(app.agents[index], app.cwd)
    prefix = "  "
    if index == panel.cursor
      prefix = "> "
    end

    rows = rows.push("#{prefix}#{row}")
  end

  rows
end

def format_agent(agent: Protocol.AgentSummary, parent_cwd: String) -> String
  model = Client.printable(agent.model)
  if not agent.provider.empty?
    model = "#{Client.printable(agent.provider)}/#{model}"
  end

  retention = "(ephemeral)"
  if agent.retained
    retention = "(retained)"
  end

  parts = [Client.printable(agent.id), "#{Client.printable(agent.state)}#{State.run_time(agent)}", model]
  if not agent.profile.empty?
    parts = parts.push(Client.printable(agent.profile))
  end

  place = place_of(agent, parent_cwd)
  if not place.empty?
    parts = parts.push(place)
  end

  parts.push(retention).join(" · ")
end

def place_of(agent: Protocol.AgentSummary, parent_cwd: String) -> String
  for branch in State.option_list(agent.worktree)
    return "worktree (#{Client.printable(branch)})"
  end

  return Client.printable(agent.cwd) if not agent.cwd.empty? and agent.cwd != parent_cwd

  ""
end

def transcript_lines(app: State.Model, panel: State.AgentsPanel) -> List[String]
  return ["loading transcript..."] if panel.loading_child

  for err in State.option_list(panel.child_error)
    return ["error: #{Client.printable(err)}"]
  end

  for session in State.option_list(panel.child_session)
    return ["no messages yet"] if session.history.empty?

    inner = [Side.modal_width(app.screen_width) - 2, 1].max.unwrap!
    entries = Transcript.from_history(session.history)
    return Transcript.lines(entries, inner, State.folds(app)).map { |line|
      Width.shown(line.spans.map { |sp| sp.text }.join(""))
    }
  end

  ["no transcript loaded"]
end

def top(app: State.Model) -> State.Model = Sides.moved(app, -1_000_000)
