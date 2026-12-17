## The web users: the accounts of the web UI login, in `webui-users.json` beside the user's config file
## (`{"users": [{"username", "user_id", "password_hash"}]}`), mode 0600, written whole in one step. A password is
## kept only as the scrypt hash of the `password` package; `user_id` is a random UUIDv4 minted at creation, the
## stable id a later passkey registration belongs to. This module never imports http or session, so the server's
## login (a later phase) reads the file through it, re-read at each attempt.
##
## `finn user add|passwd|list|remove` (see `Cli`) runs through `run`, offline: no server needed. The new password
## is asked twice, hidden on a terminal, or read as two lines of stdin; it is never an argument, and a password is
## taken as it is typed (never stripped). A file that does not load is refused whole and never overwritten, and
## `save` refuses the same file `load` does — not a regular file, readable by others, or another user's — so
## neither side ever works from, or writes over, a file neither trusts. The commands are for one operator at a
## time: two running at once can lose the first save (last writer wins; the file itself is never torn, by the
## rename-over in `save`).

import Password from "pkg/password/password"
import Regex from "std/regex"
import Cli from "cli"
import Permissions from "../approval/permissions"
import Auth from "../providers/auth"
import Xdg from "../xdg"

FILE = "webui-users.json"

struct Account
  username: String
  user_id: String
  password_hash: String
end

## The stdin read so far (`fold_stdin_chunk`): the lines complete, and the bytes of the line still coming.
struct StdinLines
  lines: List[String] = []
  current: List[Int] = []
end

## What an lstat of the users file said, kept so the file can be checked again later (`load` after reading,
## `save` before replacing) and a change refused.
struct FileSnap
  kind: String
  mode: Int
  user_id: Int
  size_bytes: Int
  ## The SHA-256 of the file's bytes, when the snapshot read them (`snapshot`); empty when it did not (the
  ## lstat-only snapshots `load`/`save` compare — a same-size rewrite is invisible to those, which is why a
  ## caller that must notice one uses `snapshot`).
  content_hash: String = ""
end

## Where the file is: beside the user's config file (`FINN_CONFIG`, else the default `config.json` when it is
## there), else in the default config folder, so a first `finn user add` works before any config file exists;
## none without a home folder.
def path(read: Fn[String, Result[String]]) -> Optional[String]
  for given in option_list(Permissions.config_path(read))
    return some(beside(given))
  end

  Xdg.config_home(read).map { |base| "#{base}/finn/#{FILE}" }
end

## The username as it is stored: no spaces around it, in lowercase, so "Ana" and "ana" are one user.
def normalize(username: String) -> String = username.strip.downcase

## Why a username is refused (a phrase that goes after the name), or none when it is fine (as stored, normalized).
def username_problem(username: String) -> Optional[String]
  if username.length < 3 or username.length > 32
    return some("must be 3 to 32 characters long (it has #{username.length})")
  end

  return some("may have only letters, numbers, dots, dashes and underscores") if not valid?(username)

  none
end

## The users of the file at `path`, none when it is missing. A file that is there but does not load — not a
## regular file, readable by others, another user's, invalid JSON, a wrong shape, a record that is not as `add`
## writes it, a duplicate — is an error, so no caller ever works from (or writes over) a part of it. The mode
## and owner are refused as `auth.json` is (`Auth.refusal`): anyone who can rewrite a hash must not be able to
## make it theirs, nor even read the hashes offline.
def load(path: String) -> Result[List[Account]]
  owner = Auth.owner(->(name) { System.env(name) })
  case File.lstat(path)
    ok(info) -> load_found(path, snap_of(info), owner)
    error(e) if e.kind == "io.not_found" -> ok([])
    error(e) -> error("#{path}: #{e.message}", kind: e.kind)
  end
end

