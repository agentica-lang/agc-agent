# The web users file (`webui-users.json` beside the config file): passwords only as scrypt hashes from the
# `password` package, mode 0600, written whole in one step. Seeded records carry a fake hash where the password
# itself is not under test, so this file hashes/verifies only a few times (scrypt is slow by design).

import Password from "pkg/password/password"
import Users from "../src/config/users"

def test_the_users_file_roundtrips_privately_and_verifies() -> Result[Void]
  within_users do |dir|
    path = "#{dir}/webui-users.json"
    try Test.eq(Users.load(path), ok([]))
    added = try Users.add(path, " Ana ", "correct horse battery")
    try Test.eq(added.username, "ana")
    try Test.assert(uuid?(added.user_id), "not a UUIDv4: #{added.user_id}")
    try Test.eq(Users.load(path), ok([added]))
    try Test.eq((try File.stat(path)).mode % 512, 384)
    text = try File.read_text(path)
    try Test.assert(not text.include?("correct horse"), "the file holds the password: #{text}")
    try Test.eq(Password.verify("correct horse battery", added.password_hash), ok(true))
    # A save that cannot write its temp file leaves the old file whole and no temp behind.
    try File.chmod(dir, 0o500)
    try Test.error?(Users.save(path, []))
    try File.chmod(dir, 0o700)
    try Test.eq(Users.load(path), ok([added]))
    Test.eq(Dir.list(dir), ok(["webui-users.json"]))
  end
end

