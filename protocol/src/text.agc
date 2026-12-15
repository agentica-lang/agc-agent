## What a text shown by another client may hold. The one home of the rule: `Folder.printable`, `Client.printable` and
## the check of a session's title use it.

## The bidi control characters, which reorder the text around them on a screen.
BIDI = Set.new([0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069])

## A control character (C0, C1) or a bidi control.
def control?(code: Int) -> Bool = code < 0x20 or (code >= 0x7f and code < 0xa0) or BIDI.include?(code)

## A character that shows nothing: the zero-width space, the word joiner and the byte order mark. The zero-width
## joiner and non-joiner are not here: emoji sequences and some scripts need them.
def invisible?(code: Int) -> Bool = code == 0x200B or code == 0x2060 or code == 0xFEFF

## A space of any width, the no-break and ideographic ones included, and the line and paragraph separators.
def space?(code: Int) -> Bool
  return true if code == 0x20 or code == 0xA0 or code == 0x1680 or code == 0x3000 or code == 0x202F or code == 0x205F
  return true if code >= 0x2000 and code <= 0x200A

  code == 0x2028 or code == 0x2029
end