## The snapshot of the file at `path`, with the checks `load` makes before reading (regular file, private,
## this user's, within the size limit — refused by the lstat size before anything is read), and the SHA-256 of
## its bytes in `content_hash`: `none` when the file is missing. A caller that may re-read the file later (a
## web session revalidating) compares snapshots with `changed?` to know whether the file changed since —
## content included, so a same-size rewrite counts — and re-loads only then.
def snapshot(path: String) -> Result[Optional[FileSnap]]
  owner = Auth.owner(->(name) { System.env(name) })
  case File.lstat(path)
    ok(info) ->
      snap = snap_of(info)
      return error("#{path}: not a regular file") if snap.kind != "file"

      for why in option_list(refusal(path, snap.mode, snap.user_id, owner))
        return error(why)
      end

      if snap.size_bytes > MAX_USERS_FILE_BYTES
        return error("#{path}: over the #{MAX_USERS_FILE_BYTES} byte limit of a users file")
      end

      # The size was refused first, so this read is bounded; the hash is what makes a same-size rewrite (a
      # password change: hashes are fixed-length) visible to `changed?`, which metadata alone cannot see. The
      # path is lstat-ed again after the read, as `load` re-checks after its read: a swap in between refuses
      # rather than returning a snapshot that describes neither file (metadata of the first, hash of the bytes
      # read).
      text = try File.read_text(path)
      hashed = snap.with(content_hash: OpenSSL.Digest.sha256_hexdigest(text.bytes))
      case File.lstat(path)
        ok(now) -> return error("#{path}: changed while it was being read") if changed?(snap, snap_of(now))
        error(e) -> return error("#{path}: #{e.message}", kind: e.kind)
      end

      ok(some(hashed))
    error(e) if e.kind == "io.not_found" -> ok(none)
    error(e) -> error("#{path}: #{e.message}", kind: e.kind)
  end
end

## Whether two snapshots of (presumably) the same file differ in kind, mode, owner, size or content hash.
def changed?(before: FileSnap, now: FileSnap) -> Bool
  differ = before.kind != now.kind or before.mode != now.mode or before.user_id != now.user_id
  differ or before.size_bytes != now.size_bytes or before.content_hash != now.content_hash
end

# Why the users file at `path`, which is there, is not used or not overwritten, as for `auth.json`: others may
# read it, or another user owns it, or `owner` (this process's, as `Auth.load` is given it) cannot be proved —
# refused either way, never skipped.
def refusal(path: String, mode: Int, user_id: Int, owner: Optional[Int]) -> Optional[String]
  return some("#{path} may be read by others: its users are not used (chmod 600 #{path})") if mode % 64 != 0

  for wanted in option_list(owner)
    return some("#{path} belongs to another user: its users are not used") if wanted != user_id

    return none
  end

  # No owner could be proved for this process: fail closed rather than skip the check.
  some("#{path} cannot be proved to belong to this user: its users are not used")
end

## Writes `accounts` to `path` whole: a new private (0600) temp file beside it, then one rename over it, so a
## reader sees the old file or the new one, never a part. An existing file is refused as `load` refuses it (not
## a regular file, readable by others, another user's) and checked again the moment before the rename-over, and
## the records are validated as `load` validates them, so `save` is never a way around the store's checks; a
## missing file is made new, private from the start. Only a missing file (`io.not_found`) is made new: any
## other lstat error (a path under a regular file, say) is an error naming the path, never an unchecked pass.
def save(path: String, accounts: List[Account]) -> Result[Void]
  return error("no path for the users file") if path.empty?

  owner = Auth.owner(->(name) { System.env(name) })
  existing: Optional[FileSnap] = none
  case File.lstat(path)
    ok(info) ->
      return error("#{path}: not a regular file") if info.kind != "file"

      for why in option_list(refusal(path, info.mode, info.user_id, owner))
        return error(why)
      end

      existing = some(snap_of(info))
    error(e) if e.kind == "io.not_found" -> nil
    error(e) -> return error("#{path}: #{e.message}", kind: e.kind)
  end

  try validated(path, accounts)
  folder = folder_of(path)
  if not folder.empty?
    try Dir.mkdir(folder)
  end

  temp = "#{path}.#{OpenSSL.Random.hex(8)}.tmp"
  write_result = written(temp, JSON.encode(UsersFile(users: accounts)))
  moved = case write_result
    ok(_) -> replace_checked(temp, path, existing)
    error(e) -> error(e.message, kind: e.kind)
  end

  if not moved.ok?
    _ = Path.remove(temp)
  end

  moved
