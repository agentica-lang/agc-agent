import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Cli from "../src/config/cli"
import Config from "../src/config/config"
import Offered from "../src/providers/offered"

def test_version_names_core_and_llm() -> Result[Void]
  try Test.eq(Cli.parse(["--version"]), ok(Cli.Command.Version))
  Test.eq(Cli.output(Cli.Command.Version), "Finn Agent core #{Cli.version()} (llm #{LLM.VERSION})")
end

def test_no_arguments_shows_help() -> Result[Void]
  try Test.eq(Cli.parse([]), ok(Cli.Command.Help))
  Test.eq(Cli.parse(["-h"]), ok(Cli.Command.Help))
end

def test_the_help_fits_a_terminal_of_80_columns() -> Result[Void]
  lines = Cli.output(Cli.Command.Help).split("\n") + Cli.output(Cli.Command.UserHelp).split("\n")
  Test.eq(lines.select { |line| line.length > 80 }, [])
end

def test_unknown_arguments_fail() -> Result[Void] = Test.error?(Cli.parse(["--nope"]))

def test_the_user_commands_parse() -> Result[Void]
  hidden = Cli.PasswordInput.Hidden
  stdin = Cli.PasswordInput.Stdin
  try Test.eq(Cli.parse(["user", "add", "ana"]), ok(Cli.Command.UserAdd("ana", hidden)))
  try Test.eq(Cli.parse(["user", "add", "ana", "--password-stdin"]), ok(Cli.Command.UserAdd("ana", stdin)))
  try Test.eq(Cli.parse(["user", "passwd", "ana"]), ok(Cli.Command.UserPasswd("ana", hidden)))
  try Test.eq(Cli.parse(["user", "passwd", "ana", "--password-stdin"]), ok(Cli.Command.UserPasswd("ana", stdin)))
  try Test.eq(Cli.parse(["user", "list"]), ok(Cli.Command.UserList))
  try Test.eq(Cli.parse(["user", "remove", "ana"]), ok(Cli.Command.UserRemove("ana")))
  Test.eq(Cli.parse(["user", "--help"]), ok(Cli.Command.UserHelp))
end

def test_the_bind_host_comes_from_the_environment_or_the_config_file() -> Result[Void]
  trimmed = try Config.from_env(->(n) { located({"FINN_HOST": " Example.COM "}, n) })
  try Test.eq(trimmed.host, "example.com")
  bracketed = try Config.from_env(->(n) { located({"FINN_HOST": "[::1]"}, n) })
  try Test.eq(bracketed.host, "::1")
  empty = Config.from_env(->(n) { located({"FINN_HOST": ""}, n) })
  try Test.assert(not empty.ok? and empty.message.include?("FINN_HOST"), empty.message)
  blank_env = Config.from_env(->(n) { located({"FINN_HOST": "   "}, n) })
  try Test.assert(not blank_env.ok? and blank_env.message.include?("FINN_HOST"), blank_env.message)
  home = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-host-#{Random.int(0, 999999999)}"
  try Dir.mkdir(home)
  try Dir.mkdir("#{home}/.config")
  try Dir.mkdir("#{home}/.config/finn")
  at = {"HOME": home}
  try File.write_text("#{home}/.config/finn/config.json", "{\"host\": \"[FE80::1]\"}")
  try Test.eq((try Config.from_env(->(n) { located(at, n) })).host, "fe80::1")
  try File.write_text("#{home}/.config/finn/config.json", "{\"host\": \"\"}")
  blank = Config.from_env(->(n) { located(at, n) })
  try Test.assert(not blank.ok? and blank.message.include?("host"), blank.message)
  try File.write_text("#{home}/.config/finn/config.json", "{\"host\": \"[ ]\"}")
  bracket_blank = Config.from_env(->(n) { located(at, n) })
  try Test.assert(not bracket_blank.ok? and bracket_blank.message.include?("host"), bracket_blank.message)
  try File.write_text("#{home}/.config/finn/config.json", "{\"host\": 123}")
  wrong_type = Config.from_env(->(n) { located(at, n) })
  try Test.assert(not wrong_type.ok? and wrong_type.message.include?("host"), wrong_type.message)
  _ = Path.remove(home)
  # With the folder gone no config file names a host: the loopback default.
  try Test.eq((try Config.from_env(->(n) { located(at, n) })).host, "127.0.0.1")
  ok()
end

