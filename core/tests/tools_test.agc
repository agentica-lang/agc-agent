import Approval from "../src/approval/approval"
import Extension from "../src/approval/extension"
import Permissions from "../src/approval/permissions"
import Diff from "../src/tools/diff"
import Search from "../src/tools/search"
import Tools from "../src/tools/tools"

struct Setup
  base: String
  root: String
  outside: String
  ctx: Tools.Context
  rules: Approval.Rules
end

struct Case
  rules: Extension.Approvals
  tool: String
  input: JSON.Value
  want: String
end

def fake_env(name: String) -> Result[String]
  case name
    "PATH" -> System.env("PATH")
    "HOME" -> ok("/home/tester")
    "OPENAI_API_KEY" -> ok("sk-secret-key")
    "FINN_SERVER_JSON" -> ok("/state/server.json")
    _ -> error("not set")
  end
end

def link(target: String, path: String) -> Result[Void]
  process = try Process.spawn("ln", ["-s", target, path])
  code = try Process.wait(process, 5000)
  return error("ln failed") if code != 0

  ok()
end

# A session folder `work` with a file, a folder and a .git, next to a folder `outside` with a secret.
def setup() -> Result[Setup] = setup_with([], [])

def setup_with(allow: List[String], deny: List[String], confine: Bool = true) -> Result[Setup]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  base = "#{tmp}/agc-tools-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(base)
  base = try Path.real(base)
  root = "#{base}/work"
  outside = "#{base}/outside"
  try Dir.mkdir("#{root}/sub")
  try Dir.mkdir("#{root}/.git")
  try Dir.mkdir(outside)
  try File.write_text("#{root}/a.txt", "one\ntwo\nthree\nfour\n")
  try File.write_text("#{root}/sub/b.txt", "needle in sub\n")
  try File.write_text("#{root}/.git/config", "needle in git\n")
  try File.write_text("#{outside}/secret.txt", "needle outside\n")
  try File.write_text("#{root}/blob.bin", "needle#{String.from_code(0)}binary")
  try link("#{outside}/secret.txt", "#{root}/secret_link")
  try link(outside, "#{root}/out_dir")
  try link("#{outside}/new.txt", "#{root}/dangling")
  try link("#{root}/a.txt", "#{root}/inside_link")
  rules = try Approval.parse_rules(allow.map { |r| "allow #{r}" } + deny.map { |r| "deny #{r}" })
  ctx = (try Tools.context(root, &fake_env, confine)).with(
    hidden: some(->(path: String) { Approval.read_denied?(rules, path) }),
  )

  ok(Setup(base: base, root: root, outside: outside, ctx: ctx, rules: rules))
end

def verdict(s: Setup, name: String, input: JSON.Value) -> Tools.Verdict = Approval.verdict(s.rules, s.ctx, name, input)

def call(s: Setup, name: String, fields: Map[String, String]) -> Tools.Output
  Tools.run(s.ctx, name, JSON.from(fields))
end

def raw(s: Setup, name: String, json: String) -> Tools.Output = Tools.run(s.ctx, name, JSON.parse(json).unwrap!)

def refused(out: Tools.Output) -> Result[Void] = Test.assert(out.is_error, "expected an error, got: #{out.text}")

def done(s: Setup) -> Result[Void]
  try Path.remove(s.base)
  ok()
end

def test_read_file_reads_inside_and_refuses_every_way_out() -> Result[Void]
  s = try setup()
  try Test.eq(call(s, "read_file", {"path": "a.txt"}), Tools.Output(text: "one\ntwo\nthree\nfour\n", is_error: false))
  try Test.eq(raw(s, "read_file", "{\"path\": \"a.txt\", \"offset\": 1, \"limit\": 2}").text, "two\nthree")
  try Test.eq(call(s, "read_file", {"path": "inside_link"}).is_error, false)
  try File.write_text("#{s.root}/crlf.txt", "a\r\nb\r\n")
  try Test.eq(call(s, "read_file", {"path": "crlf.txt"}).text, "a\r\nb\r\n")
  nulls = raw(s, "read_file", "{\"path\": \"a.txt\", \"offset\": null, \"limit\": null}")
  try Test.eq(nulls.text, "one\ntwo\nthree\nfour\n")
  try refused(call(s, "read_file", {"path": "../outside/secret.txt"}))
  try refused(call(s, "read_file", {"path": "sub/../../outside/secret.txt"}))
  try refused(call(s, "read_file", {"path": "#{s.outside}/secret.txt"}))
  try refused(call(s, "read_file", {"path": "secret_link"}))
  try refused(call(s, "read_file", {"path": "out_dir/secret.txt"}))
  try refused(call(s, "read_file", {"path": "dangling"}))
  try refused(call(s, "read_file", {"path": "/etc/passwd"}))
  try refused(call(s, "read_file", {"path": "missing.txt"}))
  try refused(call(s, "read_file", {"path": "sub"}))
  done(s)
end

# With the confinement off (the default of the server), the file tools reach any path, and the deny rules still refuse.
def test_the_file_tools_reach_any_path_when_the_confinement_is_off() -> Result[Void]
  s = try setup_with([], ["read_file(*secret.txt)", "write_file(*/denied.txt)"], false)
  try File.write_text("#{s.outside}/open.txt", "open outside\n")
  try Test.eq(call(s, "read_file", {"path": "../outside/open.txt"}).text, "open outside\n")
  try Test.eq(call(s, "read_file", {"path": "#{s.outside}/open.txt"}).text, "open outside\n")
  try Test.eq(call(s, "read_file", {"path": "out_dir/open.txt"}).text, "open outside\n")
  try Test.eq(call(s, "write_file", {"path": "../outside/deep/w.txt", "content": "x"}).is_error, false)
  try Test.eq(File.read_text("#{s.outside}/deep/w.txt"), ok("x"))
  edited = call(s, "edit_file", {"path": "../outside/open.txt", "old_string": "open", "new_string": "shut"})
  try Test.eq(edited.is_error, false)
  try Test.eq(File.read_text("#{s.outside}/open.txt"), ok("shut outside\n"))
  try Test.assert(call(s, "grep", {"pattern": "shut", "path": "../outside"}).text.include?("shut outside"), "grep")
  try Test.assert(call(s, "glob", {"pattern": "**/*.txt", "path": "../outside"}).text.include?("open.txt"), "glob")
  verdict = Approval.verdict(s.rules, s.ctx, "read_file", JSON.from({"path": "#{s.outside}/secret.txt"}))
  try Test.eq(verdict, Tools.Verdict.Deny)
  denied = Approval.verdict(s.rules, s.ctx, "write_file", JSON.from({"path": "../outside/denied.txt", "content": ""}))
  try Test.eq(denied, Tools.Verdict.Deny)
  try refused(call(s, "read_file", {"path": "../outside/missing.txt"}))
  done(s)
