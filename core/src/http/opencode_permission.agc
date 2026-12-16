## The approvals of Finn as the OpenCode app's permission requests: what a request shows, the id the app names it by,
## and the answer of the app as Finn's decision. The app answers `once`, `always` or `reject`; `always` is never a rule
## that is stored: it is the narrowest answer for the session that Finn's own clients give (`allow_prefix` for a `bash`
## command that has a prefix, `allow_session` for the same call), and it is refused for a call that cannot be allowed
## for the session (a change under `.git/` or `.finn/`, which always asks).

import Protocol from "pkg/protocol/protocol"
import Translate from "opencode_sessions"
import Wire from "opencode_wire"
import Sessions from "../session/session"

KIND_PERMISSION_NOT_FOUND = "compat.permission_not_found"

## The id of a request for the app (it must start with `per`): the approval's own, which a child session's names after
## its owner (`SESSION:aN`), with the `:` as `~` (no session id has one), and a digest of the call. Finn numbers the
## approvals of a session again when it loads it, so a request that the app kept from before would otherwise answer
## another call: with the digest, an answer to a call that is not the one the app showed is `404`.
def request_id(request: Protocol.ApprovalRequested) -> String
  call = "#{request.call_id}\n#{request.tool}\n#{request.preview}\n#{request.detail}"
  "per_#{request.approval_id.replace(":", "~")}_#{OpenSSL.Digest.sha256_hexdigest(call.bytes).slice(0, 12)}"
end

## What the app is told when the approval is answered, whoever answered it.
def reply_name(decision: Protocol.Decision) -> String
  case decision
    Protocol.Decision.Allow -> "once"
    Protocol.Decision.Deny -> "reject"
    _ -> "always"
  end
end

## `permission.asked` and the list's item: `resources` is what the call touches (the whole command or path) and
## `metadata.input` the tool and what it would write; `save` is there only when `always` is allowed, with what it
## covers.
def encode_request(oc_session: String, request: Protocol.ApprovalRequested) -> String
  input = "{\"tool\":#{Wire.quoted(request.tool)}"
  if not request.detail.empty?
    input = "#{input},\"detail\":#{Wire.quoted(request.detail)}"
  end

  head = "{\"id\":#{Wire.quoted(request_id(request))},\"sessionID\":#{Wire.quoted(oc_session)}"
  head = "#{head},\"action\":#{Wire.quoted(action_of(request.tool))},\"resources\":[#{Wire.quoted(request.preview)}]"
  saved = covers(request)
  if not saved.empty?
    head = "#{head},\"save\":[#{saved.map { |pattern| Wire.quoted(pattern) }.join(",")}]"
  end

  head = "#{head},\"metadata\":{\"input\":#{input}}}"
  for child in option_list(request.session)
    head = "#{head},\"message\":#{Wire.quoted("Asked by the subagent #{child}")}"
  end

  "#{head}}"
end

## `permission.replied`.
def encode_replied(oc_session: String, request: String, decision: Protocol.Decision) -> String
  head = "{\"sessionID\":#{Wire.quoted(oc_session)},\"requestID\":#{Wire.quoted(request)}"
  "#{head},\"reply\":#{Wire.quoted(reply_name(decision))}}"
end

## The pending requests of the session (a child's included, as the parent's), as the list of the app.
def encode_list(oc_session: String, pending: List[Protocol.ApprovalRequested]) -> String
  "{\"data\":[#{pending.map { |request| encode_request(oc_session, request) }.join(",")}]}"
end

## Answers the request `request` of the session `id` with the app's `body`. Whatever the body says that is not one of
## the three answers is refused, and so is `always` for a request that has no `save`; a request that does not wait in
## this session is `KIND_PERMISSION_NOT_FOUND`, and nothing is answered.
def reply(sessions: Sessions.Sessions, id: String, request: String, body: String) -> Result[Void]
  named = try answer_of(body)
  snapshot = try Sessions.snapshot(sessions, id)
  found = snapshot.pending_approvals.find { |asked| request_id(asked) == request }
  case found
    ok(asked) ->
      decision = Protocol.Decision.Deny
      if named == "once"
        decision = Protocol.Decision.Allow
      elsif named == "always"
        if covers(asked).empty?
          return error("this request cannot be allowed for the session", kind: Protocol.KIND_INVALID)
        end

        decision = Protocol.Decision.AllowSession
        if asked.prefix.some?
          decision = Protocol.Decision.AllowPrefix
        end
      end

      case Sessions.answer(sessions, id, asked.approval_id, decision)
        ok(_) -> ok()
        error(e) if e.kind == Protocol.KIND_APPROVAL_NOT_FOUND or e.kind == Protocol.KIND_APPROVAL_RESOLVED ->
          error("Permission request not found: #{request}", kind: KIND_PERMISSION_NOT_FOUND)
        error(e) -> error(e.message, kind: e.kind)
      end

    error(_) -> error("Permission request not found: #{request}", kind: KIND_PERMISSION_NOT_FOUND)
  end
end

private

ANSWERS = ["once", "always", "reject"]

# What the app's `action` says of a tool: its own names for the three that it describes, else Finn's.
def action_of(tool: String) -> String
  return "bash" if tool == "bash"
  return "edit" if ["write_file", "edit_file", "apply_patch"].include?(tool)
  return "read" if tool == "read_file"
  return "webfetch" if tool == "web_fetch"

  Translate.tool_name(tool)
end

# What `always` would allow: the patterns of the prefix, else the call itself; nothing when it cannot be allowed.
def covers(request: Protocol.ApprovalRequested) -> List[String]
  return [] if Sessions.always_asks?(request.tool, request.preview)

  case request.prefix
    some(prefix) -> prefix.split(", ")
    none -> [request.preview]
  end
end

def answer_of(body: String) -> Result[String]
  parsed = JSON.parse(body)
  return error("Expected a valid JSON body", kind: Protocol.KIND_INVALID) if not parsed.ok?

  case JSON.get(parsed.unwrap!, "decision")
    ok(value) ->
      case JSON.string(value)
        ok(text) if ANSWERS.include?(text) -> ok(text)
        _ -> error("Expected \"once\" | \"always\" | \"reject\"\n  at [\"decision\"]", kind: Protocol.KIND_INVALID)
      end

    error(_) -> error("Missing key\n  at [\"decision\"]", kind: Protocol.KIND_INVALID)
  end
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
