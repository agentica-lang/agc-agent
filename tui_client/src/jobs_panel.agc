## The session's background jobs. The list poll also drives the footer; output is a snapshot, read only on request.
##
## The list is a request per client, so the panel only takes the faster poll while something of it shows: the open
## panel, or a footer that counts running jobs. A job's start arrives as the event of its `bash` call, so with no jobs
## the list rides the slower status heartbeat.

import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"
import TUI from "pkg/tui/tui"
import Side from "side"
import Sides from "sides"
import State from "state"

POLL_MS = 2000

## Whether the list needs the faster poll: the open panel shows fresh rows, and the footer counts the jobs of a list
## that has some.
def polls?(app: State.Model) -> Bool
  return false if app.id.empty?
  return true if app.jobs_panel.some?

  app.jobs.list.map { |list| not list.jobs.empty? }.unwrap_or(false)
end

def opened(app: State.Model) -> State.Model
  return State.noted(app, "no active session") if app.id.empty?

  shown = Sides.shown(app, Side.of("Jobs", []))
  refresh(redrawn(shown.with(jobs_panel: some(State.JobsPanel()))))
end

def refresh(app: State.Model) -> State.Model
  return app if app.id.empty? or app.jobs.reading or app.jobs.killing

  backend = app.backend
  id = app.id
  opened = app.opened
  generation = app.jobs.generation
  State.effect(
    app.with(jobs: app.jobs.with(reading: true)),
    TUI.Cmd.Run(-> { State.Msg.JobsRead(opened, generation, backend.list_jobs.call(id)) }),
  )
end

def read(app: State.Model, result: Result[Protocol.JobList]) -> State.Model
  jobs = app.jobs.with(reading: false)
  case result
    # A poll that fails keeps the last list: the footer still counts, and the panel shows the failure over it.
    error(e) -> redrawn(app.with(jobs: jobs.with(failure: Client.printable(e.message))))
    ok(list) ->
      # A poll that brings the same list changes nothing, unless it clears a failure the panel still shows.
      return app.with(jobs: jobs.with(failure: "")) if jobs.list == some(list) and app.jobs.failure.empty?

      updated = app.with(jobs: jobs.with(list: some(list), failure: ""))
      for panel in State.option_list(app.jobs_panel)
        id = selected(app, panel).map { |job| job.id }.unwrap_or("")
        cursor = 0
        for index in 0...list.jobs.size
          if list.jobs[index].id == id
            cursor = index
          end
        end

        return redrawn(updated.with(jobs_panel: some(panel.with(cursor: cursor))))
      end

      updated
  end
end

def output(app: State.Model, result: Result[Protocol.JobText]) -> State.Model
  for panel in State.option_list(app.jobs_panel)
    return app if not panel.loading

    lines = case result
      ok(reply) -> reply.text.split("\n").map { |line| Client.printable(line) }
      error(e) -> ["error: #{Client.printable(e.message)}"]
    end

    side = Side.replaced(app.side.unwrap!.with(verbatim: true), lines)
    return app.with(side: some(side), jobs_panel: some(panel.with(loading: false)))
  end

  app
end

def killed(app: State.Model, result: Result[Protocol.JobText]) -> State.Model
  text = case result
    ok(reply) -> Client.printable(reply.text)
    error(e) -> "error: kill job: #{Client.printable(e.message)}"
  end

  refresh(State.noted(app.with(jobs: app.jobs.with(killing: false)), text))
end

## Only take the list keys. The ordinary side panel keeps focus switching, paging, mouse and close.
def on_key(app: State.Model, event: TUI.Event) -> Optional[State.Model]
  # Ctrl+C quits whatever the panel waits for, a kill confirmation too.
  return none if State.ctrl_c?(event)

  panel = app.jobs_panel.unwrap!
  if panel.confirming != ""
    case event
      TUI.Event.Char("y", mods) if plain?(mods) -> return some(kill(app, panel))
      TUI.Event.Char("n", mods) if plain?(mods) -> return some(back(app, panel))
      TUI.Event.Key(TUI.Key.Escape, _) -> return some(back(app, panel))
      # Whatever else the terminal sends, a paste or the mouse too, waits in the panel for its answer.
      _ -> return some(app)
    end
  end

  case event
    TUI.Event.Key(TUI.Key.Up, _) -> some(step(app, panel, -1))
    TUI.Event.Key(TUI.Key.Down, _) -> some(step(app, panel, 1))
    TUI.Event.Char("j", mods) if plain?(mods) -> some(step(app, panel, 1))
    TUI.Event.Char("k", mods) if plain?(mods) -> some(step(app, panel, -1))
    TUI.Event.Key(TUI.Key.Escape, _) if panel.output != "" -> some(back(app, panel))
    TUI.Event.Key(TUI.Key.Enter, mods) if not mods.alt -> some(view(app, panel))
    TUI.Event.Key(TUI.Key.Delete, mods) if plain?(mods) and panel.output.empty? -> some(ask(app, panel))
    _ -> none
  end