end

## The user of `username` (normalized for the lookup) in the file at `path`, or none.
def find(path: String, username: String) -> Result[Optional[Account]]
  ok(account_of(try load(path), normalize(username)))
end

## Adds a user: the name normalized and checked, the password checked and hashed. An existing name is an error
## (`users.exists`).
def add(path: String, username: String, password: String) -> Result[Account]
  name = try checked_name(username)
  accounts = try load(path)
  return error("user #{name} already exists", kind: "users.exists") if account_of(accounts, name).some?

  account = Account(username: name, user_id: new_user_id(), password_hash: try hashed(password))
  try save(path, accounts.push(account))
  ok(account)
end

## Changes the password of a user, keeping its `user_id`. A missing name is an error (`users.missing`).
def passwd(path: String, username: String, password: String) -> Result[Account]
  name = try checked_name(username)
  accounts = try load(path)
  changed: List[Account] = []
  replacement: Optional[Account] = none
  for account in accounts
    if account.username == name
      updated = Account(username: name, user_id: account.user_id, password_hash: try hashed(password))
      replacement = some(updated)
      changed = changed.push(updated)
    else
      changed = changed.push(account)
    end
  end

  for updated in option_list(replacement)
    try save(path, changed)
    return ok(updated)
  end

  error("no user named #{name}", kind: "users.missing")
end

## Removes a user. A missing name is an error (`users.missing`).
def remove(path: String, username: String) -> Result[Void]
  name = try checked_name(username)
  accounts = try load(path)
  return error("no user named #{name}", kind: "users.missing") if account_of(accounts, name).none?

  save(path, accounts.select { |account| account.username != name })
end

## The usernames, sorted: all a `list` ever prints (never a hash or an id).
def usernames(accounts: List[Account]) -> List[String] = accounts.map { |account| account.username }.sort

## Runs a `finn user` command at the file `path(read)` names and returns what to print (empty for `list` with no
## users). `read_line` is the n-th line of stdin (for `--password-stdin`); `ask` asks hidden on the terminal, its
## argument the prompt. A missing config folder is an error.
def run(
  command: Cli.Command,
  read: Fn[String, Result[String]],
  read_line: Fn[Int, Result[String]],
  ask: Fn[String, Result[String]],
) -> Result[String]
  case path(read)
    some(found) -> run_at(command, found, read_line, ask)
    none -> error("no config folder: set FINN_CONFIG, XDG_CONFIG_HOME or HOME")
  end
end

## Asks `prompt` on the terminal without echo (raw mode, as `finn login` hides its key): the typed line, taken
## as typed. Without a terminal it is an error that names `--password-stdin`.
def ask_hidden(prompt: String) -> Result[String]
  if not Terminal.tty?(Terminal.Stream.Stdin)
    return error("ask for the password on a terminal, or use --password-stdin")
  end

  try Terminal.raw(on: true)
  print(prompt)
  IO.flush()
  result = read_typed_line(&terminal_byte)
  _ = Terminal.raw(on: false)
  print("\n")
  result
end

## The line typed on a terminal, byte by byte from `read_byte` (each call the next byte; an error is the end of
## the input): escape sequences (arrows, Home, a bracketed paste's markers) are discarded whole, their content
## kept; backspace (DEL or Ctrl-H) erases a whole character, a multibyte one included; Ctrl-C cancels; Enter
## ends, Ctrl-D is the end of the input — also when one of them comes right after an ESC, where it is not
## swallowed as escape payload. Other control bytes are ignored. At most 4096 bytes are kept — the rest of the
## line is read but not kept, so
## the password checks refuse it by name instead of the line growing without bound.
def read_typed_line(read_byte: Fn[Result[Int]]) -> Result[String]
  typed: List[Int] = []
  while true
    byte = try read_byte.call()
    return error("password entry cancelled") if byte == 3
    return password_of(typed) if byte == 10 or byte == 13
    return error("end of input while reading the password") if byte == 4

    if byte == 27
      escaped = try discard_escape(read_byte)
      return error("password entry cancelled") if escaped == Escape.Cancelled
      return password_of(typed) if escaped == Escape.Ended
    elsif byte == 127 or byte == 8
      if not typed.empty?
        typed = pop_char(typed)
      end
    elsif byte >= 32 and typed.size < MAX_TYPED_BYTES
      typed = typed.push(byte)
    end
  end

  error("end of input while reading the password")
