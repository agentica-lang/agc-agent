import Markdown from "../src/markdown"
import Transcript from "../src/transcript"
import Width from "../src/width"

TABLE = "| Name | Value |\n| --- | --- |\n| 界 | **yes** |"

def test_pipe_table_aligns_display_columns_and_styles_cells() -> Result[Void]
  rows = Markdown.rows(TABLE, 40)
  try Test.eq(rows.map { |row| Markdown.plain(row) }, [" Name │ Value ", "──────┼───────", " 界   │ yes   "])
  try Test.eq(rows[0][1].look, Markdown.Look.Heading)
  Test.eq(rows[2][5].look, Markdown.Look.Bold)
end

def test_pipe_table_wraps_cells_as_the_stream_grows() -> Result[Void]
  before = Markdown.rows(TABLE, 20).map { |row| Markdown.plain(row) }.join("\n")
  try Test.assert(before.include?("┼"), "the initial table fits")
  final = Markdown.rows("#{TABLE}\n| Longer name | A much longer value |", 20).map { |row| Markdown.plain(row) }
  try Test.assert(final.join("\n").include?("┼"), "a longer row keeps the table layout")
  Test.assert(final.all? { |row| Width.text(row) <= 20 }, "every rendered row fits")
end

def test_pipe_table_falls_back_when_too_narrow_and_stays_literal_in_code() -> Result[Void]
  narrow = Markdown.rows(TABLE, 8).map { |row| Markdown.plain(row) }.join("\n")
  try Test.assert(not narrow.include?("┼"), "an extremely narrow table uses normal wrapping")
  code = Markdown.rows("```\n#{TABLE}\n```", 40)
  Test.eq(code.map { |row| Markdown.plain(row) }.join("\n"), TABLE)
end

def test_a_tab_is_the_spaces_to_its_stop() -> Result[Void]
  plain = ->(text: String) { Markdown.rows(text, 40).map { |row| Markdown.plain(row) } }
  try Test.eq(plain.call("```\nlint\tpass\t10s\t\n\t界\tx\n```"), ["lint    pass    10s     ", "        界      x"])
  try Test.eq(Markdown.chunks("fail\t10s", 40).map { |row| Width.shown(row) }, ["fail    10s"])
  separator = String.from_code(0x1f)
  try Test.eq(Markdown.chunks("a#{separator}b", 40), ["a#{String.from_code(0xfffd)}b"])
  table = plain.call("| a | b |\n| --- | --- |\n| x\ty | 2 |")
  try Test.eq(table.last, " x y │ 2 ")
  Test.eq(Transcript.wrap("a\tb", 40), ["a       b"])
end

def test_a_link_shows_its_text_and_its_address() -> Result[Void]
  plain = ->(text: String) { Markdown.rows(text, 90).map { |row| Markdown.plain(row) }.join("\n") }
  try Test.eq(
    plain.call("- [PR #77 — **docs**](https://a.dev/pull/77), [b](https://a.dev/x_(y))"),
    "• PR #77 — docs (https://a.dev/pull/77), b (https://a.dev/x_(y))",
  )

  try Test.eq(plain.call("[https://a.dev](https://a.dev)"), "https://a.dev")
  try Test.eq(
    plain.call("_[`a.agc`](https://a.dev \"A\")_ see[b](https://b.md)[c](c.md)"),
    "_`a.agc` (https://a.dev)_ seeb (https://b.md)c (c.md)",
  )

  literal = "``[a](b.md)`` `[a](https://a.dev)` calls[i](x.y) [note](x) ![shot](a.png) [open](https://a"
  Test.eq(plain.call(literal), literal)
end