end

def redrawn(app: State.Model) -> State.Model
  for panel in State.option_list(app.jobs_panel)
    return app if panel.output != ""

    side = app.side.unwrap!
    if panel.confirming != ""
      question = "Kill #{Client.printable(panel.confirming)}? y yes · n/Esc cancel"
      return app.with(side: some(Side.retitled(side.with(top: 0), "Jobs", "y/n", [question])))
    end

    title = "Jobs"
    rows: List[String] = []
    for list in State.option_list(app.jobs.list)
      if list.total > list.jobs.size
        title = "Jobs #{list.jobs.size}/#{list.total}"
      end

      for index in 0...list.jobs.size
        prefix = "  "
        if panel.cursor == index
          prefix = "> "
        end

        job = list.jobs[index]
        label = "#{job.id} #{job.state} #{job.status}".strip
        rows = rows.push("#{prefix}#{Client.printable(label)} · #{Client.printable(job.command)}")
      end
    end

    # The error goes over the rows of the last list read, which the footer still counts; `lead` keeps the cursor on
    # its row whatever stands above them.
    lines: List[String] = ["loading jobs..."]
    lead = 0
    if not app.jobs.failure.empty?
      lines = ["error: #{app.jobs.failure}"] + rows
      lead = 1
    elsif app.jobs.list.some?
      lines = rows
      if rows.empty?
        lines = ["no background jobs"]
      end
    end

    shown = Side.retitled(side, title, "↑↓ Enter output Del kill", lines)
    return Sides.revealed(app.with(side: some(shown)), panel.cursor + lead)
  end

  app
end

private

def plain?(mods: TUI.Mods) -> Bool = not mods.alt and not mods.ctrl

def selected(app: State.Model, panel: State.JobsPanel) -> Optional[Protocol.JobSummary]
  for list in State.option_list(app.jobs.list)
    return some(list.jobs[panel.cursor]) if panel.cursor < list.jobs.size
  end

  none
end

def step(app: State.Model, panel: State.JobsPanel, by: Int) -> State.Model
  return Sides.moved(app, by) if panel.output != ""

  cursor = panel.cursor + by
  return app if cursor < 0 or cursor >= app.jobs.list.map { |list| list.jobs.size }.unwrap_or(0)

  redrawn(app.with(jobs_panel: some(panel.with(cursor: cursor))))
end

def back(app: State.Model, panel: State.JobsPanel) -> State.Model
  restored = State.JobsPanel(cursor: panel.cursor)
  redrawn(app.with(jobs_panel: some(restored), side_serial: app.side_serial + 1))
end

def view(app: State.Model, panel: State.JobsPanel) -> State.Model
  return app if panel.loading

  job = panel.output
  if job.empty?
    job = selected(app, panel).map { |item| item.id }.unwrap_or("")
  end

  return app if job.empty?

  backend = app.backend
  id = app.id
  opened = app.opened
  serial = app.side_serial + 1
  # A job opens at the end of its output, following it; a refresh of the same job keeps the place it was scrolled to.
  reset = app.side.unwrap!
  if panel.output != job
    reset = reset.with(top: 0, follow: true)
  end

  side = Side.retitled(reset, Client.printable(job), "Enter refresh Esc back", ["loading..."])
  shown = app.with(side: some(side), side_serial: serial, jobs_panel: some(panel.with(output: job, loading: true)))
  State.effect(shown, TUI.Cmd.Run(-> { State.Msg.JobOutput(opened, serial, backend.job_output.call(id, job)) }))
end

def ask(app: State.Model, panel: State.JobsPanel) -> State.Model
  for job in State.option_list(selected(app, panel))
    return app if job.state != "running" or app.jobs.killing

    return redrawn(app.with(jobs_panel: some(panel.with(confirming: job.id))))
  end

  app
end

def kill(app: State.Model, panel: State.JobsPanel) -> State.Model
  # Ignore any list that started before the kill, even if it arrives after the fresh poll.
  restored = back(app, panel)
  backend = app.backend
  id = app.id
  opened = app.opened
  job = panel.confirming
  State.effect(
    restored.with(jobs: app.jobs.with(killing: true, reading: false, generation: app.jobs.generation + 1)),
    TUI.Cmd.Run(-> { State.Msg.JobKilled(opened, backend.kill_job.call(id, job)) }),
  )
end
