## The output speed of the model for the footer: exact from the `usage` of a call, estimated from its text while it
## streams. Pure.

import Protocol from "pkg/protocol/protocol"

## Tokens a second; `estimated` while the call streams, from its characters.
struct Rate
  per_s: Int
  estimated: Bool = false
end

## The text of the call that streams: when its first piece came, the characters after that piece, and a point per
## piece counted, to take the speed of its last second.
struct Streamed
  first_ms: Int
  chars: Int = 0
  points: List[Point] = []
  ## When the last piece arrived, counted as a point or not; 0 when none was recorded, and the points set the pause.
  last_ms: Int = 0
end

## A piece counted at `at_ms`, with the characters counted up to it.
struct Point
  at_ms: Int
  chars: Int
end

## The call that streams after a piece of `text` at `now_ms`. The points older than the last second fall away,
## but the newest of them stays as the start the estimate takes from. A point is kept only when the last one is at
## least `MIN_POINT_MS` old, so a flood of tiny pieces stays cheap. A pause longer than the window since the last
## piece received starts a new segment, that piece its first: the estimate never stretches over the pause.
def streamed(so_far: Optional[Streamed], text: String, now_ms: Int) -> Streamed
  case so_far
    some(s) ->
      last_ms = s.first_ms
      for p in s.points
        last_ms = p.at_ms
      end

      seen_ms = s.last_ms
      if seen_ms == 0
        seen_ms = last_ms
      end

      return Streamed(first_ms: now_ms, last_ms: now_ms) if now_ms - seen_ms > WINDOW_MS

      chars = s.chars + text.length
      cutoff = now_ms - WINDOW_MS
      kept: List[Point] = []
      anchor: Optional[Point] = none
      last_at: Optional[Int] = none
      for p in s.points
        last_at = some(p.at_ms)
        if p.at_ms <= cutoff
          anchor = some(p)
        end

        if p.at_ms > cutoff
          kept = kept.push(p)
        end
      end

      record: Bool = true
      case last_at
        some(at) -> record = now_ms - at >= MIN_POINT_MS
        none -> record = true
      end

      if record
        kept = kept.push(Point(at_ms: now_ms, chars: chars))
      end

      points: List[Point] = []
      case anchor
        some(p) -> points = [p] + kept
        none -> points = kept
      end

      s.with(chars: chars, points: points, last_ms: now_ms)
    none -> Streamed(first_ms: now_ms, last_ms: now_ms)
  end
end

## The estimate at `now_ms`, about 4 characters a token, over the last second streamed (since its first piece when
## it streamed for less); none before the call has streamed for a while, so a burst of replayed pieces shows none.
def live(s: Streamed, now_ms: Int) -> Optional[Rate]
  start_ms = s.first_ms
  start_chars = 0
  for p in s.points
    if p.at_ms <= now_ms - WINDOW_MS and p.chars < s.chars
      start_ms = p.at_ms
      start_chars = p.chars
    end
  end

  elapsed = now_ms - start_ms
  delta = s.chars - start_chars
  return none if elapsed < MIN_MS or delta == 0

  some(Rate(per_s: (delta * 1000 + (CHARS_PER_TOKEN * elapsed) / 2) / (CHARS_PER_TOKEN * elapsed), estimated: true))
end

## The answer tokens of the call over the time from its first answer piece to its end, when the provider reported
## its reasoning apart; else its output tokens (reasoning included) over the time from its first output to its end.
## None for a call whose measured part came in one burst (not streamed, or held back on the way).
def exact(usage: Protocol.Usage) -> Optional[Rate]
  answer_ms = usage.answer_ms.unwrap_or(0)
  answer_tokens = usage.call_answer.unwrap_or(0)
  if answer_ms >= MIN_EXACT_MS and answer_tokens > 0
    return some(Rate(per_s: (answer_tokens * 1000 + answer_ms / 2) / answer_ms))
  end

  ms = usage.output_ms.unwrap_or(0)
  tokens = usage.call_output.unwrap_or(0)
  return none if ms < MIN_EXACT_MS or tokens <= 0

  some(Rate(per_s: (tokens * 1000 + ms / 2) / ms))
end

## `42 tok/s`, `~42 tok/s` for an estimate, "" with none.
def text(rate: Optional[Rate]) -> String
  case rate
    some(r) if r.estimated -> "~#{r.per_s} tok/s"
    some(r) -> "#{r.per_s} tok/s"
    none -> ""
  end
end

private

CHARS_PER_TOKEN = 4
MIN_MS = 500
MIN_EXACT_MS = 1000
WINDOW_MS = 1000
MIN_POINT_MS = 50