end

# With the confinement off, a file tool that reaches outside the session folder is an `external_directory(FOLDER/*)`
# too: with no rule it asks (a read as well), an allow rule of the folder lets it run, a deny rule refuses, and the
# accept-edits mode runs only the writes inside the folder.
def test_a_file_tool_outside_the_folder_asks_like_bash_does() -> Result[Void]
  s = try setup_with([], [], false)
  rules = Approval.Rules(all: [])
  outside = "#{s.outside}/secret.txt"
  verdict = ->(tool: String, fields: Map[String, String]) { Approval.verdict(rules, s.ctx, tool, JSON.from(fields)) }
  try Test.eq(verdict.call("read_file", {"path": outside}), Tools.Verdict.Ask)
  try Test.eq(verdict.call("grep", {"pattern": "x", "path": s.outside}), Tools.Verdict.Ask)
  try Test.eq(verdict.call("glob", {"pattern": "*", "path": s.outside}), Tools.Verdict.Ask)
  try Test.eq(verdict.call("write_file", {"path": "../outside/n.txt", "content": ""}), Tools.Verdict.Ask)
  try Test.eq(verdict.call("read_file", {"path": "a.txt"}), Tools.Verdict.Allow)
  try Test.eq(verdict.call("read_file", {"path": "secret_link"}), Tools.Verdict.Ask)
  try Test.eq(verdict.call("read_file", {"path": "../outside/secret.txt"}), Tools.Verdict.Ask)
  try Test.eq(verdict.call("grep", {"pattern": "x", "path": "out_dir"}), Tools.Verdict.Ask)
  # The folders of the skills are read as part of the session, never written.
  skills = s.ctx.with(read_roots: [s.outside])
  skill_call = ->(tool: String, fields: Map[String, String]) {
    Approval.verdict(rules, skills, tool, JSON.from(fields))
  }

  try Test.eq(skill_call.call("read_file", {"path": outside}), Tools.Verdict.Allow)
  try Test.eq(skill_call.call("grep", {"pattern": "x", "path": s.outside}), Tools.Verdict.Allow)
  try Test.eq(skill_call.call("write_file", {"path": outside, "content": ""}), Tools.Verdict.Ask)
  try Test.eq(skill_call.call("edit_file", {"path": outside, "old_string": "a", "new_string": "b"}), Tools.Verdict.Ask)
  allowed = try Approval.parse_rules(["allow external_directory(#{s.outside}/*)"])
  denied = try Approval.parse_rules([
    "allow external_directory(#{s.outside}/*)",
    "deny external_directory(#{s.outside}/*)",
  ])

  try Test.eq(Approval.verdict(allowed, s.ctx, "read_file", JSON.from({"path": outside})), Tools.Verdict.Allow)
  try Test.eq(Approval.verdict(denied, s.ctx, "read_file", JSON.from({"path": outside})), Tools.Verdict.Deny)
  edits = Permissions.Allows(accept_edits: true)
  try Test.eq(Permissions.allows?(edits, rules, s.root, "write_file", "sub/b.txt"), true)
  try Test.eq(Permissions.allows?(edits, rules, s.root, "write_file", "#{s.outside}/n.txt"), false)
  try Test.eq(Permissions.allows?(edits, rules, s.root, "apply_patch", "sub/b.txt, #{s.outside}/n.txt"), false)
  done(s)
end

# A deny rule beats an outside path, also one written with `~`.
def test_deny_rules_and_the_defaults_cover_paths_outside_the_folder() -> Result[Void]
  s = try setup_with([], ["read_file(~/.ssh/*)"], false)
  home = System.env("HOME").unwrap_or("/root")
  try Test.eq(
    Approval.verdict(s.rules, s.ctx, "read_file", JSON.from({"path": "#{home}/.ssh/id_rsa"})),
    Tools.Verdict.Deny,
  )

  done(s)
end