def test_the_disconnect_grace_comes_from_the_environment_or_the_config_file() -> Result[Void]
  home = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-grace-#{Random.int(0, 999999999)}"
  try Dir.mkdir(home)
  try Dir.mkdir("#{home}/.config")
  try Dir.mkdir("#{home}/.config/finn")
  at = {"HOME": home}
  try File.write_text("#{home}/.config/finn/config.json", "{\"disconnect_grace_ms\": 500}")
  # The environment wins over the config file; the file stands when the environment is unset; 0 disables.
  env_over = try Config.from_env(->(n) { located(at.put("FINN_DISCONNECT_GRACE_MS", "250"), n) })
  try Test.eq(env_over.disconnect_grace_ms, 250)
  try Test.eq((try Config.from_env(->(n) { located(at, n) })).disconnect_grace_ms, 500)
  try Test.eq(
    (try Config.from_env(->(n) { located(at.put("FINN_DISCONNECT_GRACE_MS", "0"), n) })).disconnect_grace_ms,
    0,
  )

  for bad in ["-1", "soon"]
    refused = Config.from_env(->(n) { located(at.put("FINN_DISCONNECT_GRACE_MS", bad), n) })
    try Test.assert(not refused.ok? and refused.message.include?("FINN_DISCONNECT_GRACE_MS"), refused.message)
  end

  try File.write_text("#{home}/.config/finn/config.json", "{\"disconnect_grace_ms\": -5}")
  bad_file = Config.from_env(->(n) { located(at, n) })
  try Test.assert(not bad_file.ok? and bad_file.message.include?("disconnect_grace_ms"), bad_file.message)
  try File.write_text("#{home}/.config/finn/config.json", "{\"disconnect_grace_ms\": \"soon\"}")
  text_file = Config.from_env(->(n) { located(at, n) })
  try Test.assert(not text_file.ok? and text_file.message.include?("disconnect_grace_ms"), text_file.message)
  _ = Path.remove(home)
  Test.eq((try Config.from_env(->(n) { located(at, n) })).disconnect_grace_ms, 30_000)
end

def test_the_user_commands_refuse_other_forms() -> Result[Void]
  for args in [
    ["user"],
    ["user", "add"],
    ["user", "add", "ana", "extra"],
    ["user", "add", "ana", "--password"],
    ["user", "add", "--password-stdin", "ana"],
    ["user", "passwd", "ana", "--password-stdin", "extra"],
    ["user", "list", "ana"],
    ["user", "list", "--password-stdin"],
    ["user", "remove"],
    ["user", "remove", "ana", "--password-stdin"],
    ["user", "bogus", "ana"],
  ]
    try Test.error?(Cli.parse(args))
  end

  ok()
end

def test_the_context_window_must_be_a_positive_number() -> Result[Void]
  for bad in ["0", "-5", "lots"]
    try Test.error?(Config.from_env(->(name) { env(name, bad) }))
  end

  options = try Config.from_env(->(name) { env(name, "32768") })
  try Test.eq(options.context_window, some(32768))
  Test.eq(options.props_url, "http://127.0.0.1:8080/props")
end

def test_the_model_api_is_chat_completions_responses_or_anthropic() -> Result[Void]
  for api in ["", "openai", "openai_responses"]
    try Config.from_env(->(name) { api_env(name, api) })
  end

  try Test.error?(Config.from_env(->(name) { api_env(name, "gemini") }))
  chat = try Config.from_env(->(name) { api_env(name, "") })
  try Test.eq([chat.provider, chat.providers[chat.provider].api], ["local", "openai"])
  responses = try Config.from_env(->(name) { api_env(name, "openai_responses") })
  try Test.eq(responses.providers["local"].api, "openai_responses")
  apis = responses.providers["local"].apis
  names = apis.keys.map { |name| "#{name} #{apis[name].provider.name}" }
  try Test.eq(names.sort, ["openai openai_chat", "openai_responses openai_responses"])
  try Test.eq(JSON.object(apis["openai"].extra), try JSON.parse("{}"))
  stateless = apis["openai_responses"].extra
  Test.eq(JSON.object(stateless), try JSON.parse("{\"include\":[\"reasoning.encrypted_content\"],\"store\":false}"))
end

