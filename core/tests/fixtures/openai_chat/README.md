# openai_chat fixtures of core

The fake LLM of the server tests streams these, in the order a test gives.

- `text.sse`: recorded from llama-server `b12012` with Qwen2.5-0.5B (the
  same as `llm/tests/fixtures/openai_chat/text.sse`): a short answer.
- The others are written by hand in the same shape: one tool call whose
  arguments come in two pieces, `finish_reason: "tool_calls"`, then the usage.
  `write_file.sse` writes `hello.txt`, `write_git.sse` writes `.git/x.txt`, `bash.sse` runs `cat hello.txt | tee
  copy.txt`, `bash_echo.sse` runs `echo other | tee other.txt`,
  `bash_read.sse` runs `cat hello.txt`,
  `slow_bash.sse` writes its pid to `pid.txt` and sleeps 30 s, `read_file.sse`
  reads a missing file (`think_read.sse` thinks first), `read_outside.sse` reads `../outside.txt`, and
  `long_text_then_write.sse` streams 12 text pieces
  before a `write_file` call, and `mcp_echo.sse` calls the `echo` tool of the
  fake MCP server `fake`.
- `length_tool.sse` stops with `finish_reason: "length"` in the middle of a
  `write_file` call.
- `bash_echo_small.sse` is `bash_echo.sse` with 50 prompt tokens.
- `text_cached.sse` is `text.sse` with other usage: 150 prompt tokens, 120 of
  them cached, and 7 completion tokens. `text_length.sse` and
  `text_refused.sse` are `text.sse` that ends with `finish_reason: "length"`
  and `"content_filter"`.
- `summary.sse` is the summary a compaction asks for, and `models_small.json` a
  llama-server `GET /models` answer whose only model (`qwen`, not the model the
  tests name) has a window of 120 tokens.
- `props_small.json` is a llama-server `b12426` `GET /props` answer, cut down,
  with `n_ctx` 120. `summary_empty.sse` is a summary of blanks, and
  `summary_length.sse` one cut by `finish_reason: "length"`.
  `not_found.json` and `bad_request.json` are error bodies (404 and 400).
- `activate_skill.sse` and `activate_deploy.sse` are written by hand in the
  shape of `read_file.sse`: one `activate_skill` call, of `release` and of
  `deploy`. `read_skill_file.sse` and `read_relative.sse` are `read_file` calls
  of a skill's file, by its absolute path (`@BASE@` is the test's folder) and
  relative to the skill.
- `activate_finn.sse` is an `activate_skill` call of the built-in `finn`, and
  `read_docs_page.sse` a `read_file` of `@BASE@/docs/extensions.md`.
- `apply_patch.sse` is written by hand in the shape of `write_file.sse`: an
  `apply_patch` call as a function, which only the Responses API is offered.
- `request_too_large.json` and `context_overflow.json` are the bodies of a 413 and of a 400 that a provider answers to a
  request over its limit (the second is `llm/tests/fixtures/openai_chat/context_length_exceeded.json`).
- `stream_overflow_after_text.sse` streams `Hello`, then a context-overflow error inside the stream.
