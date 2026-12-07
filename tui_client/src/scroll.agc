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

## `after`, a model made from `before`, with the view kept on the rows it showed when the transcript grew while the
## view was above its end. A view at the end goes on following it by itself.
def followed(before: State.Model, after: State.Model) -> State.Model
  return after if before.scroll == 0 or after.scroll != before.scroll
  return after if before.width != after.width or State.folds(before) != State.folds(after)

  grown = rows(after) - rows(before)
  return after if grown <= 0

  after.with(scroll: after.scroll + grown)
end

private

def rows(app: State.Model) -> Int = Transcript.size(app.entries, app.width, State.folds(app))

# How many rows the view can go up: those the first screen of the transcript does not show.
def reach(app: State.Model) -> Int = [rows(app) - Views.framed(app.with(scroll: 0)).area, 0].max.unwrap!