end

## The stdin lines a command with `--password-stdin` will read (the first two); for any other command a reader
## that only errors, so nothing is read.
def stdin_reader(command: Cli.Command) -> Fn[Int, Result[String]]
  case command
    Cli.Command.UserAdd(_, Cli.PasswordInput.Stdin), Cli.Command.UserPasswd(_, Cli.PasswordInput.Stdin) ->
      stdin_lines_reader(read_stdin_lines())
    _ -> ->(_) { error("no password is read from stdin for this command") }
  end
end

## Folds one chunk of stdin into `state`: bytes up to each LF complete a line (strict UTF-8, one trailing CR
## stripped as a CRLF's), at most MAX_TYPED_BYTES of a line kept — the rest is read past but not held, so a
## huge line is refused by the password checks instead of being allocated whole first.
def fold_stdin_chunk(state: StdinLines, chunk: Bytes) -> Result[StdinLines]
  lines = state.lines
  current = state.current
  for byte in chunk.to_a
    if byte == 10
      lines = lines.push(try line_text(current))
      current = []
    elsif current.size < MAX_TYPED_BYTES
      current = current.push(byte)
    end
  end

  ok(StdinLines(lines: lines, current: current))
end

## The lines of `state` at the end of stdin: a final line without its LF counts (as `IO.gets` read it), and
## lines already complete are kept as they are.
def finish_stdin_lines(state: StdinLines) -> Result[List[String]]
  return ok(state.lines.push(try line_text(state.current))) if state.lines.size < 2 and not state.current.empty?

  ok(state.lines)
end

private

HEX_VALUES = {
  "0": 0, "1": 1, "2": 2, "3": 3, "4": 4, "5": 5, "6": 6, "7": 7, "8": 8, "9": 9, "a": 10, "b": 11, "c": 12, "d": 13,
  "e": 14, "f": 15,
}

# The bytes of a typed or stdin password line that are kept; past it the line is still read to its end but not
# kept, so a huge line is refused by the password checks instead of being held whole in memory.
MAX_TYPED_BYTES = 4096

# The bounds of a `password` package digest (see `hash_problem`): 6 fields, cost a power of 2 from 1024, block
# size at most 32, parallelism at most 16, work at most 256 MiB, salt 8..64 bytes, key 16..64 bytes.
HASH_FIELDS = 6
HASH_MIN_COST = 1024
HASH_MAX_BLOCK_SIZE = 32
HASH_MAX_PARALLELISM = 16
HASH_MAX_WORK_BYTES = 268_435_456
HASH_MIN_SALT_BYTES = 8
HASH_MAX_SALT_BYTES = 64
HASH_MIN_KEY_BYTES = 16
HASH_MAX_KEY_BYTES = 64

# The bounds of the file itself, for a store re-read at every login (a later phase): at most 1 MiB on disk
# (refused by the lstat size, before the read) and at most 1024 users — ample for an operator-managed list.
MAX_USERS_FILE_BYTES = 1_048_576
MAX_USERS = 1024

struct UsersFile
  users: List[Account]
end

# What an escape sequence came to: discarded whole, or a byte that ends/cancels the line was its payload, so
# it surfaces instead of being swallowed (ESC+Enter ends the line, ESC+Ctrl-C cancels, ESC+Ctrl-D ends input).
enum Escape
  Discarded
  Ended
  Cancelled
end

