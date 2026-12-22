## The bodies the clients send. A decoder here refuses a key it does not know and an empty required string; the replies
## and events do not (see `Wire`).

import Regex from "std/regex"
import Images from "images"
import Kinds from "kinds"
import Questions from "questions"
import Text from "text"
import Wire from "wire"

## The thinking levels a session takes (`effort`), lowest first.
EFFORTS = ["low", "medium", "high"]
## The effort of `UpdateSession` that goes back to the model's own default.
EFFORT_DEFAULT = "default"

## An id a client picks for a session: it becomes the file name, so letters, digits, `_` and `-` only (no path or dot),
## starting with a letter or digit, up to 64 characters, and never a name that Windows reserves for a device, in any
## case. Upper case is allowed, as the OpenCode app makes its ids, so two ids that differ only in case name one file on
## some systems: the server refuses the second (`session.exists`).
SESSION_ID = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z/
RESERVED_NAMES = ["con", "prn", "aux", "nul", "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9"]
RESERVED_LPT = ["lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9"]
## The ids the server makes (`s3-1a2b3c4d`): a client never picks the shape, and the OpenCode compat id of one is
## `ses_` before it.
SERVER_ID = /\As[0-9]+-[0-9a-f]{8}\z/
## The OpenCode compat id of a session: its own when it starts with `SESSION_ID_PREFIX`; `SESSION_ID_PREFIX` before a
## server-made id; `SESSION_ID_PREFIX` and `OTHER_PREFIX` before any other id. So a client id that starts with the
## prefix may not have the shape of either, and the map from the ids of the server to the compat ids has no clash.
SESSION_ID_PREFIX = "ses_"
OTHER_PREFIX = "x_"

## An id a client picks for a message. It has no `.`, which the ids derived from a message's own (a reply's) contain.
MESSAGE_ID = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,127}\z/
## The most characters of a session's title.
MAX_TITLE_CHARS = 200

## How a client answers an approval request. `AllowSession` also allows the same call again in the session,
## `AllowPrefix` the `bash` commands that start with the request's `prefix` (the same call when it has none), and
## `AllowTool` every call of the tool; none of them reaches into `.git/`.
enum Decision
  Allow
  Deny
  AllowSession
  AllowPrefix
  AllowTool
end

## `POST /v1/sessions`. `provider`, `model` and `api` (the model API, by the name the server gives it) default to the
## server's; `api` to the provider's own.
struct NewSession
  cwd: String
  ## The id of the session, which names its file: see `valid_session_id?`. A session with that id is answered as it
  ## is, never overwritten.
  id: Optional[String] = none
  model: Optional[String]
  api: Optional[String] = none
  provider: Optional[String] = none
  ## The profile of the session: the tools its model sees (default: `build`, every tool).
  profile: Optional[String] = none
  ## An interactive client opened it: its provider and model become the choice of the next new sessions.
  remember: Optional[Bool] = none
end

## `POST /v1/sessions/ID/messages`.
struct SendMessage
  ## Empty only when `images` has some.
  text: String
  ## The id of the message, see `valid_message_id?`. The session keeps it; the same id again starts no turn.
  id: Optional[String] = none
  ## Detached work (`finn -p --detach`): no client reads its turn, so the disconnect grace leaves that turn and the
  ## subagents it reaches alone. Left out, the message is never detached work, whoever is attached.
  detach: Optional[Bool] = none
  ## Images beside the text, in order, after it for the model: the session's model must take images
  ## (`image.unsupported` otherwise), and each is checked by its first bytes and the server's limits (`image.invalid`,
  ## `image.too_large`).
  images: Optional[List[Images.ImageInput]] = none
end

## `POST /v1/sessions/ID/approvals/AID`.
struct Approve
  decision: Decision
end

## `PATCH /v1/sessions/ID`: what to change from the next turn on; a field left out stays.
struct UpdateSession
  ## The name of the session in the lists, see `title_problem`; it applies at once, also while a turn runs.
  title: Optional[String] = none
  ## Another provider takes its own model API, and its default model unless `model` names one.
  provider: Optional[String] = none
  model: Optional[String] = none
  effort: Optional[String] = none
  ## The edits of files in the session folder run without asking.
  accept_edits: Optional[Bool] = none
  ## The file tools reach only the session folder, or any path.
  confine: Optional[Bool] = none
  ## The profile from the next turn on, with its model and thinking level when it sets them (`model` and `effort`
  ## given too win).
  profile: Optional[String] = none
  ## Archives the session or restores it, at once, also while a turn runs; the state it has already changes nothing.
  archived: Optional[Bool] = none
end

## `POST /v1/sessions/ID/compact`: the answer says whether there was history to fold.
struct Compacted
  compacted: Bool
end

## `POST /v1/sessions/ID/branch`: the session goes on from `entry` of its tree, the `id` of a `TreeNode` (before that
## message) or its `last` (after that turn); 0 is the start.
struct Branch
  entry: Int
