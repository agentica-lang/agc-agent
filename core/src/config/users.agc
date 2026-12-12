## The web users: the accounts of the web UI login, in `webui-users.json` beside the user's config file
## (`{"users": [{"username", "user_id", "password_hash"}]}`), mode 0600, written whole in one step. A password is
## kept only as the scrypt hash of the `password` package; `user_id` is a random UUIDv4 minted at creation, the
## stable id a later passkey registration belongs to. This module never imports http or session, so the server's
## login (a later phase) reads the file through it, re-read at each attempt.
##
## `finn user add|passwd|list|remove` (see `Cli`) runs through `run`, offline: no server needed. The new password
## is asked twice, hidden on a terminal, or read as two lines of stdin; it is never an argument, and a password is
## taken as it is typed (never stripped). A file that does not load is refused whole and never overwritten. The
## commands are for one operator at a time: two running at once can lose the first save (last writer wins; the
## file itself is never torn, by the rename-over in `save`).

import Password from "pkg/password/password"
import Regex from "std/regex"
import Cli from "cli"
import Permissions from "../approval/permissions"
import Xdg from "../xdg"

FILE = "webui-users.json"

struct Account
  username: String
  user_id: String
  password_hash: String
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

## The users of the file at `path`, none when it is missing. A file that is there but does not load — invalid
## JSON, a wrong shape, a record that is not as `add` writes it, a duplicate — is an error, so no caller ever
## works from (or writes over) a part of it.
def load(path: String) -> Result[List[Account]]
  case File.lstat(path)
    error(_) -> return ok([])
    ok(info) -> return error("#{path}: not a regular file") if info.kind != "file"
  end

  case decoded(path)
    ok(file) -> validated(path, file.users)
    error(e) -> error(e)
  end
end

## Writes `accounts` to `path` whole: a new private (0600) temp file beside it, then one rename over it, so a
## reader sees the old file or the new one, never a part, and the mode is 0600 whoever owned the old file.
def save(path: String, accounts: List[Account]) -> Result[Void]
  return error("no path for the users file") if path.empty?

  case File.lstat(path)
    ok(info) -> return error("#{path}: not a regular file") if info.kind != "file"
    error(_) -> nil
  end

  try validated(path, accounts)
  folder = folder_of(path)
  if not folder.empty?
    try Dir.mkdir(folder)
  end

  temp = "#{path}.#{OpenSSL.Random.hex(8)}.tmp"
  moved = written(temp, path, JSON.encode(UsersFile(users: accounts)))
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
  result = read_hidden_line()
  _ = Terminal.raw(on: false)
  print("\n")
  result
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

private

HEX_VALUES = {
  "0": 0, "1": 1, "2": 2, "3": 3, "4": 4, "5": 5, "6": 6, "7": 7, "8": 8, "9": 9, "a": 10, "b": 11, "c": 12, "d": 13,
  "e": 14, "f": 15,
}

struct UsersFile
  users: List[Account]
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
    Cli.Command.Serve, Cli.Command.Version, Cli.Command.Help -> error("not a user command")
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
    Cli.PasswordInput.Stdin ->
      case read_line.call(index)
        ok(line) -> ok(line)
        error(_) -> error("end of input while reading the password from stdin")
      end
  end
end

def read_hidden_line() -> Result[String]
  typed: List[Int] = []
  while true
    chunk = try IO.read_bytes(1)
    return error("end of input while reading the password") if chunk.empty?

    byte = chunk[0]
    return error("password entry cancelled") if byte == 3
    return password_of(typed) if byte == 10 or byte == 13

    if byte == 127 or byte == 8
      if not typed.empty?
        typed = typed.take(typed.size - 1)
      end
    elsif byte >= 32 and typed.size < 4096
      # Past 4096 typed bytes the rest of the line is read but not kept: a password is at most 256 bytes, and
      # `hashed` then refuses what was kept, by name, instead of the line growing without bound.
      typed = typed.push(byte)
    end
  end

  error("end of input while reading the password")
end

def password_of(typed: List[Int]) -> Result[String]
  # Every item is a byte read from the terminal, so in 0..255 as `Bytes.from_list` requires.
  String.from_bytes(Bytes.from_list(typed).unwrap!)
end

# The two lines a password is asked from; more of stdin is not read, so an endless stdin cannot grow this.
def read_stdin_lines() -> List[String]
  lines: List[String] = []
  while lines.size < 2
    case IO.gets
      ok(line) -> lines = lines.push(line)
      error(_) -> break
    end
  end

  lines
end

def stdin_lines_reader(lines: List[String]) -> Fn[Int, Result[String]] = ->(index) { line_at(lines, index) }

def line_at(lines: List[String], index: Int) -> Result[String]
  return ok(lines[index]) if index < lines.size

  error("end of input")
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

def decoded(path: String) -> Result[UsersFile]
  # A decode error may quote the file (its hashes): only its place is said.
  case JSON.decode(try File.read_text(path), UsersFile)
    ok(file) -> ok(file)
    error(_) -> error("#{path}: not a users file (invalid JSON, or not {\"users\": [...]})")
  end
end

def validated(path: String, accounts: List[Account]) -> Result[List[Account]]
  names: List[String] = []
  ids: List[String] = []
  for account in accounts
    for problem in option_list(record_problem(account))
      return error("#{path}: #{problem}")
    end

    return error("#{path}: duplicate username #{account.username.inspect}") if names.include?(account.username)
    return error("#{path}: duplicate user_id #{account.user_id.inspect}") if ids.include?(account.user_id)

    names = names.push(account.username)
    ids = ids.push(account.user_id)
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
  return some("the password_hash of user #{account.username.inspect} is empty") if account.password_hash.empty?

  none
end

def written(temp: String, path: String, text: String) -> Result[Void]
  try File.open(temp, "create_private") do |handle| File.write(handle, text) end
  Path.replace(temp, path)
end

def beside(given: String) -> String
  folder = folder_of(given)
  return FILE if folder.empty?

  "#{folder}/#{FILE}"
end

def folder_of(path: String) -> String
  parts = path.split("/")
  return "" if parts.size < 2

  parts.take(parts.size - 1).join("/")
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(found) -> [found]
    none -> []
  end
end