# The Anthropic credential: `ANTHROPIC_API_KEY`, else `ANTHROPIC_AUTH_TOKEN`, else the token of `ant`: at start when
# `FINN_API` is `anthropic` (with none, an error that does not show what `ant` printed), else at the first call. A
# token of `ant` is fetched again after a 401. Anthropic never gets `FINN_API_KEY`, and its default model is Claude
# Opus 5.5.
def test_the_anthropic_credential_comes_in_its_order() -> Result[Void]
  both = {"FINN_API": "anthropic", "ANTHROPIC_API_KEY": "k", "ANTHROPIC_AUTH_TOKEN": "t", "FINN_API_KEY": "openai"}
  token = {"FINN_API": "anthropic", "ANTHROPIC_AUTH_TOKEN": "t"}
  bare = {"FINN_API": "anthropic", "FINN_API_KEY": "openai"}
  given: Fn[Result[String]] = -> { ok("from-ant") }
  refused: Fn[Result[String]] = -> { error("ant auth print-credentials failed: run ant auth login") }
  never: Fn[Result[String]] = -> { error("ant was asked") }
  try Test.eq(shown(Offered.anthropic_access(->(n) { from_map(both, n) }, true, never)), "k  false")
  try Test.eq(shown(Offered.anthropic_access(->(n) { from_map(token, n) }, true, never)), " t false")
  try Test.eq(shown(Offered.anthropic_access(->(n) { from_map(bare, n) }, true, given)), " from-ant true")
  try Test.eq(shown(Offered.anthropic_access(->(n) { from_map(bare, n) }, false, never)), "  true")
  failed = Config.from_env_with(->(n) { located(bare, n) }, refused)
  try Test.assert(not failed.ok? and failed.message.include?("ANTHROPIC_API_KEY"), failed.message)
  options = try Config.from_env_with(->(n) { located(token, n) }, never)
  claude = ->(o: Config.Options) { o.providers["anthropic"].apis["anthropic"] }
  try Test.eq([options.provider, options.model], ["anthropic", LLM.ANTHROPIC_MODEL])
  try Test.eq([claude.call(options).cache, claude.call(options).refresh.some?], [true, false])
  from_ant = try Config.from_env_with(->(n) { located(bare, n) }, given)
  try Test.eq(claude.call(from_ant).refresh.some?, true)
  on_openai = try Config.from_env_with(->(n) { located({"FINN_API_KEY": "openai"}, n) }, never)
  try Test.eq(claude.call(on_openai).refresh.some?, true)
  local = on_openai.providers["local"].apis
  try Test.eq(claude.call(on_openai).local, false)
  Test.eq(local.keys.select { |name| local[name].local }.sort, ["openai", "openai_responses"])
end

# The token is what `ant` prints, stripped; empty output or a failed `ant` is an error that does not show the output.
def test_the_ant_token_is_its_output() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-ant-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir(dir)
  results = ["printf ' tok\\n'", "printf '   \\n'", "echo secret; exit 1"].map { |body| fake_ant(dir, body) }

  _ = Path.remove(dir)
  try Test.eq(results[0], ok("tok"))
  try Test.error?(results[1])
  Test.assert(not results[2].ok? and not results[2].message.include?("secret"), results[2].message)
end

def fake_ant(dir: String, body: String) -> Result[String]
  path = "#{dir}/ant-#{body.length}"
  try File.write_text(path, "#!/bin/sh\n#{body}\n")
  try Process.output(try Process.spawn_captured("chmod", ["700", path]), 5000)
  Offered.ant_token_with(path)
end

def shown(access: Result[Offered.AnthropicAccess]) -> String
  case access
    ok(a) -> "#{a.api_key} #{a.auth_token} #{a.ant.some?}"
    error(e) -> "error #{e.message}"
  end
end

def located(values: Map[String, String], name: String) -> Result[String]
  return ok("/state") if name == "FINN_STATE_DIR"
  return ok("/data") if name == "FINN_DATA_DIR"

  from_map(values, name)
end

# The config of before the rename is not read: an old config file without the new one (under `$XDG_CONFIG_HOME` or
# `~/.config`), or an old variable without the new one, stops the start with an error that names where it goes, so its
# deny rules are not lost; an old `auth.json` holds no rule and only warns.
def test_the_config_of_before_finn_stops_the_start() -> Result[Void]
  home = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-old-#{Random.int(0, 999999999)}"
  for dir in [
    home,
    "#{home}/.config",
    "#{home}/.config/agc-agent",
    "#{home}/.config/finn",
    "#{home}/x",
    "#{home}/x/agc-agent",
  ]
    try Dir.mkdir(dir)
  end

  at = {"HOME": home}
  try Test.eq((try Config.from_env(->(n) { located(at, n) })).warnings, [])
  try File.write_text("#{home}/.config/agc-agent/auth.json", "{}")
  warned = (try Config.from_env(->(n) { located(at, n) })).warnings
  try Test.eq(warned.select { |w| w.include?("#{home}/.config/finn/auth.json") }.size, 1)
  try File.write_text("#{home}/.config/agc-agent/config.json", "{}")
  try File.write_text("#{home}/x/agc-agent/config.json", "{}")
  results: List[String] = []
  for env in [at, at.put("XDG_CONFIG_HOME", "#{home}/x")]
    failed = Config.from_env(->(n) { located(env, n) })
    results = results.push(failed.ok?.to_s)
    moved = "#{env.get("XDG_CONFIG_HOME").unwrap_or("#{home}/.config")}/finn/config.json"
    try Test.assert(failed.message.include?(moved), failed.message)
  end

  try File.write_text("#{home}/.config/finn/config.json", "{}")
  try Config.from_env(->(n) { located(at, n) })
  for name in ["CONFIG", "MCP_CONFIG"]
    results = results.push(Config.from_env(->(n) { located(at.put("AGC_AGENT_#{name}", "/x.json"), n) }).ok?.to_s)
  end

  _ = Path.remove(home)
  Test.eq(results, ["false", "false", "false", "false"])