# Finn's own files are denied by their absolute path, also to a session that sits in their parent folder and names them
# relative to it; the state folder, a `FINN_CONFIG` file and the real path of a linked folder are covered, and an
# allow rule
# of the config that comes after lifts it.
def test_the_defaults_deny_finn_files_whatever_the_session_folder() -> Result[Void]
  s = try setup_with([], [], false)
  config = "#{s.base}/config"
  try Dir.mkdir("#{s.base}/state")
  try Dir.mkdir_private(config)
  try Dir.mkdir_private("#{config}/finn")
  try File.write_text("#{config}/finn/auth.json", "{}")
  try File.write_text("#{config}/finn/notes.txt", "x")
  try link("#{config}/finn", "#{s.base}/linked")
  secrets = Approval.finn_denies(["#{config}/finn", "#{s.base}/state", "#{s.base}/linked"], ["#{s.base}/mine.json"])
  base = try Approval.parse_rules(Approval.DEFAULTS)
  defaults = Approval.Rules(all: base.all + secrets)
  later = Approval.Rules(all: defaults.all + (try Approval.parse_rules(["allow read_file(*finn/auth.json)"])).all)
  ctx = try Tools.context(config, &fake_env, false)
  in_config = defaults.with(root: config)
  read = ->(rules: Approval.Rules, path: String) {
    Approval.verdict(rules, ctx, "read_file", JSON.from({"path": path}))
  }

  try Test.eq(read.call(in_config, "finn/auth.json"), Tools.Verdict.Deny)
  try Test.eq(read.call(in_config, "#{config}/finn/auth.json"), Tools.Verdict.Deny)
  try Test.eq(read.call(in_config, "#{s.base}/state/server.json"), Tools.Verdict.Deny)
  try Test.eq(read.call(in_config, "#{s.base}/linked/auth.json"), Tools.Verdict.Deny)
  try Test.eq(read.call(in_config, "#{s.base}/mine.json"), Tools.Verdict.Deny)
  try Test.eq(read.call(in_config, "finn/notes.txt") == Tools.Verdict.Deny, false)
  written = Approval.verdict(in_config, ctx, "write_file", JSON.from({"path": "finn/config.json", "content": ""}))

  try Test.eq(written, Tools.Verdict.Deny)
  try Test.eq(read.call(later.with(root: config), "finn/auth.json"), Tools.Verdict.Allow)
  # From a session folder elsewhere, the file is outside it: lifted from the deny, it asks as any outside path does.
  elsewhere = Approval.verdict(
    later.with(root: s.root),
    s.ctx,
    "read_file",
    JSON.from({"path": "#{config}/finn/auth.json"}),
  )

  try Test.eq(elsewhere, Tools.Verdict.Ask)
  done(s)
end

# A walk from `/` names `/proc`, not `//proc`, so it is skipped, and a deny rule of an absolute path hides the files it
# lists: the joined path is the one the rule sees.
def test_a_walk_from_the_root_joins_paths_with_one_slash() -> Result[Void]
  s = try setup_with([], ["read_file(/home/u/.ssh/*)"], false)
  try Test.eq(
    [Search.child("/", "proc"), Search.child("/home", "u"), Search.child("", "a")],
    ["/proc", "/home/u", "a"],
  )

  try Test.eq([Search.skipped?(Search.child("/", "proc")), Search.skipped?(Search.child("/", "home"))], [true, false])
  shown = Search.readable(s.ctx, "/", ["home/u/.ssh/id_rsa", "home/u/notes.txt"])
  try Test.eq(shown, ["home/u/notes.txt"])
  done(s)
end

# The extension of a session in the parent of the config folder, with the generated denies and the asking off:
# a relative
# `finn/auth.json` is denied to every file tool, a patch and a `glob`, and its listing hides it.
def test_the_extension_denies_finn_files_named_relative_to_the_session_folder() -> Result[Void]
  s = try setup_with([], [], false)
  config = "#{s.base}/config"
  try Dir.mkdir_private(config)
  try Dir.mkdir_private("#{config}/finn")
  try File.write_text("#{config}/finn/auth.json", "{}")
  base = try Approval.parse_rules(Approval.DEFAULTS)
  rules = Approval.Rules(all: base.all + Approval.finn_denies(["#{config}/finn"], []))
  approvals = try Extension.open(rules, config, false, false)
  ctx = try Tools.context(config, &fake_env, false)
  patch = JSON.object({"input": JSON.from("*** Begin Patch\n*** Update File: finn/auth.json\n-{}\n+x\n*** End Patch")})
  verdicts = [
    Extension.verdict(approvals, ctx, "read_file", JSON.from({"path": "finn/auth.json"})),
    Extension.verdict(approvals, ctx, "write_file", JSON.from({"path": "finn/auth.json", "content": ""})),
    Extension.verdict(
      approvals,
      ctx,
      "edit_file",
      JSON.from({"path": "finn/auth.json", "old_string": "{", "new_string": "["}),
    ),
    Extension.verdict(approvals, ctx, "apply_patch", patch),
  ]

  try Test.eq(verdicts, [Tools.Verdict.Deny, Tools.Verdict.Deny, Tools.Verdict.Deny, Tools.Verdict.Deny])
  try Test.eq([Extension.gated?(approvals), Extension.hidden?(approvals, "finn/auth.json")], [true, true])
  # A rule of an absolute path joins the session folder for the tools of a path only: not for a command.
  commands = try Approval.parse_rules(["allow bash(#{s.root}/*)", "deny bash(/*)"])
  try Test.eq(Approval.evaluate(commands.with(root: s.root), "bash", "rm -rf x"), none)
  done(s)
end

def test_write_file_creates_and_never_writes_outside() -> Result[Void]
  s = try setup()
  made = call(s, "write_file", {"path": "new/deep/c.txt", "content": "hello"})
  try Test.eq(made.is_error, false)
  try Test.eq(File.read_text("#{s.root}/new/deep/c.txt"), ok("hello"))
  try Test.eq(call(s, "write_file", {"path": "new/deep/c.txt", "content": "again"}).is_error, false)
  try Test.eq(File.read_text("#{s.root}/new/deep/c.txt"), ok("again"))

  try refused(call(s, "write_file", {"path": "../outside/w.txt", "content": "x"}))
  try refused(call(s, "write_file", {"path": "fresh/../../outside/w.txt", "content": "x"}))
  try refused(call(s, "write_file", {"path": "out_dir/w.txt", "content": "x"}))
  try refused(call(s, "write_file", {"path": "dangling", "content": "x"}))
  try refused(call(s, "write_file", {"path": "secret_link", "content": "x"}))
  try refused(call(s, "write_file", {"path": "#{s.outside}/w.txt", "content": "x"}))
  try Test.eq(Dir.list(s.outside), ok(["secret.txt"]))
  try Test.eq(File.read_text("#{s.outside}/secret.txt"), ok("needle outside\n"))
  done(s)
end

# The approval of an edit marks every old line `-` and every new line `+`, so a bare "-" in the old text reads as text.
def test_edit_detail_marks_each_line() -> Result[Void]
  input = JSON.from({"path": "a.py", "old_string": "-", "new_string": "  return a + b\n"})
  Test.eq(Tools.detail("edit_file", input), "- -\n+   return a + b\n+ ")
