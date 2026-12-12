# The `finn user` commands (`Users.run`) with the config folder, stdin and the hidden prompt injected. A seeded
# user carries a fake hash where the password itself is not under test, so this file hashes/verifies only a few
# times (scrypt is slow by design).

import Password from "pkg/password/password"
import Cli from "../src/config/cli"
import Users from "../src/config/users"

def test_user_commands_read_passwords_from_the_injected_stdin() -> Result[Void]
  within_users do |dir|
    read = config_env("#{dir}/config.json")
    path = "#{dir}/webui-users.json"
    two = ["correct horse battery", "correct horse battery"]
    added = try Users.run(
      try Cli.parse(["user", "add", "Bob", "--password-stdin"]),
      read,
      stdin_lines(two),
      &never_asked,
    )

    try Test.eq(added, "added user bob")
    stored = try Users.load(path)
    try Test.eq(Password.verify("correct horse battery", stored[0].password_hash), ok(true))
    mismatched = Users.run(
      try Cli.parse(["user", "add", "ana", "--password-stdin"]),
      read,
      stdin_lines(["correct horse battery", "a different battery"]),
      &never_asked,
    )

    try Test.assert(not mismatched.ok? and mismatched.message.include?("do not match"), mismatched.message)
    try Test.eq((try Users.load(path)).map { |u| u.username }, ["bob"])
    short = Users.run(
      try Cli.parse(["user", "add", "ana", "--password-stdin"]),
      read,
      stdin_lines(["correct horse battery"]),
      &never_asked,
    )

    try Test.error?(short)
    try Users.save(path, stored + [seeded_ana()])
    listed = try Users.load(path)
    text = try Users.run(try Cli.parse(["user", "list"]), read, stdin_lines([]), &never_asked)
    try Test.eq(text, "ana\nbob")
    try Test.assert(not text.include?(listed[0].password_hash) and not text.include?("scrypt"), text)
    before = (try account_of(try Users.find(path, "bob"))).password_hash
    changed = try Users.run(
      try Cli.parse(["user", "passwd", "bob", "--password-stdin"]),
      read,
      stdin_lines(["a new battery staple", "a new battery staple"]),
      &never_asked,
    )

    try Test.eq(changed, "changed the password of user bob")
    after = (try account_of(try Users.find(path, "bob"))).password_hash
    try Test.assert(after != before, "the hash was not replaced")
    try Test.eq(
      try Users.run(try Cli.parse(["user", "remove", "bob"]), read, stdin_lines([]), &never_asked),
      "removed user bob",
    )

    Test.eq((try Users.load(path)).map { |u| u.username }, ["ana"])
  end
end

def test_user_commands_ask_twice_when_the_password_is_not_from_stdin() -> Result[Void]
  within_users do |dir|
    read = config_env("#{dir}/config.json")
    path = "#{dir}/webui-users.json"
    added = try Users.run(try Cli.parse(["user", "add", "ana"]), read, stdin_lines([]), &hidden_answer)
    try Test.eq(added, "added user ana")
    before = (try account_of(try Users.find(path, "ana"))).password_hash
    mismatched = Users.run(try Cli.parse(["user", "passwd", "ana"]), read, stdin_lines([]), &swapped_answer)
    try Test.assert(not mismatched.ok? and mismatched.message.include?("do not match"), mismatched.message)
    after = (try account_of(try Users.find(path, "ana"))).password_hash
    Test.eq(after, before)
  end
end

private

def within_users(body: Fn[String, Result[Void]]) -> Result[Void]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  dir = "#{tmp}/agc-user-commands-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  result = body.call(dir)
  _ = Path.remove(dir)
  result
end

def seeded_ana() -> Users.Account
  Users.Account(username: "ana", user_id: "123e4567-e89b-42d3-a456-426614174000", password_hash: "scrypt$seeded")
end

def from_map(values: Map[String, String], name: String) -> Result[String]
  case values.get(name)
    some(found) -> ok(found)
    none -> error("not set")
  end
end

def config_env(config_path: String) -> Fn[String, Result[String]]
  values = {"FINN_CONFIG": config_path}
  ->(name) { from_map(values, name) }
end

def stdin_lines(lines: List[String]) -> Fn[Int, Result[String]] = ->(index) { line_at(lines, index) }

def line_at(lines: List[String], index: Int) -> Result[String]
  return ok(lines[index]) if index < lines.size

  error("end of input")
end

def never_asked(prompt: String) -> Result[String] = error("the terminal was asked (#{prompt})")

def hidden_answer(_prompt: String) -> Result[String] = ok("first-password")

# The opposite answers, so the two asked passwords differ.
def swapped_answer(prompt: String) -> Result[String]
  if prompt.include?("Repeat")
    ok("first-password")
  else
    ok("second-password")
  end
end

def account_of(found: Optional[Users.Account]) -> Result[Users.Account]
  case found
    some(account) -> ok(account)
    none -> error("no user")
  end
end