end

# A preset is offered when its key is set; the config file adds providers (one with a key variable only when it is
# set) and refuses a bad one; FINN_PROVIDER picks the default among those offered.
def test_providers_come_from_presets_with_a_key_and_the_config_file() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-providers-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  custom = "{\"name\": \"box\", \"base_url\": \"http://box/v1\", \"models\": [\"q\"]}"
  keyed = "{\"name\": \"paid\", \"base_url\": \"http://paid/v1\", \"key_env\": \"PAID_KEY\"}"
  shared = "{\"name\": \"proxy\", \"base_url\": \"http://proxy/v1\", \"key_env\": \"FIREWORKS_API_KEY\"}"
  try File.write_text("#{dir}/config.json", "{\"providers\": [#{custom}, #{keyed}, #{shared}]}")
  try File.write_text("#{dir}/bad.json", "{\"providers\": [{\"name\": \"x\", \"base_url\": \"\"}]}")
  try File.write_text("#{dir}/slash.json", "{\"providers\": [{\"name\": \"a/b\", \"base_url\": \"http://a/v1\"}]}")
  bare = try Config.from_env(->(n) { located({}, n) })
  keys = {
    "FIREWORKS_API_KEY": "fw",
    "FINN_CONFIG": "#{dir}/config.json",
    "FINN_PROVIDER": "fireworks",
    "FINN_MODEL": "k",
  }

  given = try Config.from_env(->(n) { located(keys, n) })
  missing = Config.from_env(->(n) { located({"FINN_PROVIDER": "fireworks"}, n) })
  broken = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/bad.json"}, n) })
  slash = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/slash.json"}, n) })
  _ = Path.remove(dir)
  try Test.eq(bare.providers.keys.sort, ["anthropic", "local"])
  try Test.eq(given.providers.keys.sort, ["anthropic", "box", "fireworks", "local", "proxy"])
  try Test.eq([given.key_envs["paid"], given.key_envs["groq"]], ["PAID_KEY", "GROQ_API_KEY"])
  try Test.eq(given.warnings, ["providers fireworks and proxy both take FIREWORKS_API_KEY"])
  try Test.eq([given.provider, given.model, given.providers["fireworks"].catalog], ["fireworks", "k", "fireworks-ai"])
  try Test.eq(given.providers["box"].models, ["q"])
  Test.eq([missing.ok?, broken.ok?, slash.ok?], [false, false, false])
end

# `files.command` of the user's config names the program that lists the files for `@`; a key without a program stops
# the start.
def test_the_files_command_comes_from_the_user_config() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-files-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  try File.write_text("#{dir}/config.json", "{\"files\": {\"command\": [\"rg\", \"--files\"]}}")
  try File.write_text("#{dir}/empty.json", "{\"files\": {\"command\": []}}")
  given = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/config.json"}, n) })
  empty = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/empty.json"}, n) })
  bare = try Config.from_env(->(n) { located({}, n) })
  _ = Path.remove(dir)
  try Test.eq([given.files_command, bare.files_command], [["rg", "--files"], []])
  Test.eq(empty.ok?, false)
end

