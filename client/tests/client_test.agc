import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Client from "../src/client"
import Discovery from "../src/discovery"
import Export from "../src/export"
import Http from "../src/http"

# A port nothing listens on: the one of a server that was just closed.
CLOSED = Client.Server(url: "http://127.0.0.1:9", token: "t")

def test_the_state_folder_option_wins_and_is_resolved() -> Result[Void]
  launch = Client.Launch(main: "cli/main.agc", state_dir: some("/tmp/../tmp/finn-test-none"))
  Test.eq(Client.state_dir(launch), ok("/tmp/finn-test-none"))
end

def test_a_server_that_does_not_listen_is_unreachable() -> Result[Void]
  case Client.health(CLOSED)
    ok(_) -> error("a closed port answered")
    error(e) -> Test.eq(e.kind, Client.KIND_UNREACHABLE)
  end
end

def test_a_stream_that_cannot_open_ends_with_its_reason() -> Result[Void]
  items: Channel[Client.Item] = Channel.new(4)
  feed = Client.Feed(server: CLOSED, session_id: "s1", last_event_id: 0, tell: ->(item) { items.send(item, 1000) })
  Task.await(Client.start(feed))
  item = try items.recv(1000)
  case item
    Client.Item.Ended(reason) -> Test.assert(reason.include?("cannot reach the server"), reason)
    _ -> error("not an end: #{item}")
  end
end

def test_commands_parse_with_their_arguments() -> Result[Void]
  try Test.eq(Client.parse_command("hello /new"), none)
  try Test.eq(Client.parse_command("  /new "), some(ok(Client.Command.New)))
  try Test.eq(Client.parse_command("/resume"), some(ok(Client.Command.Resume(none))))
  try Test.eq(Client.parse_command("/export"), some(ok(Client.Command.Export(none, false))))
  try Test.eq(Client.parse_command("/export --force a  b.md"), some(ok(Client.Command.Export(some("a  b.md"), true))))
  try Test.eq(Client.parse_command("/export a --force"), some(ok(Client.Command.Export(some("a --force"), false))))
  try Test.eq(Client.parse_command("/resume 2"), some(ok(Client.Command.Resume(some("2")))))
  try Test.eq(Client.parse_command("/model qwen3:8b"), some(ok(Client.Command.Model(some("qwen3:8b")))))
  try Test.eq(Client.parse_command("/thinking high"), some(ok(Client.Command.Thinking(some("high")))))
  try Test.eq(Client.parse_command("/thinking default"), some(ok(Client.Command.Thinking(some("default")))))
  try Test.eq(Client.parse_command("/confine"), some(ok(Client.Command.Confine(none))))
  try Test.eq(Client.parse_command("/confine on"), some(ok(Client.Command.Confine(some(true)))))
  try Test.eq(Client.parse_command("/confine off"), some(ok(Client.Command.Confine(some(false)))))
  try Test.eq(Client.parse_command("/confine maybe").map { |parsed| parsed.ok? }, some(false))
  try Test.eq(Client.parse_command("/tree 2+"), some(ok(Client.Command.Tree(some("2+")))))
  try Test.eq(Client.parse_command("/fork"), some(ok(Client.Command.Fork(none))))
  try Test.eq(Client.parse_command("/clone"), some(ok(Client.Command.Clone)))
  try Test.eq(Client.parse_command("/login"), some(ok(Client.Command.Login(none))))
  try Test.eq(Client.parse_command("/login groq"), some(ok(Client.Command.Login(some("groq")))))
  try Test.eq(Client.parse_command("/logout"), some(ok(Client.Command.Logout(none))))
  for text in ["/review-pr 12", "/etc/hosts has a bad entry", "/"]
    try Test.eq(Client.parse_command(text), none)
  end

  for bad in ["/thinking max", "/new now", "/model qwen3 8b", "/clone 2", "/login groq sk-1"]
    parsed = Client.parse_command(bad)
    case parsed
      some(error(e)) -> try Test.eq(e.kind, Client.KIND_COMMAND)
      _ -> return error("#{bad} gave #{parsed}")
    end
  end

  # Every command of the table parses, and the help lists those the suggestions list.
  for usage in Client.COMMANDS
    try Test.assert(Client.parse_command(usage.name).some?, usage.name)
  end

  help = Client.help()
  try Test.eq(help[0], "/new                       a new session in this folder")
  try Test.assert(Client.listed().all? { |usage| help.any? { |line| line.start_with?("#{usage.name} ") } }, "#{help}")
  try Test.assert(not help.include?("Keys"), "no keys unless asked")

  keys = Client.key_lines(Client.defaults())
  try Test.assert(
    keys.any? { |line| line.start_with?("F6 ") } and keys.any? { |line| line.start_with?("/mcp: r ") },
    "#{keys}",
  )

  try Test.assert(
    keys.any? { |line| line.start_with?("/jobs: Enter ") } and keys.any? { |line| line.start_with?("/jobs: Del ") },
    "#{keys}",
  )

  chat = Client.help([], Client.CHAT_KEYS)
  Test.assert(not chat.any? { |line| line.include?("F6") }, "#{chat}")
