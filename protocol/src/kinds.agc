## The `Failure.kind` strings the server and the clients share. The server picks the HTTP status; a client branches on
## the kind, never on the message.

## A body or a header that is not a valid record (`400`).
KIND_INVALID = "protocol.invalid"

## A name that does not exist: an event, a decision, a role (`400`).
KIND_UNKNOWN = "protocol.unknown"

## No token, or a wrong one (`401`).
KIND_UNAUTHORIZED = "auth.unauthorized"

## A `Host` or `Origin` the server refuses (`403`).
KIND_FORBIDDEN = "auth.forbidden"

KIND_SESSION_NOT_FOUND = "session.not_found"

## A message sent while a turn runs and its queue is full (`409`).
KIND_SESSION_BUSY = "session.busy"

## A session id that is taken: by another session whose id differs only in case, by a file the server does not know,
## or by a session with another profile than the request names (`409`).
KIND_SESSION_EXISTS = "session.exists"

## The `error` event of a turn that ended before it read the messages queued for it: they were not sent to the model.
KIND_QUEUE_DROPPED = "session.queue_dropped"

## The server cannot write the session's file (`500`): the turn stops, and no turn starts until a write works.
KIND_SESSION_STORAGE = "session.storage"

## A session the server cannot load from its file now (`503`): a later request tries again.
KIND_SESSION_UNAVAILABLE = "session.unavailable"

KIND_APPROVAL_NOT_FOUND = "approval.not_found"

## An answer that came after the approval was resolved: the first answer won, a rule or the timeout answered, or the
## turn stopped (`409`). The `approval_resolved` event tells who answered.
KIND_APPROVAL_RESOLVED = "approval.resolved"

KIND_QUESTION_NOT_FOUND = "question.not_found"

## An answer that came after the question was answered, dismissed or ended with its turn (`409`).
KIND_QUESTION_RESOLVED = "question.resolved"

## A shell command that a deny rule of the config refuses (`403`).
KIND_SHELL_DENIED = "shell.denied"

## A key the provider refused at its check, or a check that got no answer (`400`).
KIND_LOGIN_REJECTED = "login.rejected"

## The key file cannot be read (its mode or owner) or written (`500`).
KIND_LOGIN_STORAGE = "login.storage"

## A reload asked while another one runs and does not end in time (`409`).
KIND_RELOAD_BUSY = "reload.busy"

## No such background job in this session (`404`).
KIND_JOB_NOT_FOUND = "job.not_found"

## A reconnect of an MCP server that the server does not have (`404`), or one that is still starting (`409`).
KIND_MCP_NOT_FOUND = "mcp.not_found"
KIND_MCP_STARTING = "mcp.starting"

## A request that would start work, while the server stops (`503`): reads, answers to approvals and stops still work.
KIND_SERVER_STOPPING = "server.stopping"

## An image that is not base64 or not a PNG, JPEG, GIF or WebP (`400`).
KIND_IMAGE_INVALID = "image.invalid"

## An image, a message or a request over a limit of the server's, which the message names (`413`).
KIND_IMAGE_TOO_LARGE = "image.too_large"

## Images for a model that does not take them (`409`): the message says how to turn it on. Nothing was stored or sent.
KIND_IMAGE_UNSUPPORTED = "image.unsupported"

## The kinds, for `Protocol.wire_shape`.
def shape() -> List[String]
  [
    KIND_INVALID,
    KIND_UNKNOWN,
    KIND_UNAUTHORIZED,
    KIND_FORBIDDEN,
    KIND_SESSION_NOT_FOUND,
    KIND_SESSION_BUSY,
    KIND_SESSION_EXISTS,
    KIND_QUEUE_DROPPED,
    KIND_SESSION_STORAGE,
    KIND_SESSION_UNAVAILABLE,
    KIND_APPROVAL_NOT_FOUND,
    KIND_APPROVAL_RESOLVED,
    KIND_QUESTION_NOT_FOUND,
    KIND_QUESTION_RESOLVED,
    KIND_SHELL_DENIED,
    KIND_LOGIN_REJECTED,
    KIND_LOGIN_STORAGE,
    KIND_RELOAD_BUSY,
    KIND_JOB_NOT_FOUND,
    KIND_MCP_NOT_FOUND,
    KIND_MCP_STARTING,
    KIND_SERVER_STOPPING,
    KIND_IMAGE_INVALID,
    KIND_IMAGE_TOO_LARGE,
    KIND_IMAGE_UNSUPPORTED,
  ]
end