# The file tools reach any path unless `FINN_CONFINE_FILES=1` or `confine_files` of the user's config says to keep
# them in
# the session folder; the variable wins, and a value that is not 0 or 1 stops the start.
def test_the_switches_come_from_the_environment_then_the_config_file() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-confine-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  try File.write_text("#{dir}/on.json", "{\"confine_files\": true, \"questions\": false}")
  bare = try Config.from_env(->(n) { located({}, n) })
  from_file = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/on.json"}, n) })
  from_env = try Config.from_env(->(n) { located({"FINN_CONFINE_FILES": "1", "FINN_QUESTIONS": "0"}, n) })
  off = {"FINN_CONFIG": "#{dir}/on.json", "FINN_CONFINE_FILES": "0", "FINN_QUESTIONS": "1"}
  over = try Config.from_env(->(n) { located(off, n) })
  odd = Config.from_env(->(n) { located({"FINN_CONFINE_FILES": "yes"}, n) })
  # Each setting reads its own key: a bad `confine_files` is not read when the variable is set, and a bad `mouse` names
  # itself and does not touch `files`.
  try File.write_text("#{dir}/bad.json", "{\"confine_files\": \"x\", \"files\": {\"command\": [\"rg\"]}}")
  try File.write_text("#{dir}/bad_mouse.json", "{\"mouse\": 3, \"files\": {\"command\": [\"rg\"]}}")
  set_over_bad = try Config.from_env(
    ->(n) { located({"FINN_CONFIG": "#{dir}/bad.json", "FINN_CONFINE_FILES": "1"}, n) },
  )

  bad_key = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/bad.json"}, n) })
  bad_mouse = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/bad_mouse.json"}, n) })
  _ = Path.remove(dir)
  try Test.eq(
    [bare.confine_files, from_file.confine_files, from_env.confine_files, over.confine_files],
    [false, true, true, false],
  )

  try Test.eq([bare.questions, from_file.questions, from_env.questions, over.questions], [true, false, false, true])
  try Test.eq(set_over_bad.confine_files, true)
  try Test.eq(set_over_bad.files_command, ["rg"])
  try Test.eq([odd.ok?, bad_key.ok?, bad_mouse.ok?], [false, false, false])
  said = ""
  case bad_mouse
    error(e) -> said = e.message
    ok(_) -> nil
  end

  Test.assert(said.include?("mouse must be true or false"), "its own key is named: #{said}")
end

# Past a fixed context the history compacts whatever the window: `compact_at` of the user's config file, with
# `FINN_COMPACT_AT` over it; no key leaves it at 0 (only the percent counts). The percent is `compact_percent` of
# the file, with `FINN_COMPACT_PERCENT` over it, and no key leaves it at 0 (the default, 95). A value that is not
# a number of tokens over 0, or a percent from 1 to 100, stops the start.
def test_compaction_compacts_at_a_fixed_context_from_the_config_or_the_variable() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-compact-at-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  try File.write_text("#{dir}/fixed.json", "{\"compact_at\": 400000, \"compact_percent\": 40}")
  try File.write_text("#{dir}/words.json", "{\"compact_at\": \"400k\"}")
  try File.write_text("#{dir}/zero.json", "{\"compact_at\": 0}")
  try File.write_text("#{dir}/many.json", "{\"compact_percent\": 101}")
  bare = try Config.from_env(->(n) { located({}, n) })
  from_file = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/fixed.json"}, n) })
  from_env = try Config.from_env(->(n) { located({"FINN_COMPACT_AT": "123456"}, n) })
  over = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/fixed.json", "FINN_COMPACT_AT": "123456"}, n) })
  percent_env = try Config.from_env(->(n) { located({"FINN_COMPACT_PERCENT": "50"}, n) })
  percent_over = try Config.from_env(
    ->(n) { located({"FINN_CONFIG": "#{dir}/fixed.json", "FINN_COMPACT_PERCENT": "50"}, n) },
  )

  words = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/words.json"}, n) })
  zero = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/zero.json"}, n) })
  bad_env = Config.from_env(->(n) { located({"FINN_COMPACT_AT": "lots"}, n) })
  many = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/many.json"}, n) })
  bad_percent = Config.from_env(->(n) { located({"FINN_COMPACT_PERCENT": "0"}, n) })
  _ = Path.remove(dir)
  try Test.eq(
    [bare.compact_at, from_file.compact_at, from_env.compact_at, over.compact_at],
    [0, 400_000, 123_456, 123_456],
  )

  try Test.eq(
    [bare.compact_percent, from_file.compact_percent, percent_env.compact_percent, percent_over.compact_percent],
    [0, 40, 50, 50],
  )

  Test.eq([words.ok?, zero.ok?, bad_env.ok?, many.ok?, bad_percent.ok?], [false, false, false, false, false])
end