end

def test_a_bang_line_is_a_shell_command() -> Result[Void]
  try Test.eq(Client.parse_shell(" !git status "), some(Protocol.RunShell(command: "git status", context: true)))
  try Test.eq(Client.parse_shell("!! ls -a"), some(Protocol.RunShell(command: "ls -a", context: false)))
  for text in ["!", "!! ", "hi !ls"]
    try Test.eq(Client.parse_shell(text), none)
  end

  ok()
end

# Leaving a session says how to come back to it, unless it has nothing in it yet.
def test_the_hint_to_come_back() -> Result[Void]
  try Test.eq(Client.resume_hint("finn", "s12", false), some("to come back: finn --session s12"))
  Test.eq([Client.resume_hint("finn", "s12", true), Client.resume_hint("finn chat", "", false)], [none, none])
end

# The list to resume leaves out the empty and archived sessions and the current one; their numbers go to the others,
# but an id still
# picks one.
def test_resume_picks_by_number_or_id() -> Result[Void]
  sessions = ["a1", "e0", "b2"].map { |id|
    Protocol.SessionSummary(id: id, cwd: "/w", model: "m", api: "openai", empty: id == "e0")
  }

  list = Protocol.SessionList(sessions: [sessions[0].with(id: "z9", archived_ms: some(1))] + sessions)
  try Test.eq(Client.listing(list), ["1. a1  m  /w", "2. b2  m  /w"])
  try Test.eq(Client.pick(list, "2"), ok("b2"))
  try Test.eq(Client.listing(list, "a1"), ["1. b2  m  /w"])
  try Test.eq(Client.pick(list, "1", "a1"), ok("b2"))
  try Test.eq(["a1", "e0", "z9"].map { |id| Client.pick(list, id) }, [ok("a1"), ok("e0"), ok("z9")])
  Test.error?(Client.pick(list, "3"))
end

# A branch puts its messages a step in with a guide; a single next message stays under the one before. The numbers name
# a message (before it) or, with `+`, its answer (after it).
def test_the_tree_is_listed_depth_first_and_picked_by_number() -> Result[Void]
  nodes = [
    Protocol.TreeNode(id: 1, text: "One.", answer: "A1", last: 7, active: true),
    Protocol.TreeNode(id: 8, parent: some(1), text: "Two.", answer: "A2", last: 14),
    Protocol.TreeNode(id: 9, parent: some(8), text: "Two more.\nsecond line", last: 20),
    Protocol.TreeNode(id: 21, parent: some(1), text: "Three.", answer: "A3", last: 27, active: true),
  ]

  tree = Protocol.SessionTree(nodes: nodes)
  listed = ["1. * One.  -> A1", "2. ├   Two.  -> A2", "3.     Two more.  -> ", "4. └ * Three.  -> A3"]

  try Test.eq(Client.tree_listing(tree), listed)
  try Test.eq([Client.tree_entry(tree, "4"), Client.tree_entry(tree, "2+")], [ok(21), ok(14)])
  try Test.error?(Client.tree_entry(tree, "5"))
  Test.error?(Client.tree_entry(tree, "x+"))
end

# What a client echoes of another's text stays on one line, with no terminal escapes or bidi controls.
def test_printable_turns_control_characters_into_spaces() -> Result[Void]
  try Test.eq(Client.printable("a#{String.from_code(27)}[2Jb\nc\td"), "a [2Jb c d")
  bidi = [0x202E, 0x2067, 0x200F, 0x061C].map { |code| String.from_code(code) }.join("")
  Test.eq(Client.printable("main#{bidi}live#{String.from_code(0x85)}"), "main    live ")
end