end

def test_edit_file_replaces_exactly() -> Result[Void]
  s = try setup()
  try Test.eq(call(s, "edit_file", {"path": "a.txt", "old_string": "two", "new_string": "2"}).is_error, false)
  try Test.eq(File.read_text("#{s.root}/a.txt"), ok("one\n2\nthree\nfour\n"))
  try refused(call(s, "edit_file", {"path": "a.txt", "old_string": "zzz", "new_string": "y"}))
  try File.write_text("#{s.root}/dup.txt", "x x x")
  try refused(call(s, "edit_file", {"path": "dup.txt", "old_string": "x", "new_string": "y"}))
  try Test.eq(File.read_text("#{s.root}/dup.txt"), ok("x x x"))
  all = raw(
    s,
    "edit_file",
    "{\"path\": \"dup.txt\", \"old_string\": \"x\", \"new_string\": \"y\", \"replace_all\": true}",
  )

  try Test.eq(all.is_error, false)
  try Test.eq(File.read_text("#{s.root}/dup.txt"), ok("y y y"))
  try refused(call(s, "edit_file", {"path": "secret_link", "old_string": "needle", "new_string": "x"}))
  try refused(call(s, "edit_file", {"path": "../outside/secret.txt", "old_string": "needle", "new_string": "x"}))
  try Test.eq(File.read_text("#{s.outside}/secret.txt"), ok("needle outside\n"))
  done(s)
end

def test_glob_and_grep_skip_git_binaries_and_every_link() -> Result[Void]
  s = try setup()
  try Test.eq(call(s, "glob", {"pattern": "**/*.txt"}).text, "a.txt\nsub/b.txt")
  try Test.eq(call(s, "glob", {"pattern": "*.txt"}).text, "a.txt")
  try Test.eq(call(s, "glob", {"pattern": "**/*.txt", "path": "sub"}).text, "sub/b.txt")
  try Test.eq(call(s, "grep", {"pattern": "needle"}).text, "sub/b.txt:1:needle in sub")
  try Test.eq(call(s, "grep", {"pattern": "^t", "glob": "*.txt"}).text, "a.txt:2:two\na.txt:3:three")
  try Test.eq(call(s, "grep", {"pattern": "nothing here"}).text, "no matches")
  try refused(call(s, "grep", {"pattern": "("}))
  try refused(call(s, "glob", {"pattern": "**", "path": "out_dir"}))
  try refused(call(s, "grep", {"pattern": "needle", "path": "../outside"}))
  try refused(call(s, "glob", {"pattern": "*", "path": "a.txt"}))
  done(s)
end

def test_bash_runs_in_the_folder_with_a_clean_environment() -> Result[Void]
  s = try setup()
  try Test.eq(call(s, "bash", {"command": "pwd"}).text, "#{s.root}\n")
  try Test.eq(call(s, "bash", {"command": "echo out; echo err >&2"}).text, "out\n\n[stderr]\nerr\n")
  failed = call(s, "bash", {"command": "echo partial; exit 3"})
  try Test.eq(failed, Tools.Output(text: "exit code 3\npartial\n", is_error: true))

  env = call(s, "bash", {"command": "env"})
  try Test.eq(env.is_error, false)
  try Test.assert(env.text.include?("HOME=/home/tester"), "HOME is kept")
  try Test.assert(not env.text.include?("sk-secret-key"), "the provider key reached bash")
  try Test.assert(not env.text.include?("server.json"), "the path of server.json reached bash")

  # stdin is closed, so `cat` ends at once instead of waiting for input.
  try Test.eq(raw(s, "bash", "{\"command\": \"cat\", \"timeout_ms\": 5000}"), Tools.Output(text: "", is_error: false))
  long = call(s, "bash", {"command": "head -c 40000 /dev/zero | tr '\\0' a"})
  try Test.assert(long.text.include?("[output cut"), "a long output is cut")
  try refused(raw(s, "bash", "{\"command\": \"true\", \"timeout_ms\": 700000}"))
  done(s)
end