def run_at(
  command: Cli.Command,
  path: String,
  read_line: Fn[Int, Result[String]],
  ask: Fn[String, Result[String]],
) -> Result[String]
  case command
    Cli.Command.UserList -> ok(usernames(try load(path)).join("\n"))
    Cli.Command.UserRemove(name) ->
      try remove(path, name)
      ok("removed user #{normalize(name)}")
    Cli.Command.UserAdd(name, input) ->
      checked = try checked_name(name)
      accounts = try load(path)
      return error("user #{checked} already exists", kind: "users.exists") if account_of(accounts, checked).some?

      password = try asked_twice(input, "Password: ", "Repeat password: ", read_line, ask)
      try add(path, checked, password)
      ok("added user #{checked}")
    Cli.Command.UserPasswd(name, input) ->
      checked = try checked_name(name)
      accounts = try load(path)
      return error("no user named #{checked}", kind: "users.missing") if account_of(accounts, checked).none?

      password = try asked_twice(input, "New password: ", "Repeat new password: ", read_line, ask)
      try passwd(path, checked, password)
      ok("changed the password of user #{checked}")
    Cli.Command.Serve, Cli.Command.Version, Cli.Command.Help, Cli.Command.UserHelp -> error("not a user command")
  end
end

def asked_twice(
  input: Cli.PasswordInput,
  first_prompt: String,
  repeat_prompt: String,
  read_line: Fn[Int, Result[String]],
  ask: Fn[String, Result[String]],
) -> Result[String]
  first = try get_password(input, first_prompt, 0, read_line, ask)
  repeat = try get_password(input, repeat_prompt, 1, read_line, ask)
  return error("the passwords do not match") if first != repeat

  ok(first)
end

def get_password(
  input: Cli.PasswordInput,
  prompt: String,
  index: Int,
  read_line: Fn[Int, Result[String]],
  ask: Fn[String, Result[String]],
) -> Result[String]
  case input
    Cli.PasswordInput.Hidden -> ask.call(prompt)
    Cli.PasswordInput.Stdin -> read_line.call(index)
  end
end

def terminal_byte() -> Result[Int]
  chunk = try IO.read_bytes(1)
  return error("end of input while reading the password") if chunk.empty?

  ok(chunk[0])
end

# The rest of an escape sequence whose ESC was just read, discarded whole: a CSI sequence (`ESC [ …` up to its
# final byte, so arrows, Home and the `ESC[200~`/`ESC[201~` paste markers go but pasted text stays), an SS3
# sequence (`ESC O x`), or ESC plus one char. A terminator byte (Ctrl-C, Enter, Ctrl-D) anywhere in it is
# surfaced, never eaten as payload.
def discard_escape(read_byte: Fn[Result[Int]]) -> Result[Escape]
  byte = try read_byte.call()
  return error("end of input while reading the password") if byte == 4

  outcome = escape_outcome(byte)
  return ok(outcome) if outcome != Escape.Discarded

  if byte == 91
    while true
      next_byte = try read_byte.call()
      return error("end of input while reading the password") if next_byte == 4

      outcome = escape_outcome(next_byte)
      return ok(outcome) if outcome != Escape.Discarded
      return ok(Escape.Discarded) if next_byte >= 64 and next_byte <= 126
    end
  elsif byte == 79
    extra = try read_byte.call()
    return error("end of input while reading the password") if extra == 4

    return ok(escape_outcome(extra))
  end

  ok(Escape.Discarded)
end

def escape_outcome(byte: Int) -> Escape
  case byte
    3 -> Escape.Cancelled
    10, 13 -> Escape.Ended
    _ -> Escape.Discarded
  end
end

# `typed` without its last character: its last byte, and the continuation bytes (128..191) before it back to the
# lead byte, so erasing after a multibyte character never orphans half of it.
def pop_char(typed: List[Int]) -> List[Int]
  cut = typed.size - 1
  while cut > 0 and typed[cut] >= 128 and typed[cut] <= 191
    cut = cut - 1
  end

  typed.take(cut)
end

def password_of(typed: List[Int]) -> Result[String]
  # Every item is a byte read from the terminal or stdin, so in 0..255 as `Bytes.from_list` requires.
  String.from_bytes(Bytes.from_list(typed).unwrap!)
end

# The two lines a password is asked from, read in chunks: a line is decoded strict UTF-8 (as a typed one is)
# and at most MAX_TYPED_BYTES of it are kept — the rest is read to the line's end but not held, so a huge line
# is refused by the password checks instead of being allocated whole first. More of stdin is not read, so an
# endless stdin cannot grow this either. A final line without LF counts, its trailing CR stripped like a CRLF.
def read_stdin_lines() -> Result[List[String]]
  state = StdinLines()
  while state.lines.size < 2
    chunk = try IO.read_bytes(4096)
    return finish_stdin_lines(state) if chunk.empty?

    state = try fold_stdin_chunk(state, chunk)
  end

  ok(state.lines)
