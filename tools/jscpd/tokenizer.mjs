// jscpd tokenizer for Agentica (.agc) sources, backed by the real
// tree-sitter-agentica grammar instead of a JS-mapping approximation.
// Adapted from openmu-server's tools/jscpd_agentica_tokenizer.mjs,
// with one deviation documented below.
//
// Contract (inspected in the installed @jscpd/core 4.2.5:
// ITokenizer/IToken, @jscpd/tokenizer TokensMap):
//   generateMaps(id, data, format, options) -> ITokensMap[]
//   token = { type, value, length, format, range: [start, end],
//             loc: { start: {line, column, position},
//                    end:   {line, column, position} } }
// with 1-based line/column, byte offsets in range, and `position`
// as the token ordinal (start == end == index) — exactly what
// @jscpd/tokenizer's tokenize() emits; the Detector does arithmetic
// on position (end - start = clone token count) and resolves clone
// end locations through it, so byte offsets here corrupt ranges.
//
// Tokens are the grammar's leaf nodes: named leaves keep their node
// type (identifier, type_identifier, string, integer, float, comment,
// ...), anonymous leaves keep their literal text as the type (def,
// ->, +, (, ...). Whitespace is not a leaf; line-break leaves (the
// grammar's _newline external) are typed "new_line" so jscpd's
// mild/weak modes drop them.
//
// DEVIATION from openmu-server's verbatim tokenizer: the VALUE of
// an `identifier` or `type_identifier` leaf is replaced by the leaf's
// type itself, so two sources that differ only in identifier names
// tokenize identically and renamed clones ARE detected (the effect
// jscpd's `ignoreIdentifiers` has with its stock tokenizers; @jscpd
// 4.x core has no such option, the tokenizer is the only place to
// do it). Every other leaf's value is verbatim source text.
//
// Comments ARE emitted (type "comment"): jscpd's `weak` mode
// (alias --skipComments) drops them, `strict` keeps them. The
// runner uses `weak`, so comments never count toward a clone.
//
// The parser/binding are injected by tools/jscpd/run.mjs (see the
// Makefile `dry` target for how the binding is built: the grammar's
// generated parser.c/scanner.c are copied next to binding.cc, since
// gyp chokes on absolute source paths); this module only adapts
// parse trees to IToken lists.

const KEYWORDS = new Set([
  "def", "end", "if", "elsif", "else", "case", "when", "for", "in",
  "while", "return", "try", "enum", "struct", "import", "from", "as",
  "private", "block", "yield",
]);

// Leaf types whose value is normalized away (see the header): a
// renamed identifier or type still tokenizes the same.
const NORMALIZED_TYPES = new Set(["identifier", "type_identifier"]);

function leafType(node, text) {
  if (text === "\n" || text === "\r\n") return "new_line";
  if (node.isNamed) return node.type;
  return KEYWORDS.has(text) ? "keyword" : text;
}

export function collectTokens(parser, data, format) {
  const tree = parser.parse(data);
  const tokens = [];
  const walk = (node) => {
    if (node.childCount === 0) {
      const text = node.text;
      if (text.length > 0) {
        const index = tokens.length;
        const type = leafType(node, text);
        tokens.push({
          type,
          value: NORMALIZED_TYPES.has(type) ? type : text,
          length: text.length,
          format,
          range: [node.startIndex, node.endIndex],
          loc: {
            start: {
              line: node.startPosition.row + 1,
              column: node.startPosition.column + 1,
              position: index,
            },
            end: {
              line: node.endPosition.row + 1,
              column: node.endPosition.column + 1,
              position: index,
            },
          },
        });
      }
      return;
    }
    for (let i = 0; i < node.childCount; i++) walk(node.child(i));
  };
  walk(tree.rootNode);
  return tokens;
}

export class AgenticaTokenizer {
  constructor(parser, tokensMapClass) {
    this.parser = parser;
    this.TokensMap = tokensMapClass;
  }

  generateMaps(id, data, format, options) {
    const tokens = collectTokens(this.parser, data, format);
    return [new this.TokensMap(id, data, tokens, format, options)];
  }
}
