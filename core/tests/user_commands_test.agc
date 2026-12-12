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

def test_typed_line_discards_escape_sequences_and_keeps_paste_content() -> Result[Void]
  arrows = bytes_of("ab") + [27, 91, 65] + bytes_of("c")
  arrows = arrows + [27, 91, 72] + [27, 79, 72] + bytes_of("d")
  arrows = arrows + [27, 120] + bytes_of("e") + [10]
  try Test.eq(Users.read_typed_line(byte_source(arrows)), ok("abcde"))
  paste = [27, 91, 50, 48, 48, 126] + bytes_of("pasted !") + [27, 91, 50, 48, 49, 126] + [13]
  Test.eq(Users.read_typed_line(byte_source(paste)), ok("pasted !"))
end

def test_typed_line_backspace_erases_a_whole_character_and_ctrl_c_cancels() -> Result[Void]
  typed = bytes_of("aé") + [127] + bytes_of("b") + [10]
  try Test.eq(Users.read_typed_line(byte_source(typed)), ok("ab"))
  try Test.error?(Users.read_typed_line(byte_source(bytes_of("ab") + [3])))
  Test.error?(Users.read_typed_line(byte_source(bytes_of("ab"))))
end

def test_typed_line_escaped_terminators_still_end_or_cancel() -> Result[Void]
  try Test.eq(Users.read_typed_line(byte_source(bytes_of("a") + [27, 10])), ok("a"))
  try Test.error?(Users.read_typed_line(byte_source(bytes_of("a") + [27, 3])))
  try Test.error?(Users.read_typed_line(byte_source(bytes_of("a") + [27, 4])))
  try Test.eq(Users.read_typed_line(byte_source(bytes_of("a") + [27, 91, 10])), ok("a"))
  try Test.eq(Users.read_typed_line(byte_source(bytes_of("a") + [27, 79, 10])), ok("a"))
  try Test.error?(Users.read_typed_line(byte_source(bytes_of("a") + [27, 91, 3])))
  Test.error?(Users.read_typed_line(byte_source(bytes_of("a") + [4])))
end

def test_stdin_chunks_fold_lines_with_and_without_a_final_lf() -> Result[Void]
  # No trailing LF: the final line is accepted as `IO.gets` read it.
  no_lf = try Users.fold_stdin_chunk(Users.StdinLines(), "pass-one\npass-two".bytes)
  try Test.eq(try Users.finish_stdin_lines(no_lf), ["pass-one", "pass-two"])
  crlf = try Users.fold_stdin_chunk(Users.StdinLines(), "pw-one\r\npw-two\r\n".bytes)
  try Test.eq(try Users.finish_stdin_lines(crlf), ["pw-one", "pw-two"])
  split = try Users.fold_stdin_chunk(Users.StdinLines(), "pass-one\npass-".bytes)
  folded = try Users.fold_stdin_chunk(split, "two".bytes)
  Test.eq(try Users.finish_stdin_lines(folded), ["pass-one", "pass-two"])
end

def test_stdin_chunks_refuse_a_huge_line_and_invalid_utf8() -> Result[Void]
  # Every item is 97 or 10, so in 0..255 as `Bytes.from_list` requires.
  huge_chunk = Bytes.from_list(repeated(97, 5000) + [10]).unwrap!
  huge = try Users.fold_stdin_chunk(Users.StdinLines(), huge_chunk)
  lines = try Users.finish_stdin_lines(huge)
  try Test.eq(lines[0].bytes.size, 4096)
  try Test.assert(Password.problem(lines[0]) != "", "a kept 4096-byte line was not refused")
  bad = Users.fold_stdin_chunk(Users.StdinLines(), Bytes.from_list([255, 254, 10]).unwrap!)
  Test.error?(bad)
end

def test_typed_line_keeps_at_most_4096_bytes() -> Result[Void]
  line = try Users.read_typed_line(byte_source(repeated(97, 5000) + [10]))
  try Test.eq(line.bytes.size, 4096)
  Test.assert(Password.problem(line) != "", "a kept 4096-byte password was not refused")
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
  Users.Account(
    username: "ana",
    user_id: "123e4567-e89b-42d3-a456-426614174000",
    password_hash: "scrypt$65536$8$2$AAECAwQFBgcICQoLDA0ODw==$AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=",
  )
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

def bytes_of(text: String) -> List[Int] = text.bytes.to_a

def byte_source(bytes: List[Int]) -> Fn[Result[Int]]
  ch: Channel[Int] = Channel.new(bytes.size + 1)
  for byte in bytes
    _ = ch.send(byte, 1000)
  end

  ch.close
  -> { ch.recv(1000) }
end

def repeated(byte: Int, count: Int) -> List[Int]
  out: List[Int] = []
  while out.size < count
    out = out.push(byte)
  end

  out
end

def account_of(found: Optional[Users.Account]) -> Result[Users.Account]
  case found
    some(account) -> ok(account)
    none -> error("no user")
  end
end
