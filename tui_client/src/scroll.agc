## Where the view of the transcript is: how many rows above its end, moved by the keys and the wheel and kept on the
## same rows while the transcript grows under it. Pure.

import State from "state"
import Transcript from "transcript"
import Views from "views"

## `app` with the view `rows` further up (down when negative), never past the first row or below the end.
def by(app: State.Model, rows: Int) -> State.Model
  app.with(scroll: [[app.scroll + rows, 0].max.unwrap!, reach(app)].min.unwrap!)
end

## `app` with the view on the first row of the transcript.
def top(app: State.Model) -> State.Model = app.with(scroll: reach(app))

## `app` following the end of the transcript.
def bottom(app: State.Model) -> State.Model = app.with(scroll: 0)

## `after`, a model made from `before`, with the view kept on the rows it showed while the transcript changed under it
## and the view was above its end: the rows that came at or below the first entry of the view move `scroll`, those of
## the entries above it do not. A view at the end goes on following it by itself.
def followed(before: State.Model, after: State.Model) -> State.Model
  return after if before.scroll == 0 or after.scroll != before.scroll
  return after if before.width != after.width or State.folds(before) != State.folds(after)

  if only_last_changed?(before, after)
    return after.with(scroll: [after.scroll + last_rows(after) - last_rows(before), 0].max.unwrap!)
  end

  first = Transcript.entry_up(before.entries, before.width, State.folds(before), before.scroll + room(before) - 1)
  moved = rows_from(after, first) - rows_from(before, first)
  after.with(scroll: [after.scroll + moved, 0].max.unwrap!)
end

private

def rows(app: State.Model) -> Int = Transcript.size(app.entries, app.width, State.folds(app))

# A streamed answer changes only the last entry: then the rows to count are its own, not those of the whole transcript.
# The comparison leaves out the cut rows, which a message may have made without changing the entry.
def only_last_changed?(before: State.Model, after: State.Model) -> Bool
  count = before.entries.size
  return false if count == 0 or after.entries.size != count

  (0...(count - 1)).to_a.all? { |at| same?(before.entries[at], after.entries[at]) }
end

def same?(a: Transcript.Entry, b: Transcript.Entry) -> Bool
  a.text == b.text and a.kind == b.kind and a.open == b.open and a.call == b.call
end

def last_rows(app: State.Model) -> Int
  Transcript.size(app.entries.drop(app.entries.size - 1), app.width, State.folds(app))
end

# The rows of the transcript at and below the entry `index`.
def rows_from(app: State.Model, index: Int) -> Int
  rows(app) - Transcript.size(app.entries.take(index), app.width, State.folds(app))
end

# The rows the transcript has room for on the screen.
def room(app: State.Model) -> Int = Views.framed(app.with(scroll: 0)).area

# How many rows the view can go up: those the first screen of the transcript does not show.
def reach(app: State.Model) -> Int = [rows(app) - room(app), 0].max.unwrap!