end

# A read line as text: one trailing CR (of a CRLF, or at the end of input) is the terminator's, not the
# password's.
def line_text(bytes: List[Int]) -> Result[String]
  kept = bytes
  if not kept.empty? and kept[kept.size - 1] == 13
    kept = kept.take(kept.size - 1)
  end

  password_of(kept)
end

def stdin_lines_reader(lines: Result[List[String]]) -> Fn[Int, Result[String]] = ->(index) { line_from(lines, index) }

def line_from(lines: Result[List[String]], index: Int) -> Result[String]
  found = try lines
  return ok(found[index]) if index < found.size

  error("end of input while reading the password from stdin")
end

def checked_name(username: String) -> Result[String]
  normalized = normalize(username)
  for why in option_list(username_problem(normalized))
    return error("invalid username #{username.inspect}: #{why}", kind: "users.invalid")
  end

  ok(normalized)
end

def valid?(username: String) -> Bool = Regex.match?(username, /^[a-z0-9._-]+$/)

def uuid?(text: String) -> Bool
  Regex.match?(text, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)
end

def new_user_id() -> String
  hex = OpenSSL.Random.hex(16)
  variant = "89ab".slice(hex_value(hex.slice(16, 1)) % 4, 1)
  "#{hex.slice(0, 8)}-#{hex.slice(8, 4)}-4#{hex.slice(13, 3)}-#{variant}#{hex.slice(17, 3)}-#{hex.slice(20, 12)}"
end

# The value of one hex digit of `Random.hex` output (0 when it is somehow not one: it always is).
def hex_value(digit: String) -> Int = HEX_VALUES.get(digit).unwrap_or(0)

def hashed(password: String) -> Result[String]
  problem = Password.problem(password)
  return error(lower_first(problem), kind: "users.invalid") if not problem.empty?

  Password.hash(password)
end

def lower_first(text: String) -> String = "#{text.slice(0, 1).downcase}#{text.slice(1, text.length - 1)}"

def account_of(accounts: List[Account], username: String) -> Optional[Account]
  case accounts.find { |account| account.username == username }
    ok(found) -> some(found)
    error(_) -> none
  end
end

def snap_of(info: File.Info) -> FileSnap
  FileSnap(kind: info.kind, mode: info.mode, user_id: info.user_id, size_bytes: info.size_bytes)
end

def load_found(path: String, snap: FileSnap, owner: Optional[Int]) -> Result[List[Account]]
  return error("#{path}: not a regular file") if snap.kind != "file"

  for why in option_list(refusal(path, snap.mode, snap.user_id, owner))
    return error(why)
  end

  # Refused by the size the lstat already gave, before the file is read whole into memory.
  if snap.size_bytes > MAX_USERS_FILE_BYTES
    return error("#{path}: over the #{MAX_USERS_FILE_BYTES} byte limit of a users file")
  end

  case decoded(path)
    ok(file) -> after_read(path, file, snap)
    error(e) -> error(e)
  end
end

# The checks of `load`, once more after the read: the path is lstat-ed again and any change of kind, mode,
# owner or size since the first lstat refuses the file. The stdlib offers no stat of an open handle
# (`File.fstat` does not exist), so this narrows the check-then-read race without closing it: a swap away and
# back between the two lstats — to a FIFO that stalls the read, then restored — is not caught.
def after_read(path: String, file: UsersFile, snap: FileSnap) -> Result[List[Account]]
  case File.lstat(path)
    ok(info) ->
      return error("#{path}: changed while it was being read: its users are not used") if changed?(snap, snap_of(info))

      validated(path, file.users)
    error(e) -> error("#{path}: #{e.message}", kind: e.kind)
  end
end