end

## `POST /v1/sessions/ID/fork`: a new session with the history up to `entry`, as `Branch` takes it; none copies the
## session as it is now.
struct Fork
  entry: Optional[Int] = none
end

## `POST /v1/server/stop`: the server stops starting work and goes once its turns end; `now` cancels them first (none
## is false). A second request with `now` while it waits makes it cancel.
struct StopServer
  now: Optional[Bool] = none
end

## `POST /v1/sessions/ID/stop`: stops the running turn or shell command; with `turn_id`, only that turn while it runs.
## An empty body stops what runs.
struct StopTurn
  turn_id: Optional[String] = none
end

## `POST /v1/sessions/ID/shell`: runs `command` in the session folder as the `bash` tool would, while no turn runs, for
## up to 10 minutes. With `context`, its output goes to the model before the next message.
struct RunShell
  command: String
  context: Bool
end

## `POST /v1/auth/PROVIDER`: the key of a login. The server checks it at the provider before it stores it.
struct Login
  key: String
end

## `POST /v1/auth/local`: the base URL of a local server (llama.cpp or another of the OpenAI API), `http://` or
## `https://`. The server checks its `GET /models` before it stores it.
struct LoginUrl
  base_url: String
end

## Every decision, in a fixed order.
def decisions() -> List[Decision] = Wire.chain(Decision.Allow, &following)

def decision_name(decision: Decision) -> String
  case decision
    Decision.Allow -> "allow"
    Decision.Deny -> "deny"
    Decision.AllowSession -> "allow_session"
    Decision.AllowPrefix -> "allow_prefix"
    Decision.AllowTool -> "allow_tool"
  end
end

def parse_decision(name: String) -> Result[Decision] = Wire.lookup(decisions(), &decision_name, "decision", name)

def server_session_id?(id: String) -> Bool = Regex.match?(id, SERVER_ID)

def valid_session_id?(id: String) -> Bool
  return false if not Regex.match?(id, SESSION_ID)

  folded = id.downcase
  return false if RESERVED_NAMES.include?(folded) or RESERVED_LPT.include?(folded)
  return true if not id.start_with?(SESSION_ID_PREFIX)

  rest = id.slice(SESSION_ID_PREFIX.length, id.length - SESSION_ID_PREFIX.length)
  not (server_session_id?(rest) or rest.start_with?(OTHER_PREFIX))
end

def valid_message_id?(id: String) -> Bool = Regex.match?(id, MESSAGE_ID)

## Why `title` cannot name a session, none when it can: it must show a character (not only spaces), have at
## most `MAX_TITLE_CHARS`, and no control character, bidi control, zero-width space, or line break.
def title_problem(title: String) -> Optional[String]
  text = title.strip
  return some("title is empty") if text.empty?
  return some("title is over #{MAX_TITLE_CHARS} characters") if text.length > MAX_TITLE_CHARS

  shown = false
  for c in text.split("")
    code = c.code
    if Text.control?(code) or Text.invisible?(code) or code == 0x2028 or code == 0x2029
      return some("title has a control character")
    end

    shown = shown or not Text.space?(code)
  end

  return some("title is empty") if not shown

  none
end

def encode_new_session(body: NewSession) -> String = JSON.encode(body)

def decode_new_session(text: String) -> Result[NewSession]
  body = try Wire.decode_strict(text, NewSession.codec)
  try Wire.non_empty("cwd", body.cwd)
  try Wire.non_empty_if_present("model", body.model)
  try Wire.non_empty_if_present("api", body.api)
  try Wire.non_empty_if_present("provider", body.provider)
  try Wire.non_empty_if_present("profile", body.profile)
  for id in Wire.option_list(body.id)
    if not valid_session_id?(id)
      return error("id is not a session id: letters, digits, _ and -, up to 64", kind: Kinds.KIND_INVALID)
    end
  end

  ok(body)
end

# Without images the body has no `images` key, so a server from before them still takes the message.
def encode_send_message(body: SendMessage) -> String
  encoded = JSON.encode(body)
  return encoded if body.images.some?

  case JSON.node(JSON.parse(encoded).unwrap_or(JSON.null()))
    JSON.Node.Object(fields) -> JSON.encode(JSON.object(fields.delete("images")))
    _ -> encoded
  end
end

def decode_send_message(text: String) -> Result[SendMessage]
  body = try Wire.decode_strict(text, SendMessage.codec)
  if body.images.unwrap_or([]).empty?
    try Wire.non_empty("text", body.text)
  end

  for image in body.images.unwrap_or([])
    try Wire.non_empty("image data", image.data)
    for given in Wire.option_list(image.name)
      for why in Wire.option_list(title_problem(given))
        return error("image #{why.replace("title", "name")}", kind: Kinds.KIND_INVALID)
      end
    end
  end

  for id in Wire.option_list(body.id)
    if not valid_message_id?(id)
      return error("id is not a message id: letters, digits, _ and -, up to 128", kind: Kinds.KIND_INVALID)
    end
  end

  ok(body)