# `models` of the user's config file: limits by `provider/model`, where a model id may hold a `/`. A bad value, name or
# shape stops the start and names the model; a provider that is not offered only warns.
def test_the_limits_of_a_model_come_from_the_user_config() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-model-limits-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  read = ->(models: String) {
    path = "#{dir}/config.json"
    _ = File.write_text(path, "{\"models\": #{models}}")
    Config.from_env(->(n) { located({"FINN_CONFIG": path}, n) })
  }

  both = "{\"chatgpt/a\": {\"context_window\": 400000, \"compact_at\": 350000}, \"or/x/b\": {\"compact_percent\": 80}}"
  given = read.call(both)
  bad = [
    "{\"p/m\": {\"compact_at\": 0}}",
    "{\"p/m\": {\"compact_percent\": 101}}",
    "{\"p/m\": {\"context_window\": \"1M\"}}",
    "{\"p/m\": {\"compactat\": 5}}",
    "{\"p/m\": 5}",
    "{\"m\": {\"compact_at\": 5}}",
    "{\"p/\": {\"compact_at\": 5}}",
  ].map do |models|
    case read.call(models)
      ok(_) -> "started"
      error(e) -> e.message
    end
  end

  _ = Path.remove(dir)
  limits = (try given).model_limits
  try Test.eq(limits.get("chatgpt/a"), some(Config.ModelLimits(context_window: 400_000, compact_at: 350_000)))
  try Test.eq(limits.get("or/x/b"), some(Config.ModelLimits(compact_percent: 80)))
  warned = (try given).warnings.select { |warning| warning.start_with?("models: ") }
  try Test.eq(warned.size, 2)
  Test.eq(bad.select { |message| not message.include?("models: \"") }, [])
end

# The retry of a failed call: `tries`, `retry_base_ms`, `retry_max_ms` and `retry_after_max_ms` of the user's
# config file, with `FINN_TRIES` and the like over them; no key keeps the defaults (3 tries, waits from 500 ms
# doubled to at most 30 s, and a `Retry-After` waited for up to 120 s). `tries` is 1 or more (1 turns the retry
# off) and each wait is 0 or more; anything else stops the start.
def test_the_retry_comes_from_the_user_config_or_the_variables() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-retry-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  try File.write_text(
    "#{dir}/retry.json",
    "{\"tries\": 5, \"retry_base_ms\": 250, \"retry_max_ms\": 9000, \"retry_after_max_ms\": 60000}",
  )

  try File.write_text("#{dir}/zero.json", "{\"tries\": 0}")
  try File.write_text("#{dir}/words.json", "{\"retry_base_ms\": \"soon\"}")
  bare = try Config.from_env(->(n) { located({}, n) })
  from_file = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/retry.json"}, n) })
  from_env = try Config.from_env(->(n) { located({"FINN_TRIES": "2", "FINN_RETRY_BASE_MS": "10"}, n) })
  over = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/retry.json", "FINN_TRIES": "2"}, n) })
  zero = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/zero.json"}, n) })
  words = Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/words.json"}, n) })
  bad_env = Config.from_env(->(n) { located({"FINN_RETRY_MAX_MS": "-1"}, n) })
  bad_tries = Config.from_env(->(n) { located({"FINN_TRIES": "lots"}, n) })
  _ = Path.remove(dir)
  try Test.eq([bare.tries, bare.retry_base_ms, bare.retry_max_ms, bare.retry_after_max_ms], [3, 500, 30_000, 120_000])

  try Test.eq(
    [from_file.tries, from_file.retry_base_ms, from_file.retry_max_ms, from_file.retry_after_max_ms],
    [5, 250, 9000, 60_000],
  )

  try Test.eq(
    [from_env.tries, from_env.retry_base_ms, from_env.retry_max_ms, from_env.retry_after_max_ms],
    [2, 10, 30_000, 120_000],
  )

  try Test.eq([over.tries, over.retry_base_ms, over.retry_max_ms, over.retry_after_max_ms], [2, 250, 9000, 60_000])

  Test.eq([zero.ok?, words.ok?, bad_env.ok?, bad_tries.ok?], [false, false, false, false])
end

# `"mouse": false` in the user's config leaves the mouse to the terminal; no key or file leaves it on, and the status
# of the server says which.
def test_the_mouse_is_on_unless_the_user_config_turns_it_off() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-mouse-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  try File.write_text("#{dir}/off.json", "{\"mouse\": false}")
  try File.write_text("#{dir}/other.json", "{\"approvals\": true}")
  off = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/off.json"}, n) })
  other = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/other.json"}, n) })
  bare = try Config.from_env(->(n) { located({}, n) })
  _ = Path.remove(dir)
  Test.eq([off.mouse, other.mouse, bare.mouse], [false, true, true])
end