def test_bash_gets_only_the_kept_variables_of_the_real_environment() -> Result[Void]
  # `make unit` puts AGC_TEST_SECRET in the environment of the test process; `env -i` keeps it out of bash.
  secret = System.env("AGC_TEST_SECRET").unwrap_or("")
  try Test.assert(secret != "", "run the tests through make unit, which sets AGC_TEST_SECRET")
  s = try setup()
  env = call(s, "bash", {"command": "env"})
  try Test.eq(env.is_error, false)
  try Test.assert(not env.text.include?(secret), "a variable of the server reached bash")
  kept = ["PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "TMPDIR", "TZ", "SHELL"]
  allowed = kept + ["PWD", "SHLVL", "_", "OLDPWD"]
  lines = env.text.split("\n").select { |text| text.include?("=") }
  for line in lines
    name = line.split("=").first
    try Test.assert(allowed.include?(name), "bash got the variable #{name}")
  end

  done(s)
end

def test_bash_timeout_kills_the_whole_process_group() -> Result[Void]
  s = try setup()
  started = Time.monotonic_ms()
  out = raw(s, "bash", "{\"command\": \"sleep 60 & echo $!; wait\", \"timeout_ms\": 500}")
  try Test.assert(Time.monotonic_ms() - started < 10000, "the timeout did not end the command")
  try refused(out)
  try Test.assert(out.text.include?("timed out"), "the error says it timed out")
  pid = out.text.split("\n").select { |line| line.to_i.ok? }.first
  probe = try Process.spawn("sh", ["-c", "sleep 0.3; kill -0 #{pid}"])
  try Test.eq(Process.wait(probe, 5000), ok(1))
  done(s)
end

# A background command is judged like a normal one: the same deny rule refuses it.
def test_a_deny_rule_refuses_a_background_command_like_a_normal_one() -> Result[Void]
  s = try setup_with([], ["bash(rm *)"])
  normal = JSON.parse("{\"command\": \"rm -rf x\"}").unwrap!
  background = JSON.parse("{\"command\": \"rm -rf x\", \"background\": true}").unwrap!
  try Test.eq(verdict(s, "bash", normal), Tools.Verdict.Deny)
  try Test.eq(verdict(s, "bash", background), Tools.Verdict.Deny)
  done(s)
end

def test_a_change_under_git_always_asks() -> Result[Void]
  rules = try Approval.parse_rules(["allow write_file(*)", "allow edit_file(*)", "deny write_file(.git/hooks/*)"])
  try Test.eq(Approval.decide_one(rules, "write_file", "a.txt", true), Tools.Verdict.Allow)
  try Test.eq(Approval.decide_one(rules, "write_file", ".git/config", true), Tools.Verdict.Ask)
  try Test.eq(Approval.decide_one(rules, "edit_file", "sub/.git/config", true), Tools.Verdict.Ask)
  try Test.eq(Approval.decide_one(rules, "write_file", ".GIT/config", true), Tools.Verdict.Ask)
  try Test.eq(Approval.decide_one(rules, "write_file", ".git./config", true), Tools.Verdict.Ask)
  try Test.eq(Approval.decide_one(rules, "edit_file", "sub/.Git../hooks/x", true), Tools.Verdict.Ask)
  try Test.eq(Approval.decide_one(rules, "write_file", ".git/hooks/pre-commit", true), Tools.Verdict.Deny)
  Test.eq(Approval.decide_one(rules, "write_file", ".github/ci.yml", true), Tools.Verdict.Allow)
end

def write(path: String) -> JSON.Value = JSON.from({"path": path, "content": ""})

def edit(path: String) -> JSON.Value = JSON.from({"path": path, "old_string": "a", "new_string": "b"})

def test_verdicts_follow_the_defaults_and_judge_the_real_path() -> Result[Void]
  s = try setup_with(["write_file(sub/*)", "bash(git status*)"], [])
  try Test.eq(verdict(s, "read_file", JSON.from({"path": "a.txt"})), Tools.Verdict.Allow)
  try Test.eq(verdict(s, "glob", JSON.from({"pattern": "*"})), Tools.Verdict.Allow)
  try Test.eq(verdict(s, "grep", JSON.from({"pattern": "x"})), Tools.Verdict.Allow)
  try Test.eq(verdict(s, "write_file", write("a.txt")), Tools.Verdict.Ask)
  try Test.eq(verdict(s, "edit_file", edit("a.txt")), Tools.Verdict.Ask)
  # Bash asks unless an allow rule matches: a command that only reads too.
  for command in ["ls", "ls > out", "cat a.txt", "grep -n one a.txt sub/b.txt"]
    try Test.eq([command, verdict(s, "bash", JSON.from({"command": command})).inspect], [command, "Verdict.Ask"])
  end

  try Test.eq(verdict(s, "nope", JSON.from({"path": "a.txt"})), Tools.Verdict.Deny)

  try Test.eq(verdict(s, "write_file", write("sub/x.txt")), Tools.Verdict.Allow)

  try Test.eq(verdict(s, "write_file", write("sub/../a.txt")), Tools.Verdict.Ask)

  try Test.eq(verdict(s, "write_file", write("inside_link")), Tools.Verdict.Ask)

  try Test.eq(verdict(s, "bash", JSON.from({"command": "git status; rm x"})), Tools.Verdict.Ask)
  try Test.eq(verdict(s, "bash", JSON.from({"command": " git status "})), Tools.Verdict.Allow)
  done(s)
end

def sh(rules: Extension.Approvals, command: String, want: String) -> Case
  row(rules, "bash", JSON.from({"command": command}), want)
end

def row(rules: Extension.Approvals, tool: String, input: JSON.Value, want: String) -> Case
  Case(rules: rules, tool: tool, input: input, want: want)
end

# With the approvals on and no rules of the user, the usual work runs and the risky calls ask; a project's `ask` still
# wins over the broad allows, its `allow` never over an ask of the defaults; the user's `ask` lines bring back the old
# behaviour; with the approvals off nothing asks.
def test_the_defaults_ask_only_for_the_risky_calls() -> Result[Void]
  s = try setup_with([], [], false)
  try Dir.mkdir("#{s.root}/.finn")
  project = "{\"permission\": [\"ask bash(npm publish *)\", \"allow bash(rm *)\", \"allow bash(sudo *)\"]}"
  try File.write_text("#{s.root}/.finn/config.json", project)
  nothing = Approval.Rules(all: [])
  open = try Extension.open(nothing, s.root, true, true)
  bare = try Extension.open(nothing, s.root, false, true)
  old = try Approval.parse_rules(["ask bash(*)", "ask write_file", "ask edit_file", "ask apply_patch"])
  asking = try Extension.open(old, s.root, false, true)
  off = try Extension.open(nothing, s.root, true, false)
  patch = JSON.from({"input": "*** Begin Patch\n*** Add File: n.txt\n+x\n*** End Patch"})
  fetch = JSON.from({"url": "https://example.com/a"})
  rows = [
    row(bare, "write_file", write("sub/x.txt"), "Allow"),
    row(bare, "edit_file", edit("a.txt"), "Allow"),
    row(bare, "apply_patch", patch, "Allow"),
    sh(bare, "ls", "Allow"),
    sh(bare, "git status", "Allow"),
    sh(bare, "npm test", "Allow"),
    sh(bare, "echo hi > f", "Allow"),
    sh(bare, "rm x", "Ask"),
    sh(bare, "ls; rm x", "Ask"),
    sh(bare, "sudo ls", "Ask"),
    sh(bare, "git push", "Ask"),
    sh(bare, "git push origin main", "Ask"),
    sh(bare, "cat .env", "Ask"),
    sh(bare, "cat ../outside/secret.txt", "Ask"),
    sh(bare, "ls /etc", "Allow"),
    sh(bare, "echo x > /etc/foo", "Allow"),
    sh(bare, "git commit -m x", "Allow"),
    sh(bare, "cat .gitignore", "Allow"),
    sh(bare, "ls .github/", "Allow"),
    sh(bare, "cat .git/HEAD", "Ask"),
    sh(bare, "echo x > .git/hooks/pre-commit", "Ask"),
    sh(bare, "echo hi; echo x >> .git/hooks/h", "Ask"),
    sh(bare, "cp x .git/hooks/h", "Ask"),
    sh(bare, "tee .finn/config.json < x", "Ask"),
    sh(bare, "sed -i s/a/b/ .finn/config.json", "Ask"),
    sh(bare, "cat #{s.root}/.finn/worktrees/w1/a.txt", "Allow"),
    sh(bare, "rm #{s.root}/.finn/worktrees/w1/a.txt", "Ask"),
    sh(bare, "echo x > .finn/worktrees/w1/.git/h", "Ask"),
    sh(bare, "cd #{s.outside}", "Ask"),
    sh(bare, "echo `echo \\`ls\\``", "Ask"),
    row(bare, "write_file", write(".git/config"), "Ask"),
    row(bare, "write_file", write(".finn/config.json"), "Ask"),
    row(bare, "write_file", write("#{s.outside}/n.txt"), "Ask"),
    row(bare, "edit_file", edit("#{s.outside}/secret.txt"), "Ask"),
    row(bare, "read_file", JSON.from({"path": ".env"}), "Ask"),
    row(bare, "read_file", JSON.from({"path": "#{s.outside}/secret.txt"}), "Ask"),
    row(bare, "web_fetch", fetch, "Ask"),
    sh(open, "npm publish --tag x", "Ask"),
    sh(open, "npm test", "Allow"),
    sh(open, "rm x", "Ask"),
    sh(open, "sudo ls", "Ask"),
    sh(asking, "ls", "Ask"),
    row(asking, "write_file", write("sub/x.txt"), "Ask"),
    row(asking, "edit_file", edit("a.txt"), "Ask"),
    row(asking, "apply_patch", patch, "Ask"),
    sh(off, "rm x", "Allow"),
    row(off, "write_file", write(".git/config"), "Allow"),
    row(off, "web_fetch", fetch, "Allow"),
  ]

  for item in rows
    shown = "#{item.tool} #{JSON.encode(item.input)}"
    found = Extension.verdict(item.rules, s.ctx, item.tool, item.input).to_s
    try Test.eq([shown, found], [shown, "Verdict.#{item.want}"])
  end

  done(s)
end

# A call whose target cannot be worked out is never allowed, with or without rules for the tool.
def test_a_call_with_a_bad_target_is_denied_and_fails() -> Result[Void]
  s = try setup_with(["write_file(*)", "bash(*)"], ["grep(*)"])
  for json in [
    "{\"path\": \"../outside/x\", \"content\": \"\"}",
    "{\"path\": \"dangling/x\", \"content\": \"\"}",
    "{\"path\": 3, \"content\": \"\"}",
    "{\"path\": null, \"content\": \"\"}",
    "{\"content\": \"\"}",
    "{\"path\": \"a.txt\", \"content\": \"\", \"paht\": \"x\"}",
    "[]",
    "null",
  ]
    input = JSON.parse(json).unwrap!
    try Test.eq(verdict(s, "write_file", input), Tools.Verdict.Deny)
    try refused(Tools.run(s.ctx, "write_file", input))
  end

  for json in ["{}", "{\"command\": null}", "{\"command\": 3}", "{\"command\": \"ls\", \"x\": 1}"]
    try Test.eq(verdict(s, "bash", JSON.parse(json).unwrap!), Tools.Verdict.Deny)
    try refused(Tools.run(s.ctx, "bash", JSON.parse(json).unwrap!))
  end

  # A `null` path is not "no path": it is refused, and it cannot dodge a rule by being read as `.`.
  null_path = JSON.parse("{\"pattern\": \"needle\", \"path\": null}").unwrap!
  try Test.eq(verdict(s, "grep", null_path), Tools.Verdict.Deny)
  try refused(Tools.run(s.ctx, "grep", null_path))
  try Test.eq(verdict(s, "grep", JSON.from({"pattern": "needle"})), Tools.Verdict.Deny)
  try refused(raw(s, "read_file", "{\"path\": null}"))
  done(s)
end

def test_a_deny_rule_of_read_file_hides_the_file_from_glob_and_grep() -> Result[Void]
  s = try setup_with([], ["read_file(.env)", "read_file(*/.env)", "read_file(*.pem)"])
  try File.write_text("#{s.root}/.env", "API_KEY=hunter2\nneedle\n")
  try File.write_text("#{s.root}/sub/.env", "needle\n")
  try File.write_text("#{s.root}/k.pem", "needle\n")
  try Test.eq(verdict(s, "read_file", JSON.from({"path": ".env"})), Tools.Verdict.Deny)
  grep = call(s, "grep", {"pattern": "needle|KEY"})
  try Test.eq(grep.text, "sub/b.txt:1:needle in sub")
  all = call(s, "glob", {"pattern": "**"})
  try Test.eq(all.text, "a.txt\nblob.bin\nsub/b.txt")
  try Test.eq(call(s, "grep", {"pattern": "needle", "path": "sub"}).text, "sub/b.txt:1:needle in sub")
  done(s)
end

def test_a_deny_rule_of_read_file_also_denies_edit_file() -> Result[Void]
  s = try setup_with(["edit_file(*)"], ["read_file(.env)"])
  try File.write_text("#{s.root}/.env", "API_KEY=hunter2\n")
  try Test.eq(verdict(s, "edit_file", edit(".env")), Tools.Verdict.Deny)
  try Test.eq(verdict(s, "edit_file", edit("a.txt")), Tools.Verdict.Allow)
  done(s)
end

def test_read_file_reads_a_range_of_a_file_over_1_mib() -> Result[Void]
  s = try setup()
  line = "y" * 100000
  big = "#{s.root}/big.txt"
  try File.write_text(big, "first\n")
  for _i in 1..12
    try File.append_text(big, "#{line}\n")
  end

  try File.append_text(big, "last\n")
  try Test.eq(raw(s, "read_file", "{\"path\": \"big.txt\", \"limit\": 1}").text, "first")
  try Test.eq(raw(s, "read_file", "{\"path\": \"big.txt\", \"offset\": 13, \"limit\": 5}").text, "last")
  done(s)
end

def test_read_file_keeps_the_lines_before_a_line_over_1_mib() -> Result[Void]
  s = try setup()
  long = "#{s.root}/long.txt"
  try File.write_text(long, "first\n")
  for _i in 1..3
    try File.append_text(long, "#{"y" * 1000000}")
  end

  try File.append_text(long, "\nafter1\nafter2\n")
  out = raw(s, "read_file", "{\"path\": \"long.txt\"}")
  try Test.eq(out.is_error, false)
  try Test.assert(out.text.start_with?("first\n[line 2 is longer than"), "got: #{out.text}")
  past = raw(s, "read_file", "{\"path\": \"long.txt\", \"offset\": 2}")
  try Test.eq(past.is_error, false)
  try Test.assert(past.text.include?("[line 2 is longer than"), "got: #{past.text}")
  done(s)
end

# Whatever the size of the file and the limit, the text stays under the output cap, quickly.
def test_read_file_never_builds_more_than_the_output_cap() -> Result[Void]
  s = try setup()
  big = "#{s.root}/big3.txt"
  for _i in 1..30
    try File.append_text(big, "#{"y" * 100000}\n")
  end

  small = "#{s.root}/small.txt"
  for _i in 1..900
    try File.append_text(small, "#{"z" * 999}\n")
  end

  started = Time.monotonic_ms()
  for name in ["big3.txt", "small.txt"]
    out = raw(s, "read_file", "{\"path\": \"#{name}\", \"limit\": 1000000000}")
    try Test.eq(out.is_error, false)
    try Test.assert(out.text.length <= 30000, "#{name} gave #{out.text.length} characters")
    try Test.assert(out.text.include?("[output cut at"), "#{name} has no cut note")
    try Test.assert(out.text.include?("continue with offset"), "#{name} does not say where to continue")
  end

  try File.write_text("#{s.root}/tiny.txt", "x\n" * 10000)
  tiny = raw(s, "read_file", "{\"path\": \"tiny.txt\", \"limit\": 1000000000}")
  try Test.assert(tiny.text.include?("[output limited to 5000 lines: continue with offset 5000]"), "no limit note")
  try Test.eq(tiny.text.split("\n").size, 5001)
  few = raw(s, "read_file", "{\"path\": \"tiny.txt\", \"offset\": 9000, \"limit\": 1000000000}")
  try Test.assert(not few.text.include?("continue"), "a note on the last lines")
  try Test.assert(Time.monotonic_ms() - started < 10000, "read_file is slow on a big limit")
  done(s)
end

def test_glob_and_grep_say_when_the_walk_stops_early() -> Result[Void]
  s = try setup()
  deep = (1..40).map { |_i| "d" }.join("/")
  try Dir.mkdir("#{s.root}/#{deep}")
  try File.write_text("#{s.root}/#{deep}/deep.txt", "needle deep\n")
  glob = call(s, "glob", {"pattern": "**/deep.txt"})
  try Test.assert(glob.text.include?("the walk stopped"), "glob does not say that it stopped: #{glob.text}")
  grep = call(s, "grep", {"pattern": "needle deep"})
  try Test.assert(grep.text.include?("the walk stopped"), "grep does not say that it stopped: #{grep.text}")
  try Test.assert(not call(s, "glob", {"pattern": "*.txt", "path": "sub"}).text.include?("stopped"), "no cut here")
  done(s)
end

def test_write_file_refuses_control_characters_in_a_name() -> Result[Void]
  s = try setup()
  try refused(call(s, "write_file", {"path": "new\nline.txt", "content": "x"}))
  try refused(call(s, "write_file", {"path": "sub/tab\there", "content": "x"}))
  try refused(call(s, "write_file", {"path": "a#{String.from_code(127)}b", "content": "x"}))
  try Test.eq(Dir.list(s.root).unwrap!.select { |name| name.include?("line") }, [])
  done(s)
end

def test_bad_input_is_an_error_for_the_model() -> Result[Void]
  s = try setup()
  try refused(raw(s, "read_file", "{}"))
  try refused(raw(s, "write_file", "{\"path\": 3}"))
  try refused(call(s, "no_such_tool", {"path": "a.txt"}))
  try refused(call(s, "read_file", {"path": ""}))
  try refused(call(s, "read_file", {"path": "a.txt", "paht": "b.txt"}))
  done(s)
end

# An edit shows its lines numbered, two lines of context around them and `...` for the lines skipped.
def test_an_edit_is_shown_as_numbered_lines() -> Result[Void]
  text = "a\nb\nc\nd\ne\nf\ng\n"
  try Test.eq(
    Diff.edit(text, "d", "D\nD2").split("\n"),
    ["...", "  2 b", "  3 c", "- 4 d", "+ 4 D", "+ 5 D2", "  6 e", "  7 f", "..."],
  )

  try Test.eq(Diff.edit("one\ntwo", "one", "1"), "- 1 one\n+ 1 1\n  2 two")
  try Test.eq(Diff.edit("x", "y", "z"), "")
  try Test.eq(Diff.edit("a\nb\n", "b\n", "c\n"), "  1 a\n- 2 b\n+ 2 c")
  try Test.eq(Diff.edit("a\nb\nc\n", "b\n", ""), "  1 a\n- 2 b\n  2 c")
  ten = (1..10).to_a.map { |i| "l#{i}\n" }.join("")
  try Test.eq(Diff.edit(ten, "l10\n", ""), "...\n   8 l8\n   9 l9\n- 10 l10")
  try Test.eq(Diff.edit("x foo\n", "foo\n", "bar"), "- 1 x foo\n+ 1 x bar")
  try Test.eq(Diff.edit("x foo\nnext\n", "foo\n", "bar"), "- 1 x foo\n- 2 next\n+ 1 x barnext")
  try Test.eq(Diff.written("hi\n"), "+ 1 hi")
  try Test.eq(Diff.written(""), "")
  try Test.eq(Diff.written("a\nb"), "+ 1 a\n+ 2 b")
  s = try setup()
  input = JSON.from({"path": "long.txt", "content": "x" * 300_000})
  long = Tools.change(s.ctx, "write_file", input).unwrap_or("")
  try Test.assert(long.length > 0 and long.length < 4100, "the diff of a long line is cut: #{long.length}")
  try File.write_text("#{s.root}/x.txt", "x y x x")
  edit = JSON.parse(
    "{\"path\": \"x.txt\", \"old_string\": \"x\", \"new_string\": \"z\", \"replace_all\": true}",
  ).unwrap!

  try Test.eq(Tools.change(s.ctx, "edit_file", edit), some("- 1 x y x x\n+ 1 z y x x\n... and 2 more"))
  try File.write_text("#{s.root}/big.txt", "#{"a\n" * 70}a\n#{"a\n" * 70}")
  olds = JSON.encode(JSON.from("a\n" * 70))
  news = JSON.encode(JSON.from("b\n" * 70))
  fields = "\"path\": \"big.txt\", \"old_string\": #{olds}, \"new_string\": #{news}, \"replace_all\": true"
  block = JSON.parse("{#{fields}}").unwrap!
  try Test.assert(
    Tools.change(s.ctx, "edit_file", block).unwrap_or("").end_with?("\n... and 1 more"),
    "the count stays",
  )

  try Test.eq(Diff.edit("a\r\nb\r\n", "b", "c"), "  1 a\n- 2 b\n+ 2 c")
  # Many matches in a large file: counted at once, and the diff never holds the call long.
  try File.write_text("#{s.root}/many.txt", "ab\n" * 340_000)
  many = JSON.parse("{\"path\": \"many.txt\", \"old_string\": \"a\", \"new_string\": \"c\", \"replace_all\": true}")
  started = Time.monotonic_ms
  shown = Tools.change(s.ctx, "edit_file", many.unwrap!)
  try Test.assert(Time.monotonic_ms - started < 3000, "the diff took #{Time.monotonic_ms - started} ms")
  try Test.assert(shown.some?, "the diff came in time")
  Test.assert(shown.unwrap!.end_with?("... and 339999 more"), "#{shown}")
end

# Any edit of any small file gives a diff whose `-` rows are lines of the file and `+` rows lines of the result, at
# their numbers: a loop over every file of up to four pieces of "a", "b" and a line end, every part of it and a few
# replacements.
def test_every_small_edit_gives_a_diff_of_its_lines() -> Result[Void]
  files = [""]
  for _ in 0...4
    files = files + files.flat_map { |f| ["a", "b", "\n"].map { |p| f + p } }
  end

  cases = 0
  for text in files.uniq
    for from in 0...text.length
      for length in 1..(text.length - from)
        old = text.slice(from, length)
        for new in ["", "x", "\n", "x\n", "a\nb"]
          try checked_diff(text, old, new)
          cases += 1
        end
      end
    end
  end

  Test.assert(cases > 1000, "#{cases} cases")
end

def checked_diff(text: String, old: String, new: String) -> Result[Void]
  at = text.index_of(old).unwrap!
  after = text.slice(0, at) + new + text.slice(at + old.length, text.length - at - old.length)
  rows = Diff.edit(text, old, new).split("\n").select { |r| r.start_with?("- ") or r.start_with?("+ ") }
  for row in rows
    body = row.slice(2, row.length - 2)
    while body.start_with?(" ")
      body = body.slice(1, body.length - 1)
    end

    space = body.index_of(" ").unwrap!
    number = try body.slice(0, space).to_i - 1
    line = body.slice(space + 1, body.length - space - 1)
    source = after
    if row.start_with?("- ")
      source = text
    end

    try Test.eq([lines(source)[number]], [line])
  end

  ok()
end

def lines(text: String) -> List[String]
  return text.split("\n").take(text.split("\n").size - 1) if text.end_with?("\n")

  text.split("\n")
end

# `todo_write` refuses each bad list: over 100 items, an item over 500 characters, one whose text shows nothing
# (spaces, NBSP, a zero-width space, an ideographic space, a soft hyphen, a Hangul filler, a blank braille cell, VS16,
# a tag character) or has a control character, an unknown status, two in progress. A line end or a tab is a space.
def test_todo_write_refuses_a_bad_list() -> Result[Void]
  ctx = try Tools.context(System.env("TMPDIR").unwrap_or("/tmp"), &fake_env, true)
  item = ->(content: String, status: String) {
    JSON.object({"content": JSON.from(content), "status": JSON.from(status)})
  }

  run = ->(items: List[JSON.Value]) { Tools.run(ctx, "todo_write", JSON.object({"todos": JSON.from(items)})) }
  codes = [0x20, 0xA0, 0x200B, 0x3000, 0xAD, 0x3164, 0x2800, 0xFE0F, 0xE0041]
  blank = codes.map { |code| String.from_code(code) }.join("")
  rows = [
    (1..101).to_a.map { |i| item.call("step #{i}", "pending") },
    [item.call("x" * 501, "pending")],
    [item.call(blank, "pending")],
    [item.call("ring #{String.from_code(7)} bell", "pending")],
    [item.call("one", "done")],
    [item.call("one", "in_progress"), item.call("two", "in_progress")],
  ]

  for items in rows
    try refused(run.call(items))
  end

  good = run.call([
    item.call("x" * 500, "completed"),
    item.call("fix\n", "in_progress"),
    item.call("a\tb\rc", "pending"),
  ])

  try Test.eq([good.is_error, good.text.include?("[>] fix\n[ ] a b c")], [false, true])
  Test.assert(not run.call([item.call("one", "done")]).text.include?("done"), "the status is not echoed")
end