# `/model provider/model` moves to a provider of the list, unless the session's provider lists that name; any other
# text (a name with a `/`) is the model alone.
def test_model_change_splits_a_known_provider() -> Result[Void]
  list = Protocol.ProviderList(
    provider: "local",
    providers: [
      Protocol.ProviderInfo(name: "fw", api: "openai", models: []),
      Protocol.ProviderInfo(name: "or", api: "openai", models: ["fw/m"]),
    ],
  )

  try Test.eq(
    Client.model_change(list, "local", "fw/m"),
    ok(Protocol.UpdateSession(provider: some("fw"), model: some("m"))),
  )

  try Test.eq(Client.model_change(list, "or", "fw/m"), ok(Protocol.UpdateSession(model: some("fw/m"))))
  try Test.eq(
    Client.model_change(list, "or", "or/fw/m"),
    ok(Protocol.UpdateSession(provider: some("or"), model: some("fw/m"))),
  )

  Test.eq(Client.model_change(list, "local", "org/m"), ok(Protocol.UpdateSession(model: some("org/m"))))
end

# A name that only other providers list, whole or in part, never moves the session: the error names the models, exact
# ones first, at most three, and how to keep the provider.
def test_model_change_suggests_the_models_of_other_providers() -> Result[Void]
  fireworks = ["accounts/fireworks/models/deepseek-v3", "accounts/fireworks/models/qwen3"]
  list = Protocol.ProviderList(
    provider: "local",
    providers: [
      Protocol.ProviderInfo(name: "local", api: "openai", models: ["test-model"]),
      Protocol.ProviderInfo(name: "fireworks", api: "openai", models: fireworks),
      Protocol.ProviderInfo(
        name: "deep",
        api: "openai",
        models: ["deepseek", "deepseek-r1", "r2", "r3", "deepseek-x"],
      ),
    ],
  )

  keep = "(/model local/DeepSeek-V3 keeps local)"
  try Test.eq(
    message_of_change(Client.model_change(list, "local", "DeepSeek-V3")),
    "DeepSeek-V3 is not a model of local: did you mean /model fireworks/accounts/fireworks/models/deepseek-v3? #{keep}",
  )

  try Test.eq(
    message_of_change(Client.model_change(list, "local", "deepseek")),
    "deepseek is not a model of local: did you mean /model deep/deepseek? (/model local/deepseek keeps local)",
  )

  many = "seek is not a model of local; other providers have /model fireworks/accounts/fireworks/models/deepseek-v3, "
  try Test.eq(
    message_of_change(Client.model_change(list, "local", "seek")),
    "#{many}/model deep/deepseek, /model deep/deepseek-r1 and 1 more (/model local/seek keeps local)",
  )

  try Test.eq(Client.model_change(list, "local", "test-model"), ok(Protocol.UpdateSession(model: some("test-model"))))
  try Test.eq(Client.model_change(list, "local", "llama"), ok(Protocol.UpdateSession(model: some("llama"))))
  try Test.eq(
    Client.model_change(list, "local", "local/deepseek"),
    ok(Protocol.UpdateSession(provider: some("local"), model: some("deepseek"))),
  )

  Test.eq(
    message_of_change(Client.model_change(list, "deep", "qwen3")).start_with?("qwen3 is not a model of deep"),
    true,
  )
end

# A call on `local` that reached no server says the local server does not answer, before any warning about a name.
def test_the_warning_after_a_failed_turn() -> Result[Void]
  down = "the local server does not answer: /model PROVIDER/NAME picks another provider, /login sets one up"
  try Test.eq(Client.turn_warning("llm.network", "local", some("m")), some(down))
  try Test.eq(Client.turn_warning("llm.network", "fireworks", some("m")), some(Client.model_warning("m")))
  Test.eq([Client.turn_warning("llm.server", "local", none)], [none])
end