end

def encode_approve(body: Approve) -> String = JSON.encode(ApproveWire(decision: decision_name(body.decision)))

def decode_approve(text: String) -> Result[Approve]
  wire = try Wire.decode_strict(text, ApproveWire.codec)
  ok(Approve(decision: try parse_decision(wire.decision)))
end

def encode_update_session(body: UpdateSession) -> String = JSON.encode(body)

def decode_update_session(text: String) -> Result[UpdateSession]
  body = try Wire.decode_strict(text, UpdateSession.codec)
  try Wire.non_empty_if_present("model", body.model)
  try Wire.non_empty_if_present("provider", body.provider)
  try Wire.non_empty_if_present("profile", body.profile)
  for title in Wire.option_list(body.title)
    for problem in Wire.option_list(title_problem(title))
      return error(problem, kind: Kinds.KIND_INVALID)
    end
  end

  for effort in Wire.option_list(body.effort)
    known = EFFORTS.include?(effort) or effort == EFFORT_DEFAULT
    return error("unknown effort: #{effort}", kind: Kinds.KIND_UNKNOWN) if not known
  end

  ok(body)
end

def encode_compacted(body: Compacted) -> String = JSON.encode(body)

def decode_compacted(text: String) -> Result[Compacted] = Wire.decode(text, Compacted.codec)

def encode_branch(body: Branch) -> String = JSON.encode(body)

def decode_branch(text: String) -> Result[Branch]
  body = try Wire.decode_strict(text, Branch.codec)
  try Wire.non_negative("entry", body.entry)
  ok(body)
end

def encode_fork(body: Fork) -> String = JSON.encode(body)

def decode_fork(text: String) -> Result[Fork]
  body = try Wire.decode_strict(text, Fork.codec)
  try Wire.non_negative("entry", body.entry.unwrap_or(0))
  ok(body)
end

def encode_stop_server(body: StopServer) -> String = JSON.encode(body)

def decode_stop_server(text: String) -> Result[StopServer] = Wire.decode_strict(text, StopServer.codec)

def encode_stop_turn(body: StopTurn) -> String = JSON.encode(body)

def decode_stop_turn(text: String) -> Result[StopTurn]
  return ok(StopTurn()) if text == ""

  body = try Wire.decode_strict(text, StopTurn.codec)
  try Wire.non_empty_if_present("turn_id", body.turn_id)
  ok(body)
end

def encode_run_shell(body: RunShell) -> String = JSON.encode(body)

def decode_run_shell(text: String) -> Result[RunShell]
  body = try Wire.decode_strict(text, RunShell.codec)
  try Wire.non_empty("command", body.command)
  ok(body)
end

def encode_login(body: Login) -> String = JSON.encode(body)

def decode_login(text: String) -> Result[Login]
  body = try Wire.decode_strict(text, Login.codec)
  try Wire.non_empty("key", body.key)
  ok(body)
end

def encode_login_url(body: LoginUrl) -> String = JSON.encode(body)

def decode_login_url(text: String) -> Result[LoginUrl]
  body = try Wire.decode_strict(text, LoginUrl.codec)
  try Wire.non_empty("base_url", body.base_url)
  ok(body)
end

## The fields of the requests and the names of their values on the wire, for `Protocol.WIRE`.
def shape() -> List[String]
  records = [
    Wire.record("NewSession", NewSession.members),
    Wire.record("SendMessage", SendMessage.members),
    Wire.record("ImageInput", Images.ImageInput.members),
    Wire.record("Approve", Approve.members),
    Wire.record("AnswerQuestion", Questions.AnswerQuestion.members),
    Wire.record("UpdateSession", UpdateSession.members),
    Wire.record("Compacted", Compacted.members),
    Wire.record("Branch", Branch.members),
    Wire.record("Fork", Fork.members),
    Wire.record("StopServer", StopServer.members),
    Wire.record("StopTurn", StopTurn.members),
    Wire.record("RunShell", RunShell.members),
    Wire.record("Login", Login.members),
    Wire.record("LoginUrl", LoginUrl.members),
    Wire.record("ApproveWire", ApproveWire.members),
  ]

  records + [Wire.values("Decision", decisions().map(&decision_name))]
end

private

struct ApproveWire
  decision: String
end

def following(decision: Decision) -> Optional[Decision]
  case decision
    Decision.Allow -> some(Decision.Deny)
    Decision.Deny -> some(Decision.AllowSession)
    Decision.AllowSession -> some(Decision.AllowPrefix)
    Decision.AllowPrefix -> some(Decision.AllowTool)
    Decision.AllowTool -> none
  end
end