def test_add_refuses_duplicates_bad_names_and_bad_passwords() -> Result[Void]
  within_users do |dir|
    path = "#{dir}/webui-users.json"
    try Users.save(path, [seeded("ana", "0")])
    try File.chmod(path, 0o644)
    loose = Users.load(path)
    try Test.assert(not loose.ok? and loose.message.include?("chmod 600"), loose.message)
    try Test.error?(Users.add(path, "bob", "correct horse battery"))
    try File.chmod(path, 0o600)
    try Test.eq(try Users.load(path), [seeded("ana", "0")])
    # `save` itself refuses the loose file too (it is not a way around `load`), byte for byte intact.
    try File.chmod(path, 0o644)
    intact = try File.read_text(path)
    try Test.error?(Users.save(path, [seeded("ana", "0")]))
    try File.chmod(path, 0o600)
    try Test.eq(try File.read_text(path), intact)
    duplicate = Users.add(path, "ANA", "another password")
    try Test.assert(not duplicate.ok? and duplicate.message.include?("ana"), duplicate.message)
    for bad in ["ab", "a!", "has space", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
      try Test.error?(Users.add(path, bad, "correct horse battery"))
    end

    try Test.error?(Users.add(path, "bob", "short"))
    long_password = [
      "a password that is far too long indeed ",
      "a password that is far too long indeed a password that is far too long indeed ",
      "a password that is far too long indeed a password that is far too long indeed ",
      "a password that is far too long indeed a password that is far too long indeed",
    ].join("")

    try Test.error?(Users.add(path, "bob", long_password))
    try Test.eq((try Users.load(path)).map { |u| u.username }, ["ana"])
    missing_passwd = Users.passwd(path, "bob", "correct horse battery")
    try Test.assert(not missing_passwd.ok? and missing_passwd.message.include?("bob"), missing_passwd.message)
    missing_remove = Users.remove(path, "bob")
    try Test.assert(not missing_remove.ok? and missing_remove.message.include?("bob"), missing_remove.message)
    # A direct save onto a symlink is refused the same way, and its target is untouched.
    intact = try File.read_text(path)
    try File.write_text("#{dir}/target.json", intact)
    try Path.remove(path)
    try File.symlink("#{dir}/target.json", path)
    try Test.error?(Users.save(path, [seeded("ana", "0")]))
    Test.eq(try File.read_text("#{dir}/target.json"), intact)
  end
end

def test_passwd_replaces_the_hash_and_keeps_the_id_and_remove_removes() -> Result[Void]
  within_users do |dir|
    path = "#{dir}/webui-users.json"
    ana = seeded("ana", "0")
    bob = seeded("bob", "1")
    try Users.save(path, [ana, bob])
    changed = try Users.passwd(path, "ANA", "a new battery staple")
    try Test.eq(changed.user_id, ana.user_id)
    try Test.assert(changed.password_hash != ana.password_hash, "the hash was not replaced")
    try Test.eq(try Users.load(path), [changed, bob])
    try Users.remove(path, " Ana ")
    Test.eq((try Users.load(path)).map { |u| u.username }, ["bob"])
  end
end

def test_a_malformed_file_is_refused_and_never_overwritten() -> Result[Void]
  within_users do |dir|
    path = "#{dir}/webui-users.json"
    try File.write_text(path, "{not json")
    try File.chmod(path, 0o600)
    try Test.error?(Users.load(path))
    try Test.error?(Users.add(path, "ana", "correct horse battery"))
    try Test.eq(try File.read_text(path), "{not json")
    # Each body but the hash rows carries a format-valid dummy digest, so it fails for its own reason only.
    record = [
      "\"user_id\":\"123e4567-e89b-42d3-a456-426614174000\",",
      "\"password_hash\":\"scrypt$65536$8$2$AAECAwQFBgcICQoLDA0ODw==$AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\"",
    ].join("")

    no_hash = [
      "\"username\":\"ana\",\"user_id\":\"123e4567-e89b-42d3-a456-426614174000\",",
      "\"password_hash\":\"\"",
    ].join("")

    x_hash = [
      "\"username\":\"ana\",\"user_id\":\"123e4567-e89b-42d3-a456-426614174000\",",
      "\"password_hash\":\"x\"",
    ].join("")

    bad_salt = [
      "\"username\":\"ana\",\"user_id\":\"123e4567-e89b-42d3-a456-426614174000\",",
      "\"password_hash\":\"scrypt$65536$8$2$not-base64!!$AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\"",
    ].join("")

    dup_in_record = "\"username\":\"ana\",\"username\":\"bob\"," + record
    salt = "AAECAwQFBgcICQoLDA0ODw=="
    key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
    key65 = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMDEyMzQ1Njc4OTo7PD0+P0A="
    for body in [
      "{\"users\":[{\"username\":\"Ana\",#{record}}]}",
      "{\"users\":[{\"username\":\"ana\",#{record}},{\"username\":\"ana\",#{record}}]}",
      "{\"users\":[{\"username\":\"ana\",#{record}},{\"username\":\"bob\",#{record}}]}",
      "{\"users\":[{\"username\":\"ana\",\"user_id\":\"nope\",\"password_hash\":\"x\"}]}",
      "{\"users\":[{\"username\":\"ana\",\"password_hash\":\"x\"}]}",
      "{\"users\":[{\"username\":\"ana\",#{record},\"extra\":true}]}",
      "{\"users\":[{\"username\":\"ana\",#{record}}],\"extra\":true}",
      "{\"users\":{}}",
      "{\"users\":[{#{no_hash}}]}",
      "{\"users\":[{#{x_hash}}]}",
      "{\"users\":[{#{bad_salt}}]}",
      body_with_hash("scrypt$1000$8$2$#{salt}$#{key}"),
      body_with_hash("scrypt$65536$33$2$#{salt}$#{key}"),
      body_with_hash("scrypt$65536$8$17$#{salt}$#{key}"),
      body_with_hash("scrypt$2097152$32$16$#{salt}$#{key}"),
      body_with_hash("scrypt$65536$8$2$AAECAwQFBg==$#{key}"),
      body_with_hash("scrypt$65536$8$2$#{salt}$#{key65}"),
      body_with_hash("scrypt$08$8$2$#{salt}$#{key}"),
      "{\"users\":[{\"username\":\"ana\\n\",#{record}}]}",
      "{\"users\":[{\"username\":\"an\\na\",#{record}}]}",
      "{\"users\":[{\"username\":\"ana\",#{record}}],\"users\":[]}",
      "{\"users\":[{#{dup_in_record}}]}",
      "{\"users\":[{\"username\":\"ana\",#{record}}],\"us\\u0065rs\":[]}",
    ]
      try File.write_text(path, body)
      try File.chmod(path, 0o600)
      try Test.error?(Users.load(path))
      try Test.eq(try File.read_text(path), body)
    end

    victim = "{\"users\":[{\"username\":\"ana\",#{record}}]}"
    try File.write_text("#{dir}/victim.json", victim)
    try Path.remove(path)
    try File.symlink("#{dir}/victim.json", path)
    try Test.error?(Users.load(path))
    try Test.error?(Users.add(path, "bob", "correct horse battery"))
    Test.eq(try File.read_text("#{dir}/victim.json"), victim)
  end
end

def test_the_path_is_beside_the_config_file() -> Result[Void]
  given = {"FINN_CONFIG": "/home/ana/.config/finn/config.json"}
  try Test.eq(Users.path(->(n) { from_map(given, n) }), some("/home/ana/.config/finn/webui-users.json"))
  xdg = {"XDG_CONFIG_HOME": "/xdg"}
  try Test.eq(Users.path(->(n) { from_map(xdg, n) }), some("/xdg/finn/webui-users.json"))
  try Test.eq(Users.path(->(n) { from_map({"FINN_CONFIG": "config.json"}, n) }), some("webui-users.json"))
  try Test.eq(Users.path(->(n) { from_map({"FINN_CONFIG": "/config.json"}, n) }), some("/webui-users.json"))
  Test.eq(Users.path(->(_) { error("not set") }), none)
end

def test_load_refuses_an_oversized_file_and_too_many_users() -> Result[Void]
  within_users do |dir|
    path = "#{dir}/webui-users.json"
    dummy = "scrypt$65536$8$2$AAECAwQFBgcICQoLDA0ODw==$AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
    # Doubled to size (a byte at a time would exhaust the step budget); written in two calls (a whole-text
    # write is itself capped at 1 MiB), landing one byte past the load limit.
    big = "x"
    while big.length < 1048575
      big = "#{big}#{big}"
    end

    try File.write_text(path, big.slice(0, 1048575))
    try File.append_text(path, "xx")
    try File.chmod(path, 0o600)
    oversized = Users.load(path)
    try Test.assert(not oversized.ok? and oversized.message.include?("1048576"), oversized.message)
    records: List[String] = []
    n = 0
    while n < 1025
      record = [
        "{\"username\":\"user#{n}\",",
        "\"user_id\":\"123e4567-e89b-42d3-a456-42661417#{1000 + n}\",",
        "\"password_hash\":\"#{dummy}\"}",
      ].join("")

      records = records.push(record)
      n = n + 1
    end

    try File.write_text(path, "{\"users\":[#{records.join(",")}]}")
    try File.chmod(path, 0o600)
    too_many = Users.load(path)
    Test.assert(not too_many.ok? and too_many.message.include?("1024"), too_many.message)
  end
end

def test_save_refuses_a_path_under_a_regular_file() -> Result[Void]
  within_users do |dir|
    blocker = "#{dir}/blocker"
    try File.write_text(blocker, "x")
    path = "#{blocker}/webui-users.json"
    failed = Users.save(path, [seeded("ana", "0")])
    Test.assert(not failed.ok? and failed.message.include?(path), failed.message)
  end
end

def test_snapshot_comparison_spots_each_changed_field() -> Result[Void]
  base = Users.FileSnap(kind: "file", mode: 384, user_id: 1000, size_bytes: 42)
  try Test.eq(Users.changed?(base, base), false)
  try Test.eq(Users.changed?(base, Users.FileSnap(kind: "link", mode: 384, user_id: 1000, size_bytes: 42)), true)
  try Test.eq(Users.changed?(base, Users.FileSnap(kind: "file", mode: 420, user_id: 1000, size_bytes: 42)), true)
  try Test.eq(Users.changed?(base, Users.FileSnap(kind: "file", mode: 384, user_id: 999, size_bytes: 42)), true)
  try Test.eq(Users.changed?(base, Users.FileSnap(kind: "file", mode: 384, user_id: 1000, size_bytes: 43)), true)
  Test.eq(
    Users.changed?(base, Users.FileSnap(kind: "file", mode: 384, user_id: 1000, size_bytes: 42, content_hash: "abc")),
    true,
  )
end

def test_refusal_fails_closed_without_an_owner() -> Result[Void]
  path = "/finn/webui-users.json"
  try Test.eq(
    Users.refusal(path, 384, 1000, none),
    some("#{path} cannot be proved to belong to this user: its users are not used"),
  )

  try Test.eq(Users.refusal(path, 384, 1000, some(1000)), none)
  by_other = Users.refusal(path, 384, 1000, some(999)).unwrap_or("")
  try Test.assert(by_other.include?("another user"), by_other)
  loose = Users.refusal(path, 420, 1000, some(1000)).unwrap_or("")
  Test.assert(loose.include?("chmod 600"), loose)
end

private

def within_users(body: Fn[String, Result[Void]]) -> Result[Void]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  dir = "#{tmp}/agc-users-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  result = body.call(dir)
  _ = Path.remove(dir)
  result
end

def seeded(username: String, number: String) -> Users.Account
  Users.Account(
    username: username,
    user_id: "123e4567-e89b-42d3-a456-42661417400#{number}",
    password_hash: "scrypt$65536$8$2$AAECAwQFBgcICQoLDA0ODw==$AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=",
  )
end

def body_with_hash(hash: String) -> String
  (
    "{\"users\":[{\"username\":\"ana\",\"user_id\":\"123e4567-e89b-42d3-a456-426614174000\",\"password_hash\":\"#{hash}\"}]}"
  )
end

def from_map(values: Map[String, String], name: String) -> Result[String]
  case values.get(name)
    some(found) -> ok(found)
    none -> error("not set")
  end
end

def uuid?(text: String) -> Bool
  parts = text.split("-")
  return false if parts.size != 5
  return false if parts.map { |part| part.size } != [8, 4, 4, 4, 12]

  parts[2].start_with?("4") and "89ab".include?(parts[3].slice(0, 1))
end