def message_of_change(result: Result[Protocol.UpdateSession]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.message
  end
end

# A replay starts at the running turn unless the server lost that start; a new session without a folder takes the
# client's; a compaction says whether it folded anything.
def test_the_session_rules_both_clients_share() -> Result[Void]
  idle = Protocol.Session(
    id: "s1",
    cwd: "/w",
    model: "m",
    last_event_id: 9,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
  )

  running = idle.with(turn_id: some("t1"), turn_from_event_id: some(4))
  try Test.eq(
    [Client.replay_from(idle, false), Client.replay_from(running, false), Client.replay_from(running, true)],
    [9, 4, 9],
  )

  try Test.eq((try Client.new_session(none, some("m"), none, none)).cwd, try Path.cwd())
  try Test.eq((try Client.new_session(some("/w"), none, none, none)).cwd, "/w")
  try Test.eq([Client.compacted(true), Client.compacted(false)], ["compacted", "nothing to compact yet"])

  Test.eq(Client.thinking(running.with(effort: some("high"))), "thinking high")
end

# The backend of a test fails every call it does not replace, as an unreachable server, and its stream ends at once.
def test_an_unreachable_backend_fails_and_ends() -> Result[Void]
  backend = Client.unreachable_backend()
  try Test.eq(error_kind_of(backend.session.call("s1")), Client.KIND_UNREACHABLE)
  told: Channel[Client.Item] = Channel.new(1)
  Task.await(backend.subscribe.call("s1", 0, ->(item) { told.send(item, 1000) }))
  Test.eq(told.recv(1000), ok(Client.Item.Ended("no server")))
end

# The date of an export is whole seconds in UTC, as before; a time that no year 1 to 9999 holds is no date.
def test_the_date_of_an_export_is_in_utc_whole_seconds() -> Result[Void]
  try Test.assert(dated(0).include?("started 1970-01-01T00:00:00Z."), dated(0))
  try Test.assert(dated(-1).include?("started 1969-12-31T23:59:59Z."), dated(-1))
  Test.assert(
    dated(9_223_372_036_854_775_807).include?("started at an unknown time."),
    dated(9_223_372_036_854_775_807),
  )
end

def dated(created_ms: Int) -> String = Client.markdown(sample().with(created_ms: created_ms))

def error_kind_of[T](result: Result[T]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.kind
  end
end

# The Markdown of an export: the title and date, each message under its role in a fence longer than any run of
# backticks in it, the tool calls of an answer as a list with their result, where the history was compacted, and the
# todo list. An escape or bidi character is written as its code.
def test_an_export_is_markdown_with_its_tools_and_todos() -> Result[Void]
  text = Client.markdown(sample())
  expected = [
    "# Fix it",
    "Session `s1`, started 2026-06-12T10:55:02Z.",
    "## User",
    "```\nFix it\nnow \\u001b[2J and \\u202eevil\n```",
    "- `read_file` a.txt (ok)\n- `bash` make (error)\n- `bash` sleep 9 (no result)",
    "## Assistant",
    "```\nDone.\n```",
    "*History compacted here.*",
    "## Assistant",
    "`````\nx ````\n## User\n`````",
    "## Todos",
    "- [x] Write the test\n- [ ] Fix the bug (in progress)\n- [ ] Ship",
  ]

  Test.eq(text, expected.join("\n\n") + "\n")
end

# The file is made 0600 at `ID.md` by default, `~` is the home folder. A path that exists is refused unless --force,
# which replaces only a file, in one step and 0600; a link, even one to nowhere, or a folder is never replaced.
def test_an_export_file_is_private_and_never_replaced_without_force() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-export-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir_private(dir)
  result = exports_to(dir)
  _ = Path.remove(dir)
  result
end

# An export over the limit of the call says so, without blaming the server; under it, the export comes whole.
def test_an_export_over_the_limit_is_too_large() -> Result[Void]
  big = Protocol.encode_session_export(
    sample().with(entries: [Protocol.ExportEntry(kind: "user", text: "x" * 1_100_000)]),
  )

  app = HTTP.app(->(_request) { ok(HTTP.Response(status: 200, headers: [], body: big.bytes)) })
  listening = try HTTP.serve("127.0.0.1", 0, app)
  server = Http.Server(url: "http://127.0.0.1:#{HTTP.local_port(listening)}", token: "t")
  over = Http.exported(server, "s1", 1_048_576)
  whole = Http.exported(server, "s1")
  HTTP.close_server(listening)
  _ = HTTP.wait(listening)
  try Test.eq(
    [message_of_export(over), kind_of(over)],
    ["the export of the session is over 1 MiB", Http.KIND_TOO_LARGE],
  )

  Test.eq((try whole).entries[0].text.length, 1_100_000)
end

# The code mode a client asks for comes from --no-codemode, else FINN_CODE_MODE; when the running server's differs, one
# line says how to apply it, and nothing is said when nothing is asked or the two agree.
def test_a_code_mode_not_the_servers_is_noted() -> Result[Void]
  try Test.eq(
    [
      Client.code_mode_wanted(true, some("1")),
      Client.code_mode_wanted(false, some("0")),
      Client.code_mode_wanted(false, some("1")),
      Client.code_mode_wanted(false, none),
    ],
    [some(false), some(false), some(true), none],
  )

  status = Protocol.ServerStatus(
    pid: 1,
    version: "0",
    started_s: 0,
    sessions: 0,
    running_turns: 0,
    stopping: false,
    code_mode: some(false),
  )

  body = Protocol.encode_server_status(status)
  app = HTTP.app(->(_request) { ok(HTTP.Response(status: 200, headers: [], body: body.bytes)) })
  listening = try HTTP.serve("127.0.0.1", 0, app)
  server = Http.Server(url: "http://127.0.0.1:#{HTTP.local_port(listening)}", token: "t")
  notes = [some(true), some(false), none].map { |wanted| Client.code_mode_note(server, wanted) }
  HTTP.close_server(listening)
  _ = HTTP.wait(listening)
  try Test.eq(notes, ["the running server has code mode off; `finn server restart` applies it", "", ""])
  bare = Protocol.encode_server_status(status.with(no_worker: some(true)))
  app = HTTP.app(->(_request) { ok(HTTP.Response(status: 200, headers: [], body: bare.bytes)) })
  listening = try HTTP.serve("127.0.0.1", 0, app)
  server = Http.Server(url: "http://127.0.0.1:#{HTTP.local_port(listening)}", token: "t")
  note = Client.code_mode_note(server, some(true))
  HTTP.close_server(listening)
  _ = HTTP.wait(listening)
  Test.eq(note, "code mode isn't available on this system: there is no Monty worker for it")
end

# The display settings of the server's config are what the status says (the mouse and the clipboard in one read), and
# the defaults for a server that does not say.
def test_the_display_is_read_from_the_server_status() -> Result[Void]
  status = Protocol.ServerStatus(pid: 1, version: "0", started_s: 0, sessions: 0, running_turns: 0, stopping: false)
  setting = Protocol.ClipboardSetting(provider: "command", command: ["xclip"])
  layout = Protocol.StatusLine(left: ["model"], right: ["state"])
  a = try asked(status.with(mouse: some(false), clipboard: some(setting), statusline: some(layout)))
  b = try asked(status)
  try Test.eq([a.mouse, b.mouse], [false, true])
  try Test.eq([a.clipboard_known, b.clipboard_known, Http.unset().clipboard_known], [true, false, false])
  try Test.eq(a.clipboard, setting)
  try Test.eq(b.clipboard, Protocol.ClipboardSetting())
  try Test.eq([a.statusline, b.statusline], [some(layout), none])
  old = "{\"pid\":1,\"version\":\"0\",\"started_s\":0,\"sessions\":0,\"running_turns\":0,\"stopping\":false}"
  Test.eq((try Protocol.decode_server_status(old)).statusline, none)
end

def asked(reply: Protocol.ServerStatus) -> Result[Http.Display]
  body = Protocol.encode_server_status(reply)
  app = HTTP.app(->(_request) { ok(HTTP.Response(status: 200, headers: [], body: body.bytes)) })
  listening = try HTTP.serve("127.0.0.1", 0, app)
  got = Http.display(Http.Server(url: "http://127.0.0.1:#{HTTP.local_port(listening)}", token: "t"))
  HTTP.close_server(listening)
  _ = HTTP.wait(listening)
  ok(got)
end

# A max_tokens stop says the output limit it hit, when the server sent one; a max_rounds stop says the round limit;
# another stop has no note.
def test_a_max_tokens_stop_names_the_output_limit() -> Result[Void]
  cut = Protocol.TurnFinished(turn_id: "t", stop_reason: Protocol.StopReason.MaxTokens, max_tokens: some(500))
  notes = [
    Client.stop_note(cut),
    Client.stop_note(cut.with(max_tokens: none)),
    Client.stop_note(cut.with(stop_reason: Protocol.StopReason.EndTurn)),
    Client.stop_note(cut.with(stop_reason: Protocol.StopReason.MaxRounds)),
  ]

  expected = [
    "the reply hit the model's output limit (500 tokens)",
    "the reply hit the model's output limit",
    "",
    "the turn reached its limit of tool rounds",
  ]

  Test.eq(notes, expected)
end

# The event stream has no heartbeat: its body is read with no time limit (only its head has one), so a session that is
# quiet while the model thinks keeps its stream.
def test_a_quiet_event_stream_is_not_cut() -> Result[Void]
  options = Http.events_options()
  try Test.eq([options.read_timeout_ms, options.timeout_ms], [0, Http.EVENTS_HEAD_MS])
  producers: Channel[Task[Void]] = Channel.new(4)
  handler = ->(_request: HTTP.Request, _body: HTTP.RequestBody) {
    pieces: Channel[Bytes] = Channel.new(4)
    _ = producers.send(Task.spawn(-> { quiet_events(pieces) }), 0)
    headers = [HTTP.Header(name: "Content-Type", value: "text/event-stream")]
    ok(HTTP.Answer.Stream(HTTP.StreamResponse(status: 200, headers: headers, body: pieces)))
  }

  listening = try HTTP.serve("127.0.0.1", 0, handler)
  server = Http.Server(url: "http://127.0.0.1:#{HTTP.local_port(listening)}", token: "t")
  read = events_read(server)
  # The same quiet stream with a read limit under its quiet time is cut.
  url = "#{server.url}#{Protocol.events_path("s1")}"
  short = try HTTP.open("GET", url, "".bytes, [], options.with(read_timeout_ms: 500))
  cut = Task.await(short.done)
  for _ in 1..2
    task = try producers.recv(5000)
    case Task.await(task, 5000)
      Await.Done(_) -> nil
      Await.TimedOut -> return error("a quiet stream did not end")
    end
  end

  HTTP.close_server(listening)
  _ = HTTP.wait(listening)
  try Test.eq(cut.ok?, false)
  Test.eq(try read, "id: 1\ndata: {}\n\nid: 2\ndata: {}\n\n")
end

# A refreshed catalog is listed on one line, with the model names printable as every other text of the server: a
# terminal never reads an escape or a bidi control from a model slug.
def test_a_model_refresh_lists_printable_names() -> Result[Void]
  list = Protocol.ProviderList(
    provider: "chatgpt",
    providers: [
      Protocol.ProviderInfo(name: "chatgpt", api: "openai_responses", models: ["gpt#{String.from_code(27)}[2Jx"]),
    ],
  )

  body = Protocol.encode_provider_list(list)
  app = HTTP.app(->(_request) { ok(HTTP.Response(status: 200, headers: [], body: body.bytes)) })
  listening = try HTTP.serve("127.0.0.1", 0, app)
  server = Http.Server(url: "http://127.0.0.1:#{HTTP.local_port(listening)}", token: "t")
  note = Http.refresh_models(server)
  HTTP.close_server(listening)
  _ = HTTP.wait(listening)
  Test.eq(note, ok("ChatGPT models: gpt [2Jx"))
end

# A file that appears before the export is made is an error and is left as it is.
def test_an_export_never_removes_a_file_it_did_not_make() -> Result[Void]
  path = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-export-#{Random.int(0, 999_999_999)}.md"
  try File.write_text(path, "other")
  made = Export.created(path, "# Fix it\n")
  kept = File.read_text(path)
  _ = Path.remove(path)
  try Test.eq(kind_of(made), "io.exists")
  Test.eq(kept, ok("other"))
end

def kind_of[T](result: Result[T]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.kind
  end
end

def message_of_export(result: Result[Protocol.SessionExport]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.message
  end
end

def exports_to(dir: String) -> Result[Void]
  path = Client.export_path("s1", some("#{dir}/out.md"))
  try Test.eq(Client.saved(sample(), path, false), ok(path))
  try Test.eq((try File.stat(path)).mode.to_s, "384")
  again = Client.saved(sample().with(title: "Other"), path, false)
  try Test.eq(
    [message_of(again), (try File.read_text(path)).split("\n")[0]],
    ["#{path} exists: add --force to replace it", "# Fix it"],
  )

  shared = "#{dir}/shared.md"
  try File.write_text(shared, "old")
  try run("chmod", ["644", shared])
  try Test.eq(Client.saved(sample().with(title: "Other"), shared, true), ok(shared))
  try Test.eq([(try File.read_text(shared)).split("\n")[0], (try File.stat(shared)).mode.to_s], ["# Other", "384"])
  try run("ln", ["-s", path, "#{dir}/link.md"])
  try run("ln", ["-s", "#{dir}/missing.md", "#{dir}/dangling.md"])
  refused: List[String] = []
  for force in [false, true]
    for name in ["link.md", "dangling.md", "."]
      refused = refused.push(message_of(Client.saved(sample().with(title: "Other"), "#{dir}/#{name}", force)))
    end
  end

  try Test.eq(
    refused,
    [
      "#{dir}/link.md exists: add --force to replace it",
      "#{dir}/dangling.md exists: add --force to replace it",
      "#{dir}/. exists: add --force to replace it",
      "#{dir}/link.md is not a file",
      "#{dir}/dangling.md is not a file",
      "#{dir}/. is not a file",
    ],
  )

  try Test.eq((try File.read_text(path)).split("\n")[0], "# Fix it")
  try Test.eq((try Dir.list(dir)).sort, ["dangling.md", "link.md", "out.md", "shared.md"])
  home = System.env("HOME").unwrap_or("")
  Test.eq([Client.export_path("s1", none), Client.export_path("s1", some("~/a b.md"))], ["s1.md", "#{home}/a b.md"])
end

def run(program: String, args: List[String]) -> Result[Void]
  process = try Process.spawn(program, args)
  code = Process.wait(process, 5000)
  Process.close(process)
  return error("#{program} failed") if try code != 0

  ok()
end

def message_of(result: Result[String]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.message
  end
end

def sample() -> Protocol.SessionExport
  Protocol.SessionExport(
    id: "s1",
    title: "Fix it",
    created_ms: 1_781_261_702_345,
    entries: [
      Protocol.ExportEntry(
        kind: "user",
        text: "Fix it\nnow #{String.from_code(0x1B)}[2J and #{String.from_code(0x202E)}evil",
      ),
      Protocol.ExportEntry(kind: "tool", tool: "read_file", text: "a.txt", ok: some(true)),
      Protocol.ExportEntry(kind: "tool", tool: "bash", text: "make", ok: some(false)),
      Protocol.ExportEntry(kind: "tool", tool: "bash", text: "sleep 9"),
      Protocol.ExportEntry(kind: "assistant", text: "Done."),
      Protocol.ExportEntry(kind: "compaction", text: ""),
      Protocol.ExportEntry(kind: "assistant", text: "x ````\n## User"),
    ],
    todos: [
      Protocol.Todo(content: "Write the test", status: "completed"),
      Protocol.Todo(content: "Fix the bug", status: "in_progress"),
      Protocol.Todo(content: "Ship", status: "pending"),
    ],
  )
end

# A client names a profile other than the built-in `build`, then the server's warnings about it, printable.
def test_the_lines_of_a_profile() -> Result[Void]
  plan = Protocol.Profile(name: "plan", source: "built-in")
  broken = Protocol.Profile(name: "x", source: "", warnings: ["x.md: bad#{String.from_code(27)}[2J"])
  try Test.eq(Client.profile_lines(some(Protocol.Profile(name: "build", source: "built-in"))), [])
  try Test.eq(Client.profile_lines(some(plan)), ["profile plan (built-in)"])
  Test.eq(Client.profile_lines(some(broken)), ["profile x (does not load)", "warning: x.md: bad [2J"])
end

# `/rename` takes the rest of the line as the title and refuses what the server would: no title, or a bad one.
def test_the_rename_command_checks_the_title() -> Result[Void]
  try Test.eq(Client.parse_command("/rename Fix the login"), some(ok(Client.Command.Rename("Fix the login"))))
  try Test.assert(Client.parse_command("/rename").map { |parsed| not parsed.ok? }.unwrap_or(false), "no title")
  long = Client.parse_command("/rename #{"x" * 201}")
  Test.assert(long.map { |parsed| not parsed.ok? }.unwrap_or(false), "a long title")
end

# `/profile` with a name changes the profile, alone lists them: `*` before the session's, and why one does not load.
def test_the_profile_command_and_listing() -> Result[Void]
  try Test.eq(Client.parse_command("/profile plan"), some(ok(Client.Command.Profile(some("plan")))))
  try Test.eq(Client.parse_command("/profile"), some(ok(Client.Command.Profile(none))))
  list = Protocol.ProfileList(
    profiles: [
      Protocol.Profile(name: "build", source: "built-in", description: "every tool"),
      Protocol.Profile(name: "bad", source: "", warnings: ["bad.md: unknown key colour"]),
    ],
  )

  Test.eq(
    Client.profile_listing(list, "build"),
    ["* build (built-in) every tool", "  bad: does not load: bad.md: unknown key colour"],
  )
end

# The session's slash commands come after the clients' own in `/help`; one that does not load says why.
def test_the_help_lists_the_session_commands() -> Result[Void]
  list = Protocol.CommandList(
    commands: [
      Protocol.CommandInfo(name: "review", source: "user", description: "Review a change"),
      Protocol.CommandInfo(name: "bad", source: "", warnings: ["bad.md: unknown key colour"]),
    ],
  )

  lines = Client.help(Client.custom(list))
  try Test.assert(lines.include?("/review [TEXT]             Review a change"), lines.join("\n"))
  Test.assert(lines.include?("/bad [TEXT]                does not load: bad.md: unknown key colour"), lines.join("\n"))
end

def quiet_events(pieces: Channel[Bytes]) -> Void
  _ = pieces.send("id: 1\ndata: {}\n\n".bytes, 5000)
  Task.sleep(1200)
  _ = pieces.send("id: 2\ndata: {}\n\n".bytes, 5000)
  pieces.close
end

def events_read(server: Http.Server) -> Result[String]
  http = try Http.open_events(server, "s1", 0)
  text = ""
  while true
    case http.body.recv(5000)
      ok(piece) -> text = text + try String.from_bytes(piece)
      error(_) -> break if http.body.closed? and http.body.empty?
    end
  end

  ok(text)
end

# `/mcp` alone lists, with a name shows its tools, `reconnect NAME` starts it again; a bad name, or `reconnect` with no
# name, is an error. The lines say how each server runs and why one failed, the banner has the failed ones with the
# command to start them first, and a read replaces the rows of the one before without touching other warnings.
def test_mcp_commands_parse_and_their_lines_show_the_states() -> Result[Void]
  try Test.eq(Client.parse_command("/mcp"), some(ok(Client.Command.Mcp(none, false))))
  try Test.eq(Client.parse_command("/mcp fs"), some(ok(Client.Command.Mcp(some("fs"), false))))
  try Test.eq(Client.parse_command("/mcp reconnect fs"), some(ok(Client.Command.Mcp(some("fs"), true))))
  try Test.eq(Client.parse_command("/mcp reconnect").unwrap!.ok?, false)
  try Test.eq(Client.parse_command("/mcp reconnect ").unwrap!.ok?, false)
  try Test.eq(Client.parse_command("/mcp a b").unwrap!.ok?, false)
  try Test.eq(Client.parse_command("/mcp ../x").unwrap!.ok?, false)
  status = Protocol.McpStatus(
    servers: [
      Protocol.McpServer(
        name: "fs",
        scope: "user",
        transport: "stdio",
        target: "npx",
        state: "connected",
        tools: [Protocol.McpTool(name: "read", description: "Reads a file\nmore")],
      ),
      Protocol.McpServer(
        name: "web",
        scope: "project",
        transport: "http",
        target: "https://h.example",
        state: "failed",
        error: "no answer",
      ),
    ],
  )

  try Test.eq(
    Client.mcp_listing(status),
    [
      "fs (user, stdio npx): connected, 1 tools",
      "web (project, http https://h.example): failed: no answer (/mcp reconnect web)",
    ],
  )

  try Test.eq(Client.mcp_tools(status, "fs")[1], "  mcp__fs__read: Reads a file")
  try Test.eq(Client.mcp_tools(status, "none")[0].start_with?("no MCP server named none"), true)
  try Test.eq(Client.mcp_failures(status), ["/mcp reconnect web: mcp web failed: no answer"])
  later = Protocol.McpStatus(servers: [status.servers[0]])
  row = "/mcp reconnect web: mcp web failed: no answer"
  own = "mcp web left out: no answer"
  other = "mcp fs left out: it was slow"
  once = Client.mcp_banner(["3 warnings", own, other], status)
  try Test.eq(once, ["3 warnings", other, row])
  try Test.eq(Client.mcp_banner(once, status), once)
  Test.eq(Client.mcp_banner(once, later), ["3 warnings", other])
end

# Without `/proc/self/cmdline` (such as on macOS), the default server command falls back to `System.program_name()`
# and `AGENTICA` (or `agentica` on PATH) instead of failing with a missing-file error.
def test_default_command_falls_back_without_proc_cmdline() -> Result[Void]
  root = try Path.resolve("..")
  main = "#{root}/tui_client/main.agc"
  core = "#{root}/core/main.agc"
  missing_proc = "/nonexistent/proc/self/cmdline"
  try Test.eq(
    Discovery.default_command_from("tui_client/main.agc", missing_proc, main, ""),
    ok(["agentica", core, "serve"]),
  )

  try Test.eq(
    Discovery.default_command_from("tui_client/main.agc", missing_proc, main, "/opt/bin/agentica"),
    ok(["/opt/bin/agentica", core, "serve"]),
  )

  case Discovery.default_command_from("tui_client/main.agc", missing_proc, "/tmp/other/main.agc", "")
    ok(cmd) -> error("expected no_command, got #{cmd}")
    error(e) -> Test.eq(e.kind, Client.KIND_SERVER)
  end
end

# The `@` words that name image files: punctuation around the name is not part of it unless the file with that name
# exists; a file that is not an image, not there or named twice gives no image or one.
def test_image_mentions_read_the_files_that_the_words_name() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-mentions-#{System.pid}"
  try Dir.mkdir_private(dir)
  for name in ["photo.png", "odd.png?", "notes.md"]
    try File.write_text("#{dir}/#{name}", name)
  end

  text = "see (@photo.png), @odd.png? @photo.png @notes.md @gone.png x@photo.png"
  names = Client.image_mentions(text, dir).map { |image| image.name.unwrap_or("") }
  large = ["1.png", "2.png", "3.png", "4.png", "5.png"]
  for name in large
    for _part in 0...3
      try File.append_text("#{dir}/#{name}", "x" * 1_000_000)
    end
  end

  fitting = Client.image_mentions(large.map { |name| "@#{name}" }.join(" "), dir).map { |image| image.name }
  _ = Path.remove(dir)
  try Test.eq(fitting, large.take(4).map { |name| some(name) })
  Test.eq(names, ["photo.png", "odd.png?"])
end
