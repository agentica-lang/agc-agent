## How many terminal columns text takes, as agentica-tui draws it: glibc's wcwidth(3) for each code point (the table of
## `width_table.agc`), 0 for combining marks and zero-width joiners, 2 for wide ones; a character that is not
## printable is drawn as U+FFFD, one column. A ZWJ emoji sequence takes the columns of each emoji. Pure.

import Table from "width_table"

FIRST_TABLED = 0x300
TAB_STOP = 8
FILL = String.from_code(0x1f)
REPLACEMENT = String.from_code(0xfffd)

def char(c: String) -> Int
  code = c.code
  return 1 if code < FIRST_TABLED

  Table.WIDTHS[run(code)]
end

def text(s: String) -> Int = s.split("").map { |c| char(c) }.sum

## The longest start of `s` that fits in `columns`, and the rest.
def cut(s: String, columns: Int) -> List[String]
  chars = s.split("")
  used = 0
  count = 0
  for c in chars
    used = used + char(c)
    break if used > columns

    count = count + 1
  end

  [s.slice(0, count), s.slice(count, s.length - count)]
end

## A line with each tab as the spaces to the next tab stop, since a tab is not drawn.
def untabbed(line: String) -> String = shown(tabbed(line))

## A line with each tab followed by a FILL for every other column to the next tab stop, so a copy can give the tab back
## (`copied`); it is drawn as `shown` gives it.
def tabbed(line: String) -> String
  # A FILL of the text itself is no filler: it shows as what cannot be drawn.
  line = line.replace(FILL, REPLACEMENT)
  return line if not line.include?("\t")

  parts = line.split("\t")
  out = parts[0]
  used = text(out)
  for part in parts.drop(1)
    gap = TAB_STOP - used % TAB_STOP
    out = "#{out}\t#{FILL * (gap - 1)}#{part}"
    used = used + gap + text(part)
  end

  out
end

def shown(text: String) -> String = text.replace("\t", " ").replace(FILL, " ")

def copied(text: String) -> String = text.replace(FILL, "")

private

# The index of the last start at or below `code`.
def run(code: Int) -> Int
  low = 0
  high = Table.STARTS.size - 1
  while low < high
    middle = (low + high + 1) / 2
    if Table.STARTS[middle] <= code
      low = middle
    else
      high = middle - 1
    end
  end

  low
end