def decoded(path: String) -> Result[UsersFile]
  text = try File.read_text(path)
  # Strict, so an unknown key is refused here instead of being silently stripped by the next save; but duplicate
  # or escaped keys collapse (last wins) even then, so they are refused first (`duplicate_key?`). A decode
  # error may quote the file (its hashes): only its place is said.
  return error("#{path}: duplicate or escaped key in the users file") if duplicate_key?(text)

  case JSON.decode(text, UsersFile, true)
    ok(file) -> ok(file)
    error(_) -> error("#{path}: not a users file (invalid JSON, or not {\"users\": [...]})")
  end
end

# Whether `text` names a key twice within one object (at any depth: the top object and the account objects in
# its array), or spells a key with an escape, in one linear scan (strings and escapes honored, nesting
# tracked per object by depth): the file is at most 1 MiB here. An escaped key (`"us\u0065rs"`) is refused
# rather than unescaped for comparison — `save` never writes one, so refusing it by name is clearer than
# risking a spelling the decoder reads differently than this scan.
def duplicate_key?(text: String) -> Bool
  bytes = text.bytes.to_a
  scopes: Map[Int, Set[String]] = {}
  depth = 0
  index = 0
  while index < bytes.size
    byte = bytes[index]
    if byte == 34
      end_index = string_end(bytes, index)
      if key_ahead?(bytes, end_index)
        return true if escaped_key?(bytes, index, end_index)

        # Between two ASCII quotes of a valid UTF-8 text: the slice is itself valid UTF-8, and its items are
        # bytes of that text, so in 0..255 as `Bytes.from_list` requires.
        key = String.from_bytes(Bytes.from_list(bytes.drop(index + 1).take(end_index - index - 1)).unwrap!).unwrap!
        seen = scopes.get(depth, Set.new([]))
        return true if seen.include?(key)

        scopes = scopes.put(depth, seen.add(key))
      end

      index = end_index
    elsif byte == 123
      depth = depth + 1
      scopes = scopes.put(depth, Set.new([]))
    elsif byte == 91
      depth = depth + 1
    elsif byte == 125 or byte == 93
      depth = depth - 1
    end

    index = index + 1
  end

  false
end

def escaped_key?(bytes: List[Int], start: Int, end_index: Int) -> Bool
  index = start + 1
  while index < end_index
    return true if bytes[index] == 92

    index = index + 1
  end

  false
end

# The index of the quote closing the string that opens at `start` (the text's size when it never closes).
def string_end(bytes: List[Int], start: Int) -> Int
  index = start + 1
  escaped = false
  while index < bytes.size
    byte = bytes[index]
    if escaped
      escaped = false
    elsif byte == 92
      escaped = true
    elsif byte == 34
      return index
    end

    index = index + 1
  end

  bytes.size
end

def key_ahead?(bytes: List[Int], end_index: Int) -> Bool
  index = end_index + 1
  while index < bytes.size and (bytes[index] == 32 or bytes[index] == 9 or bytes[index] == 13 or bytes[index] == 10)
    index = index + 1
  end

  index < bytes.size and bytes[index] == 58
end

def validated(path: String, accounts: List[Account]) -> Result[List[Account]]
  return error("#{path}: over #{MAX_USERS} users in a users file") if accounts.size > MAX_USERS

  names: Set[String] = Set.new([])
  ids: Set[String] = Set.new([])
  for account in accounts
    for problem in option_list(record_problem(account))
      return error("#{path}: #{problem}")
    end

    return error("#{path}: duplicate username #{account.username.inspect}") if names.include?(account.username)
    return error("#{path}: duplicate user_id #{account.user_id.inspect}") if ids.include?(account.user_id)

    names = names.add(account.username)
    ids = ids.add(account.user_id)
  end

  ok(accounts)
end

def record_problem(account: Account) -> Optional[String]
  if normalize(account.username) != account.username
    return some("the username #{account.username.inspect} is not normalized")
  end

  for why in option_list(username_problem(account.username))
    return some("the username #{account.username.inspect}: #{why}")
  end

  return some("the user_id #{account.user_id.inspect} is not a UUIDv4") if not uuid?(account.user_id)

  for why in option_list(hash_problem(account.password_hash))
    return some("the password_hash of user #{account.username.inspect} #{why}")
  end

  none
end