# `clipboard` and `clipboard_command` of the user's config pick how the full screen copies: none is `auto`, a command
# alone is `command`, and a name that is not one, or `command` with no program, stops the server at its start.
def test_the_clipboard_comes_from_the_user_config() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-clipboard-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  configs = [
    "{}",
    "{\"clipboard\": \"tmux\"}",
    "{\"clipboard_command\": [\"wl-copy\", \"--trim-newline\"]}",
    "{\"clipboard\": \"osc52\", \"clipboard_command\": [\"wl-copy\"]}",
    "{\"clipboard\": \"vim\"}",
    "{\"clipboard\": \"command\"}",
    "{\"clipboard_command\": []}",
  ]

  read: List[Result[Config.Options]] = []
  for at in 0...configs.size
    try File.write_text("#{dir}/#{at}.json", configs[at])
    read = read.push(Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/#{at}.json"}, n) }))
  end

  _ = Path.remove(dir)
  try Test.eq(read.map { |options| options.ok? }, [true, true, true, true, false, false, false])
  Test.eq(
    read.take(4).map { |options| "#{options.unwrap!.clipboard}:#{options.unwrap!.clipboard_command.join(" ")}" },
    ["auto:", "tmux:", "command:wl-copy --trim-newline", "osc52:wl-copy"],
  )
end

# `keys` of the user's config is passed on as written (the full screen checks the names); one that is not an object of
# strings stops the server at its start, and a reload reads it again.
def test_the_keys_come_from_the_user_config() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-keys-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  configs = [
    "{}",
    "{\"keys\": {\"thinking_level\": \"alt+t\", \"nothing\": \"f9\"}}",
    "{\"keys\": []}",
    "{\"keys\": {\"logs\": 5}}",
  ]

  read: List[Result[Config.Options]] = []
  for at in 0...configs.size
    try File.write_text("#{dir}/#{at}.json", configs[at])
    read = read.push(Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/#{at}.json"}, n) }))
  end

  _ = Path.remove(dir)
  try Test.eq(read.map { |options| options.ok? }, [true, true, false, false])
  try Test.eq(read[0].unwrap!.keys.size, 0)
  Test.eq(read[1].unwrap!.keys, {"nothing": "f9", "thinking_level": "alt+t"})
end

# `status_line` of the user's config names the segments of each side; a value of another shape never stops the server:
# the default row stays, with a warning.
def test_the_status_line_comes_from_the_user_config() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-status-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  configs = [
    "{}",
    "{\"status_line\": {\"left\": [\"state\", \"chatgpt.quota\"], \"right\": [\"model\"]}}",
    "{\"status_line\": {\"left\": \"state\"}}",
    "{\"status_line\": {\"right\": [5]}}",
    "{\"status_line\": [\"state\"]}",
  ]

  read: List[Result[Config.Options]] = []
  for at in 0...configs.size
    try File.write_text("#{dir}/#{at}.json", configs[at])
    read = read.push(Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/#{at}.json"}, n) }))
  end

  _ = Path.remove(dir)
  try Test.eq(read.map { |options| options.ok? }, [true, true, true, true, true])
  try Test.eq(
    read.map { |options| options.unwrap!.status_line },
    [none, some(Protocol.StatusLine(left: ["state", "chatgpt.quota"], right: ["model"])), none, none, none],
  )

  try Test.eq(
    read.map { |options| options.unwrap!.warnings.select { |w| w.include?("status_line") }.size },
    [0, 0, 1, 1, 1],
  )

  ok()
end

# A key a login stored offers its provider; a key file that others may read is not used, with a warning. The login
# entries are `anthropic` and the presets.
def test_a_stored_key_offers_its_provider_unless_the_file_is_open() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-auth-#{Random.int(0, 999999999)}"
  try Dir.mkdir("#{dir}/finn")
  file = "#{dir}/finn/auth.json"
  try File.write_text(file, "{\"keys\": {\"groq\": \"sk-g\"}}")
  try chmod("600", file)
  private = try Config.from_env(->(n) { located({"XDG_CONFIG_HOME": dir}, n) })
  try chmod("644", file)
  open = try Config.from_env(->(n) { located({"XDG_CONFIG_HOME": dir}, n) })
  _ = Path.remove(dir)
  try Test.eq([private.providers.has_key?("groq"), open.providers.has_key?("groq")], [true, false])
  try Test.eq([private.warnings.size, open.warnings.size], [0, 1])
  chosen = try Config.from_env(->(n) { located({"XDG_CONFIG_HOME": dir, "FINN_BASE_URL": "http://box/v1"}, n) })
  try Test.eq([private.login.map { |l| l.chosen }, chosen.login.map { |l| l.chosen }], [some(false), some(true)])
  names = private.login.map { |l| l.entries.map { |e| e.name } }.unwrap_or([])
  Test.eq(names, ["anthropic", "openai", "fireworks", "openrouter", "groq", "deepseek", "opencode-go"])
end

def chmod(mode: String, path: String) -> Result[Void]
  process = try Process.spawn("chmod", [mode, path])
  code = Process.wait(process, 5000)
  Process.close(process)
  return error("chmod failed") if code != ok(0)

  ok()
end

# Every folder is trusted unless `FINN_REQUIRE_TRUST=1` or `require_trust` of the user's config asks for trust; then
# only `FINN_TRUSTED_DIRS` counts (none when it is unset or empty, and empty parts are skipped). The variable wins over
# the file, and a value that is not 0 or 1 stops the start.
def test_the_trusted_folders_are_every_folder_unless_trust_is_required() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/core-trust-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  try File.write_text("#{dir}/on.json", "{\"require_trust\": true}")
  bare = try Config.from_env(->(name) { trusted_env(name, "/a/b") })
  from_file = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/on.json", "FINN_TRUSTED_DIRS": "/c"}, n) })
  over = try Config.from_env(->(n) { located({"FINN_CONFIG": "#{dir}/on.json", "FINN_REQUIRE_TRUST": "0"}, n) })
  odd = Config.from_env(->(n) { located({"FINN_REQUIRE_TRUST": "yes"}, n) })
  _ = Path.remove(dir)
  try Test.eq([bare.trusted, over.trusted, from_file.trusted], [["/"], ["/"], ["/c"]])
  ignored = ->(o: Config.Options) { o.warnings.any? { |w| w.start_with?("FINN_TRUSTED_DIRS is ignored") } }
  try Test.eq([ignored.call(bare), ignored.call(over), ignored.call(from_file)], [true, false, false])
  try Test.eq(odd.ok?, false)
  for value in ["", ":"]
    unset = try Config.from_env(->(name) { required_env(name, value) })
    try Test.eq(unset.trusted.size, 0)
  end

  set = try Config.from_env(->(name) { required_env(name, "/a/b::/c") })
  try Test.eq(set.trusted, ["/a/b", "/c"])
  Test.eq(set.home, "/home/me")
end

def required_env(name: String, dirs: String) -> Result[String]
  return ok("1") if name == "FINN_REQUIRE_TRUST"

  trusted_env(name, dirs)
end

# The pages of Finn's own docs are `docs/content` of the install that `FINN_HOME` names; none when it is unset
# or empty.
def test_the_docs_folder_comes_from_finn_home() -> Result[Void]
  for value in ["", "-"]
    unset = try Config.from_env(->(name) { home_env(name, value) })
    try Test.eq(unset.docs, "")
  end

  set = try Config.from_env(->(name) { home_env(name, "/opt/finn") })
  Test.eq(set.docs, "/opt/finn/docs/content")
end

def home_env(name: String, home: String) -> Result[String]
  return ok(home) if name == "FINN_HOME" and home != "-"
  return error("not set") if name == "FINN_HOME"

  env(name, "")
end

def trusted_env(name: String, dirs: String) -> Result[String]
  return ok(dirs) if name == "FINN_TRUSTED_DIRS"
  return ok("/home/me") if name == "HOME"

  env(name, "")
end

# The names of before Finn still work: `AGC_AGENT_` variables, and an `agc-agent` folder while no `finn` folder
# is there.
def test_the_names_before_finn_still_work() -> Result[Void]
  base = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-config-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir(base)
  try Dir.mkdir("#{base}/agc-agent")
  old = {
    "AGC_AGENT_API": "openai_responses",
    "AGC_AGENT_MODEL": "m",
    "FINN_MODEL": "",
    "XDG_STATE_HOME": base,
    "XDG_DATA_HOME": base,
  }

  options = try Config.from_env(->(name) { from_map(old, name) })
  try Test.eq(
    [options.providers[options.provider].api, options.model, options.state_dir, options.data_dir],
    ["openai_responses", "m", "#{base}/agc-agent", "#{base}/agc-agent"],
  )

  try Dir.mkdir("#{base}/finn")
  options = try Config.from_env(->(name) { from_map({"XDG_STATE_HOME": base, "XDG_DATA_HOME": base}, name) })
  try Test.eq([options.state_dir, options.data_dir], ["#{base}/finn", "#{base}/finn"])
  Path.remove(base)
end

private

def from_map(values: Map[String, String], name: String) -> Result[String]
  case values.get(name)
    some(value) -> ok(value)
    none -> error("not set")
  end
end

def api_env(name: String, api: String) -> Result[String]
  return ok(api) if name == "FINN_API"

  env(name, "")
end

def env(name: String, window: String) -> Result[String]
  case name
    "FINN_CONTEXT_WINDOW" -> ok(window)
    "FINN_STATE_DIR" -> ok("/state")
    "FINN_DATA_DIR" -> ok("/data")
    _ -> error("not set")
  end
end