# Why a stored hash is not one the `password` package could have written, or none when it is: the bounds of its
# digest (`scrypt$N$r$p$salt$key`, salt and key in base64), mirrored here because the package's public module
# exports `hash`/`verify` but no way to ask whether a digest is well-formed — and a store that accepts any text
# as a hash can neither log that user in nor ever re-add the name. The text of the hash is never in the reason.
def hash_problem(hash: String) -> Optional[String]
  case digest_problem(hash)
    ok(_) -> none
    error(e) -> some(e.message)
  end
end

def digest_problem(hash: String) -> Result[Void]
  fields = hash.split("$")
  if fields.size != HASH_FIELDS or fields[0] != "scrypt"
    return error("is not a digest of the form scrypt$N$r$p$salt$key")
  end

  cost = try hash_number(fields[1], "cost")
  block_size = try hash_number(fields[2], "block size")
  parallelism = try hash_number(fields[3], "parallelism")
  return error("has a cost that is not a power of 2 from #{HASH_MIN_COST}") if not power_of_two?(cost)
  return error("has a block size over #{HASH_MAX_BLOCK_SIZE}") if block_size > HASH_MAX_BLOCK_SIZE
  return error("has a parallelism over #{HASH_MAX_PARALLELISM}") if parallelism > HASH_MAX_PARALLELISM

  # Divides instead of multiplying, so a huge cost cannot overflow the check (as the package does).
  if cost + parallelism + 2 > HASH_MAX_WORK_BYTES / (128 * block_size)
    return error("asks for more than #{HASH_MAX_WORK_BYTES / 1_048_576} MiB of memory")
  end

  try hash_bytes(fields[4], "salt", HASH_MIN_SALT_BYTES, HASH_MAX_SALT_BYTES)
  try hash_bytes(fields[5], "key", HASH_MIN_KEY_BYTES, HASH_MAX_KEY_BYTES)
  ok()
end

def hash_number(text: String, name: String) -> Result[Int]
  value = text.to_i
  if not value.ok? or value.unwrap! <= 0 or value.unwrap!.to_s != text
    return error("has a #{name} that is not a number")
  end

  value
end

def hash_bytes(text: String, name: String, least: Int, most: Int) -> Result[Void]
  decoded = Base64.strict_decode64(text)
  return error("has a #{name} that is not base64") if not decoded.ok?

  size = decoded.unwrap!.size
  return error("has a #{name} that is not #{least} to #{most} bytes") if size < least or size > most

  ok()
end

def power_of_two?(value: Int) -> Bool
  return false if value < HASH_MIN_COST

  rest = value
  while rest > 1 and rest % 2 == 0
    rest = rest / 2
  end

  rest == 1
end

def written(temp: String, text: String) -> Result[Void]
  try File.open(temp, "create_private") do |handle| File.write(handle, text) end
  ok()
end

# The rename-over of `save`, with the file checked once more immediately before it: still the snapshot taken
# at the start of the save (or still missing, when there was none), else an error and the temp is left for the
# caller to remove. The window this leaves — a swap between this lstat and the rename — is the residual named
# at `after_read`.
def replace_checked(temp: String, path: String, expected: Optional[FileSnap]) -> Result[Void]
  case File.lstat(path)
    ok(info) ->
      for snap in option_list(expected)
        return error("#{path}: changed since it was checked: not overwritten") if changed?(snap, snap_of(info))
      end

      return error("#{path}: appeared since it was checked: not overwritten") if expected.none?
    error(e) if e.kind == "io.not_found" -> nil
    error(e) -> return error("#{path}: #{e.message}", kind: e.kind)
  end

  Path.replace(temp, path)
end

def beside(given: String) -> String
  folder = folder_of(given)
  return FILE if folder.empty?
  return "/#{FILE}" if folder == "/"

  "#{folder}/#{FILE}"
end

def folder_of(path: String) -> String
  parts = path.split("/")
  return "" if parts.size < 2

  folder = parts.take(parts.size - 1).join("/")
  # "/config.json" splits to ["", "config.json"], whose folder is "/" — not "" (this folder).
  return "/" if folder.empty? and path.start_with?("/")

  folder
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(found) -> [found]
    none -> []
  end
end
