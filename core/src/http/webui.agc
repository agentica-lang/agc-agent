## The web UI login: its in-memory sessions, the login/logout routes and the page shell at `/webui`.
##
## A web session is a random token in an `HttpOnly; Secure` cookie; the store keeps only its SHA-256 and what
## the login saw (`"username|expiry|fingerprint|kind|mode|user_id|size"`), so a copy of the store holds no token
## that works. A session revalidates against the users file on every use: if the file changed since the login,
## the user must still be there with the hash the login verified, else the session is dead — a password change
## or a removal signs the cookie out at once. Sessions live in memory only: a restart forgets them.
##
## Logins are bounded: at most two password checks at a time (each is a ~64 MiB scrypt), per-username failures
## back off, and every outcome is audited with the username only (a busy or malformed attempt, which parses no
## username, as `-`). HTTPS only: Bond has no TLS listener yet, so
## the web UI exists only behind a TLS terminator — a loopback bind plus exactly one
## `X-Forwarded-Proto: https` header (`https?`). With a non-loopback bind that header would be forgeable by any
## remote client, so the gate stays shut there until Bond grows a TLS listener.

import HTTP from "std/http"
import Bond from "pkg/bond/bond"
import Password from "pkg/password/password"
import Protocol from "pkg/protocol/protocol"
import Users from "../config/users"
import Sessions from "../session/session"
import Logger from "std/logger"

HTTPS_MESSAGE = "the web UI is only served over HTTPS"
COOKIE_NAME = "__Host-finn_webui"
## How long a web session lives, from its login (7 days).
SESSION_MS = 604_800_000
INVALID_LOGIN = "invalid username or password"
## Password checks at once: each verifies at the package's scrypt cost (64 MiB of memory), so two bound the
## login's memory whatever a client sends; more attempts get a busy refusal.
LOGIN_SLOTS = 2
## Sessions kept at most: past this many the one nearest expiry is evicted at the next login, so the store
## (and the drain at each login) stays bounded however many valid logins arrive.
MAX_SESSIONS = 1024
## Consecutive failures for one username before further attempts wait, doubling from 1 s to at most 60 s.
THROTTLE_MIN_FAILURES = 3
THROTTLE_BASE_MS = 1000
THROTTLE_MAX_MS = 60_000
## Failure entries kept: past this many names the single oldest entry (by last failure) is evicted, so a
## spray of junk names cannot reset another user's backoff by clearing the table.
MAX_FAILURE_ENTRIES = 1024

LOGIN_PAGE = <<~HTML
  <!doctype html>
  <html><head><title>Finn</title><meta name="viewport" content="width=device-width, initial-scale=1"></head>
  <body>
  <h1>Finn</h1>
  <form id="login">
  <label>Username <input name="username" autocomplete="username" required></label>
  <label>Password <input name="password" type="password" autocomplete="current-password" required></label>
  <button type="submit">log in</button>
  <p id="error"></p>
  </form>
  <script>
  document.getElementById('login').addEventListener('submit', async (event) => {
    event.preventDefault();
    const data = new FormData(event.target);
    const reply = await fetch('/webui/login', {
      method: 'POST',
      headers: {'content-type': 'application/json'},
      body: JSON.stringify({username: data.get('username'), password: data.get('password')}),
    });
    if (reply.ok) {
      location.reload();
    } else {
      document.getElementById('error').textContent = 'invalid username or password';
    }
  });
  </script>
  </body></html>
HTML

struct Store
  cells: ATS[String, String]
  ## The login slots: a channel holding LOGIN_SLOTS tokens, taken before any password work.
  slots: Channel[Bool]
  ## Consecutive login failures by normalized username: `"count|last_failure_monotonic_ms"`.
  failures: ATS[String, String]
  ## The failure-accounting lock: a channel holding one token; the check and the registration each take it for
  ## their short read-modify-write only, never across a password verify.
  failure_lock: Channel[Bool]
end

## An empty session store, with both login slots free.
def new_store() -> Store
  slots: Channel[Bool] = Channel.new(LOGIN_SLOTS)
  filled = 0
  while filled < LOGIN_SLOTS
    _ = slots.send(true, 1000)
    filled = filled + 1
  end

  failure_lock: Channel[Bool] = Channel.new(1)
  _ = failure_lock.send(true, 1000)
  Store(cells: ATS.new(), slots: slots, failures: ATS.new(), failure_lock: failure_lock)
end

## Records the session for `token` (its expiry in monotonic ms, the fingerprint of the hash verified at
## login, and the users-file snapshot then), bounding the store first (see `MAX_SESSIONS`).
def put_session(
  store: Store,
  token: String,
  username: String,
  expiry: Int,
  fingerprint: String,
  snap: Users.FileSnap,
) -> Void
  bound_sessions(store)
  stored = [
    "#{username}|#{expiry}|#{fingerprint}|#{snap.kind}",
    "#{snap.mode}|#{snap.user_id}|#{snap.size_bytes}|#{snap.content_hash}",
  ].join("|")

  ATS.put(store.cells, token_hash(token), stored)
end

## Whether the request arrived over HTTPS, as the gate in `server` reads it: the bind is loopback (this
## configured host is `127.0.0.1`, `localhost`, `::1`, or anywhere in 127.0.0.0/8) and exactly one
## `X-Forwarded-Proto` header is `https`. A repeated header is refused as a wrong one, like in `server`.
def https?(bind_host: String, conn: Bond.Conn) -> Bool
  return false if not loopback_bind?(bind_host)

  values = HTTP.header_values(conn.headers, "x-forwarded-proto")
  values.size == 1 and values[0] == "https"
end

## The username the cookie of `conn` names, when its session is there, has not ended, and still matches the
## users file as of its login (see the header); an ended, malformed or stale entry is dropped as it is found.
def username_of(store: Store, sessions: Sessions.Sessions, conn: Bond.Conn) -> Optional[String]
  for token in option_list(cookie_token(conn))
    key = token_hash(token)
    for stored in option_list(stored_in(store.cells, key))
      for session in option_list(parse_session(stored))
        return some(session.username) if session_current?(sessions, session)
      end

      ATS.delete(store.cells, key)
    end
  end

  none
end

## `POST /webui/login`: check the JSON credentials against the users file, reloaded here on every attempt so a
## `finn user` edit needs no restart. At most LOGIN_SLOTS checks run at once (the rest get a busy 503),
## repeated failures for a username back off to a 429, an unknown user takes the same time and gets the same
## 401 body as a wrong password, and a file that does not load is a generic 500 here (its detail is logged).
## Every outcome is audited with the username only (busy/malformed attempts, which parse none, as `-`).
def login(store: Store, sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  if not acquire_slot(store)
    audit("-", "busy")
    return ok(failure_conn(conn, 503, "busy", "the server is busy, try again"))
  end

  result = login_inner(store, sessions, conn)
  release_slot(store)
  result
end

## `POST /webui/logout`: forget the session the cookie used and clear the cookie, logged in or not.
def logout(store: Store, sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  username = username_of(store, sessions, conn)
  for token in option_list(cookie_token(conn))
    ATS.delete(store.cells, token_hash(token))
  end

  body = JSON.encode(JSON.object({"username": JSON.from(username.unwrap_or(""))}))
  ok(Bond.header(json_conn(conn, 200, body), "set-cookie", cookie_value("", 0)))
end

## `GET /webui`: the login form, or — with a live session — the app page (`home_page`).
def page(store: Store, sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  for username in option_list(username_of(store, sessions, conn))
    return ok(html(conn, home_page(username)))
  end

  ok(html(conn, LOGIN_PAGE))
end

## Whether `username` has waited out its failures yet: at THROTTLE_MIN_FAILURES consecutive failures, an
## exponential wait (1 s doubling to 60 s) from the last one; attempts refused here do not extend it. The
## reading is taken under the failure lock, so the count it answers on is the count of completed failures.
def throttled?(store: Store, username: String) -> Bool
  held = acquire_failure_lock(store)
  blocked = throttled_locked(store, username)
  release_failure_lock(store, held)
  blocked
end

## Counts one more completed failure for `username` (normalized), under the failure lock. A name over the
## username length bound (32 chars, the `username_problem` bound) is never stored: however long it is, nothing
## is retained for it — its attempts still pay the full verify and fail generically in `check_password`. Past
## MAX_FAILURE_ENTRIES names the oldest entry is evicted, so the table stays bounded without a spray of junk
## names resetting everyone else's backoff.
def register_failure(store: Store, username: String) -> Void
  if username.length <= 32
    held = acquire_failure_lock(store)
    register_locked(store, username)
    release_failure_lock(store, held)
  end
end

## The signed-in page: the minimal app (session list, history, composer, live stream, stop, approvals) over
## the same protocol routes the clients use, with the web cookie. The username is escaped for HTML even though
## a stored one is already `[a-z0-9._-]` only: defense in depth, not a load-bearing validation.
def home_page(username: String) -> String
  [APP_HEAD, "<p>logged in as #{html_escape(username)}</p>", APP_BODY].join("\n")
end

private

APP_HEAD = <<~HTML
  <!doctype html>
  <html><head><title>Finn</title><meta name="viewport" content="width=device-width, initial-scale=1">
  <style>
  body { font-family: sans-serif; margin: 0; display: flex; }
  #sidebar { width: 16em; border-right: 1px solid #999; padding: 1em; }
  #main { flex: 1; display: flex; flex-direction: column; height: 100vh; }
  #messages { flex: 1; overflow-y: auto; padding: 1em; }
  .msg { margin: 0.5em 0; white-space: pre-wrap; }
  .msg.user { font-weight: bold; }
  .msg.error { border: 1px solid #b00; color: #b00; padding: 0.5em; }
  .tool, .approval { border: 1px solid #999; padding: 0.5em; margin: 0.5em 0; }
  pre { white-space: pre-wrap; }
  #composer { display: flex; gap: 0.5em; padding: 1em; border-top: 1px solid #999; }
  #input { flex: 1; }
  </style></head>
  <body>
  <div id="sidebar">
HTML

APP_BODY = <<~HTML
  <button id="logout" type="button">log out</button>
  <button id="new-session" type="button">new session</button>
  <ul id="sessions"></ul>
  </div>
  <div id="main">
  <h2 id="session-title"></h2>
  <div id="messages"></div>
  <div id="approvals"></div>
  <div id="todos"></div>
  <div id="usage"></div>
  <form id="composer">
  <textarea id="input" rows="3" disabled></textarea>
  <button id="send" type="submit" disabled>Send</button>
  <button id="stop" type="button" disabled>Stop</button>
  </form>
  </div>
  <script>
  const $ = (id) => document.getElementById(id);
  let sessionId = null;
  let lastEventId = 0;
  let turnId = null;
  let streaming = false;
  let streamAbort = null;
  let subscribedSession = null;
  let sending = false;
  let stopping = false;
  let creating = false;
  let backoffMs = 1000;
  let textBlock = null;
  let textNode = null;
  let thinkingBlock = null;
  let thinkingNode = null;
  const tools = new Map();
  const approvalCards = new Map();
  const questionCards = new Map();
  let openGeneration = 0;
  let scrollQueued = false;

  function el(tag, text) {
    const node = document.createElement(tag);
    if (text !== undefined) { node.textContent = text; }
    return node;
  }
  async function api(path, options) {
    const reply = await fetch(path, options || {});
    if (reply.status === 401) { location.reload(); }
    return reply;
  }
  function sessionPath(suffix) {
    return "/v1/sessions/" + encodeURIComponent(sessionId) + suffix;
  }
  function nearBottom() {
    const box = $("messages");
    return box.scrollHeight - box.scrollTop - box.clientHeight < 80;
  }
  function scrollDown(stick) {
    if (!stick || scrollQueued) { return; }
    scrollQueued = true;
    requestAnimationFrame(() => {
      scrollQueued = false;
      const box = $("messages");
      box.scrollTop = box.scrollHeight;
    });
  }
  function addMessage(cls, text) {
    const stick = nearBottom();
    const div = el("div", stripText(text));
    div.className = "msg " + cls;
    $("messages").appendChild(div);
    scrollDown(stick);
    return div;
  }
  function setRunning(on) {
    $("input").disabled = on;
    $("send").disabled = on;
    $("stop").disabled = !on;
  }
  function toolBlock(d) {
    const div = el("div");
    div.className = "tool";
    div.appendChild(el("div", stripText(d.name) + ": " + stripText(d.summary)));
    tools.set(d.call_id, div);
    $("messages").appendChild(div);
    return div;
  }
  function finishToolBlock(div, d) {
    div.appendChild(el("div", (d.ok ? "ok: " : "failed: ") + stripText(d.summary)));
    if (d.output) { div.appendChild(el("pre", stripText(d.output))); }
    if (d.diff) { div.appendChild(el("pre", stripText(d.diff))); }
  }
  function renderHistory(m) {
    if (m.tool) {
      const div = toolBlock(m.tool);
      if (m.done) { finishToolBlock(div, m.done); }
    } else if (m.thinking) {
      const details = el("details");
      details.appendChild(el("summary", "thinking"));
      details.appendChild(el("pre", stripText(m.text)));
      $("messages").appendChild(details);
    } else if (m.stop) {
      addMessage("stop", "turn finished: " + m.stop.stop_reason);
    } else {
      addMessage(m.role === "user" ? "user" : "assistant", m.text);
    }
  }
  // Two strictnesses, deliberately: what the user approves is stripped hardest (zero-width marks and line
  // separators too, so nothing invisible rides along), while general rendered text keeps tab/newline and
  // legitimate joiners (emoji ZWJ sequences, marks in names and prose) and loses only controls that can
  // forge lines (ESC and other C0/C1) or reorder what is read (bidi overrides/isolates/marks).
  function stripApproval(text) {
    const pattern = "[" +
      "\\\\u0000-\\\\u0008\\\\u000b-\\\\u001f\\\\u007f-\\\\u009f\\\\u061c" +
      "\\\\u200e\\\\u200f\\\\u200b-\\\\u200d\\\\u2028\\\\u2029\\\\u202a-\\\\u202e\\\\u2066-\\\\u2069\\\\u2060\\\\u2061-\\\\u2065\\\\ufeff]";
    return text.replace(new RegExp(pattern, "g"), "");
  }
  function stripText(text) {
    return text.replace(/[\\u0000-\\u0008\\u000b-\\u001f\\u007f-\\u009f\\u061c\\u202a-\\u202e\\u2066-\\u2069]/g, "");
  }
  function renderApproval(d) {
    if (approvalCards.has(d.approval_id)) { return; }
    const card = el("div");
    card.className = "approval";
    card.id = "approval-" + d.approval_id;
    if (d.session && d.session !== sessionId) {
      card.appendChild(el("div", "child " + stripApproval(d.session)));
    }
    card.appendChild(el("pre", stripApproval(d.tool) + ": " + stripApproval(d.preview)));
    if (d.detail) { card.appendChild(el("pre", stripApproval(d.detail))); }
    const allow = el("button", "Approve");
    allow.type = "button";
    const deny = el("button", "Deny");
    deny.type = "button";
    allow.addEventListener("click", () => answerApproval(d.approval_id, "allow", [allow, deny]));
    deny.addEventListener("click", () => answerApproval(d.approval_id, "deny", [allow, deny]));
    card.appendChild(allow);
    card.appendChild(deny);
    approvalCards.set(d.approval_id, card);
    $("approvals").appendChild(card);
  }
  function markResolved(d) {
    const card = approvalCards.get(d.approval_id);
    if (!card) { return; }
    card.querySelectorAll("button").forEach((button) => { button.disabled = true; });
    card.replaceChildren(el("div", "approval " + d.decision + " (" + d.source + ")"));
  }
  async function answerApproval(approvalId, decision, buttons) {
    const mine = sessionId;
    buttons.forEach((button) => { button.disabled = true; });
    const pathId = encodeURIComponent(approvalId).replaceAll("%3A", ":");
    let reply;
    try {
      reply = await api(sessionPath("/approvals/" + pathId), {
        method: "POST",
        headers: {"content-type": "application/json"},
        body: JSON.stringify({decision: decision}),
      });
    } catch (e) {
      buttons.forEach((button) => { button.disabled = false; });
      if (mine === sessionId) {
        addMessage("error", "error: the approval was not answered: " + e.message);
      }
      return;
    }
    if (!reply.ok) {
      const bodyText = await reply.text();
      let kind = "";
      try { kind = JSON.parse(bodyText).kind || ""; } catch (e) { kind = ""; }
      if (reply.status === 404 || reply.status === 409 || kind === "approval.resolved" || kind === "approval.not_found") {
        const card = approvalCards.get(approvalId);
        if (card) { card.replaceChildren(el("div", "approval no longer pending")); }
        return;
      }
      buttons.forEach((button) => { button.disabled = false; });
      if (mine === sessionId) {
        addMessage("error", "error: the approval was not answered (" + reply.status + "): " + bodyText);
      }
    }
  }
  function renderQuestions(d) {
    if (questionCards.has(d.question_id)) { return; }
    const card = el("form");
    card.className = "approval";
    const fields = d.questions.map((q, at) => {
      card.appendChild(el("pre", stripApproval(q.header) + ": " + stripText(q.question)));
      const inputs = q.options.map((option) => {
        const label = el("label");
        const input = el("input");
        input.type = q.multiple ? "checkbox" : "radio";
        input.name = d.question_id + "-" + at;
        input.value = option.label;
        label.appendChild(input);
        const about = option.description ? " — " + stripText(option.description) : "";
        label.appendChild(document.createTextNode(" " + stripApproval(option.label) + about));
        const row = el("div");
        row.appendChild(label);
        card.appendChild(row);
        return input;
      });
      const own = el("input");
      own.type = "text";
      own.placeholder = "your own answer";
      card.appendChild(own);
      return {multiple: q.multiple, inputs: inputs, own: own};
    });
    const send = el("button", "Send");
    const dismiss = el("button", "Dismiss and stop");
    dismiss.type = "button";
    card.appendChild(send);
    card.appendChild(dismiss);
    card.addEventListener("submit", (event) => {
      event.preventDefault();
      const answers = fields.map((field) => {
        const picked = field.inputs.filter((input) => input.checked).map((input) => input.value);
        const own = field.own.value.trim();
        if (!own) { return picked; }
        return field.multiple ? picked.concat([own]) : [own];
      });
      const missing = answers.findIndex((answer) => !answer.length);
      if (missing >= 0) {
        const own = fields[missing].own;
        own.setCustomValidity("Pick an option or type an answer");
        own.reportValidity();
        own.setCustomValidity("");
        return;
      }
      answerQuestions(d.question_id, {answers: answers}, [send, dismiss]);
    });
    dismiss.addEventListener("click", () => answerQuestions(d.question_id, {dismiss: true}, [send, dismiss]));
    questionCards.set(d.question_id, card);
    $("approvals").appendChild(card);
  }
  function dropQuestions(questionId) {
    const card = questionCards.get(questionId);
    if (card) { card.remove(); }
  }
  async function answerQuestions(questionId, body, buttons) {
    const mine = sessionId;
    let problem = "";
    buttons.forEach((button) => { button.disabled = true; });
    try {
      const reply = await api(sessionPath("/questions/" + encodeURIComponent(questionId)), {
        method: "POST",
        headers: {"content-type": "application/json"},
        body: JSON.stringify(body),
      });
      if (!reply.ok && reply.status !== 404 && reply.status !== 409) {
        problem = await reply.text();
        try { problem = JSON.parse(problem).message || problem; } catch (e) { }
      }
    } catch (e) {
      problem = e.message;
    }
    if (mine !== sessionId) { return; }
    if (!problem) { dropQuestions(questionId); return; }
    buttons.forEach((button) => { button.disabled = false; });
    addMessage("error", "error: the question was not answered: " + problem);
  }
  function renderUsage(d) {
    $("usage").textContent =
      "input " + d.input + " · output " + d.output + " · context " + d.context;
  }
  function renderTodos(d) {
    const box = $("todos");
    box.replaceChildren();
    for (const t of d.todos) { box.appendChild(el("div", stripText(t.status + ": " + t.content))); }
  }
  function handleEvent(name, d) {
    const stick = nearBottom();
    if (name === "turn_started") {
      turnId = d.turn_id;
      textBlock = null;
      textNode = null;
      thinkingBlock = null;
      thinkingNode = null;
      setRunning(true);
    } else if (name === "text_delta") {
      if (!textBlock) {
        textBlock = addMessage("assistant", "");
        textNode = document.createTextNode("");
        textBlock.appendChild(textNode);
      }
      textNode.appendData(stripText(d.text));
    } else if (name === "thinking_delta") {
      if (!thinkingBlock) {
        const details = el("details");
        details.appendChild(el("summary", "thinking"));
        thinkingBlock = el("pre", "");
        thinkingNode = document.createTextNode("");
        thinkingBlock.appendChild(thinkingNode);
        details.appendChild(thinkingBlock);
        $("messages").appendChild(details);
      }
      thinkingNode.appendData(stripText(d.text));
    } else if (name === "tool_started") {
      textBlock = null;
      textNode = null;
      thinkingBlock = null;
      thinkingNode = null;
      toolBlock(d);
    } else if (name === "tool_finished") {
      const div = tools.get(d.call_id);
      if (div) { finishToolBlock(div, d); }
    } else if (name === "approval_requested") {
      renderApproval(d);
    } else if (name === "approval_resolved") {
      markResolved(d);
    } else if (name === "question_asked") {
      renderQuestions(d);
    } else if (name === "question_resolved") {
      dropQuestions(d.question_id);
    } else if (name === "usage") {
      renderUsage(d);
    } else if (name === "turn_finished") {
      addMessage("stop", "turn finished: " + d.stop_reason);
      turnId = null;
      textBlock = null;
      textNode = null;
      thinkingBlock = null;
      thinkingNode = null;
      setRunning(false);
    } else if (name === "error") {
      addMessage("error", "error: " + (d.message || d.kind || "unknown"));
    } else if (name === "resync") {
      openSession(sessionId);
    } else if (name === "message_delivered") {
      addMessage("user", d.text);
    } else if (name === "message_queued") {
      addMessage("queued", d.text);
    } else if (name === "shell_finished") {
      addMessage("tool", d.command + "\\n" + d.output);
    } else if (name === "todos") {
      renderTodos(d);
    }
    scrollDown(stick);
  }
  function handleFrame(frame) {
    let name = "";
    let data = "";
    for (const line of frame.split("\\n")) {
      if (line.startsWith("id:")) {
        const at = Number(line.slice(3).trim());
        if (!Number.isNaN(at)) { lastEventId = at; }
      } else if (line.startsWith("event:")) {
        name = line.slice(6).trim();
      } else if (line.startsWith("data:")) {
        data += (data ? "\\n" : "") + line.slice(5).trim();
      }
    }
    if (!name || !data) { return; }
    let parsed;
    try { parsed = JSON.parse(data); } catch (e) { return; }
    handleEvent(name, parsed);
  }
  function scheduleReconnect(mine, generation, delay) {
    setTimeout(() => {
      if (mine === sessionId && generation === openGeneration) { subscribe(); }
    }, delay);
  }
  async function subscribe() {
    if (!sessionId) { return; }
    if (streaming && subscribedSession === sessionId) { return; }
    // A stale stream for another session is superseded, not waited on: abort it and take over (its exit
    // clears no flags this subscription owns — see the finally).
    if (streaming) { stopStream(); }
    const mine = sessionId;
    const generation = openGeneration;
    const cursor = lastEventId;
    subscribedSession = mine;
    const mineAbort = new AbortController();
    streaming = true;
    streamAbort = mineAbort;
    let aborted = false;
    try {
      const reply = await fetch(sessionPath("/events"), {
        headers: {"Last-Event-ID": String(cursor), "Accept": "text/event-stream"},
        signal: mineAbort.signal,
      });
      if (reply.status === 401) { location.reload(); return; }
      if (reply.status === 403 || reply.status === 404) {
        addMessage("error", "error: events refused (" + reply.status + ")");
        return;
      }
      if (!reply.ok || !reply.body) {
        addMessage("error", "error: events failed (" + reply.status + "), retrying");
        scheduleReconnect(mine, generation, backoffMs);
        backoffMs = Math.min(backoffMs * 2, 30000);
        return;
      }
      backoffMs = 1000;
      const reader = reply.body.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      for (;;) {
        const piece = await reader.read();
        if (piece.done) { break; }
        if (mine !== sessionId || generation !== openGeneration) { return; }
        buffer += decoder.decode(piece.value, {stream: true});
        let cut = buffer.indexOf("\\n\\n");
        while (cut >= 0) {
          if (mine !== sessionId || generation !== openGeneration) { return; }
          handleFrame(buffer.slice(0, cut));
          buffer = buffer.slice(cut + 2);
          cut = buffer.indexOf("\\n\\n");
        }
      }
    } catch (e) {
      aborted = mineAbort.signal.aborted;
    } finally {
      if (streamAbort === mineAbort) {
        streaming = false;
        streamAbort = null;
        subscribedSession = null;
      }
    }
    if (mine === sessionId && generation === openGeneration && !aborted) {
      scheduleReconnect(mine, generation, 1000);
    }
  }
  function stopStream() {
    if (streamAbort) { streamAbort.abort(); }
    streaming = false;
    streamAbort = null;
    subscribedSession = null;
  }
  async function openSession(id, title) {
    const generation = ++openGeneration;
    stopStream();
    sessionId = id;
    turnId = null;
    textBlock = null;
    textNode = null;
    thinkingBlock = null;
    thinkingNode = null;
    tools.clear();
    approvalCards.clear();
    questionCards.clear();
    $("session-title").textContent = "";
    $("messages").replaceChildren();
    $("approvals").replaceChildren();
    $("usage").textContent = "";
    $("todos").replaceChildren();
    setRunning(true);
    $("stop").disabled = true;
    backoffMs = 1000;
    let reply;
    try {
      reply = await api(sessionPath(""));
    } catch (e) {
      if (generation !== openGeneration) { return; }
      sessionId = null;
      setRunning(false);
      addMessage("error", "error: the session was not loaded: " + e.message);
      return;
    }
    if (generation !== openGeneration) { return; }
    if (!reply.ok) {
      sessionId = null;
      setRunning(false);
      addMessage("error", "error: the session was not loaded (" + reply.status + ")");
      return;
    }
    let session;
    try {
      session = await reply.json();
    } catch (e) {
      if (generation !== openGeneration) { return; }
      sessionId = null;
      setRunning(false);
      addMessage("error", "error: the session was not loaded: " + e.message);
      return;
    }
    if (generation !== openGeneration) { return; }
    $("session-title").textContent = stripText(title || session.id);
    $("messages").replaceChildren();
    $("approvals").replaceChildren();
    $("usage").textContent = "";
    $("todos").replaceChildren();
    for (const m of session.history) { renderHistory(m); }
    for (const a of session.pending_approvals || []) { renderApproval(a); }
    for (const q of session.pending_questions || []) { renderQuestions(q); }
    if (session.usage) { renderUsage(session.usage); }
    if (session.todos && session.todos.length > 0) { renderTodos({todos: session.todos}); }
    turnId = session.turn_id || null;
    lastEventId = turnId ? (session.turn_from_event_id ?? session.last_event_id) : session.last_event_id;
    setRunning(!!turnId);
    $("messages").scrollTop = $("messages").scrollHeight;
    if (generation !== openGeneration) { return; }
    subscribe();
  }
  async function loadSessions() {
    let reply;
    try {
      reply = await api("/v1/sessions");
    } catch (e) {
      addMessage("error", "error: the session list was not loaded: " + e.message);
      return;
    }
    if (!reply.ok) {
      addMessage("error", "error: the session list was not loaded (" + reply.status + ")");
      return;
    }
    let data;
    try {
      data = await reply.json();
    } catch (e) {
      addMessage("error", "error: the session list was not loaded: " + e.message);
      return;
    }
    const list = $("sessions");
    list.replaceChildren();
    for (const s of data.sessions) {
      if (s.archived_ms) { continue; }
      const item = el("li");
      const button = el("button", stripText(s.title || s.id));
      button.type = "button";
      button.addEventListener("click", () => openSession(s.id, s.title || s.id));
      item.appendChild(button);
      list.appendChild(item);
    }
  }
  async function newSession() {
    if (creating) { return; }
    creating = true;
    $("new-session").disabled = true;
    try {
      let reply;
      try {
        reply = await api("/v1/sessions", {
          method: "POST",
          headers: {"content-type": "application/json"},
          body: JSON.stringify({cwd: "."}),
        });
      } catch (e) {
        addMessage("error", "error: the session was not created: " + e.message);
        return;
      }
      if (!reply.ok) {
        addMessage("error", "error: the session was not created (" + reply.status + "): " + (await reply.text()));
        return;
      }
      let data;
      try {
        data = await reply.json();
      } catch (e) {
        addMessage("error", "error: the session was created but not opened: " + e.message);
        await loadSessions();
        return;
      }
      await loadSessions();
      openSession(data.id);
    } finally {
      creating = false;
      $("new-session").disabled = false;
    }
  }
  function restoreText(text) {
    if (!$("input").value) { $("input").value = text; }
  }
  async function sendMessage(event) {
    event.preventDefault();
    if (!sessionId) {
      addMessage("error", "error: open a session first");
      return;
    }
    if (sending) { return; }
    const text = $("input").value;
    if (!text.trim()) { return; }
    const mine = sessionId;
    sending = true;
    setRunning(true);
    let reply;
    try {
      reply = await api(sessionPath("/messages"), {
        method: "POST",
        headers: {"content-type": "application/json"},
        body: JSON.stringify({text: text}),
      });
    } catch (e) {
      sending = false;
      if (mine !== sessionId) { return; }
      setRunning(!!turnId);
      restoreText(text);
      addMessage("error", "error: the message may not have been sent: " + e.message);
      return;
    }
    if (mine !== sessionId) {
      sending = false;
      return;
    }
    if (!reply.ok) {
      let bodyText = "";
      try { bodyText = await reply.text(); } catch (e) { bodyText = ""; }
      sending = false;
      if (mine !== sessionId) { return; }
      setRunning(!!turnId);
      restoreText(text);
      addMessage("error", "error: the message was not sent (" + reply.status + "): " + bodyText);
      return;
    }
    if ($("input").value === text) { $("input").value = ""; }
    addMessage("user", text);
    let accepted = null;
    try { accepted = await reply.json(); } catch (e) { accepted = null; }
    sending = false;
    if (mine !== sessionId) { return; }
    turnId = (accepted && accepted.turn_id) || turnId;
    setRunning(true);
    subscribe();
  }
  async function stopTurn() {
    if (!sessionId || stopping) { return; }
    const mine = sessionId;
    stopping = true;
    const body = turnId ? {turn_id: turnId} : {};
    let reply;
    try {
      reply = await api(sessionPath("/stop"), {
        method: "POST",
        headers: {"content-type": "application/json"},
        body: JSON.stringify(body),
      });
    } catch (e) {
      stopping = false;
      if (mine === sessionId) {
        addMessage("error", "error: the stop was not sent: " + e.message);
      }
      return;
    }
    stopping = false;
    if (mine !== sessionId) { return; }
    if (!reply.ok) {
      addMessage("error", "error: the stop was not sent (" + reply.status + "): " + (await reply.text()));
      return;
    }
    const stopped = await reply.json().catch(() => ({}));
    if (mine !== sessionId) { return; }
    if (!stopped.stopped) { addMessage("stop", "the turn had already ended"); }
  }
  loadSessions();
  $("new-session").addEventListener("click", newSession);
  $("logout").addEventListener("click", async () => {
    let reply;
    try {
      reply = await fetch("/webui/logout", {method: "POST"});
    } catch (e) {
      addMessage("error", "error: logout was not sent: " + e.message);
      return;
    }
    if (!reply.ok) {
      addMessage("error", "error: logout was not sent (" + reply.status + ")");
      return;
    }
    location.reload();
  });
  $("composer").addEventListener("submit", sendMessage);
  $("stop").addEventListener("click", stopTurn);
  </script>
  </body></html>
HTML

struct LoginRequest
  username: String
  password: String
end

# A stored session: who, the fingerprint of the hash verified at login, and the users file as it then was.
struct Session
  username: String
  fingerprint: String
  snap: Users.FileSnap
end

def loopback_bind?(host: String) -> Bool
  return true if host == "localhost" or host == "::1"

  ipv4_loopback?(host)
end

def ipv4_loopback?(host: String) -> Bool
  parts = host.split(".")
  return false if parts.size != 4 or parts[0] != "127"

  parts.all? { |part| numeric_byte?(part) }
end

def numeric_byte?(part: String) -> Bool
  return false if part.empty? or part.bytes.size > 3

  part.bytes.to_a.all? { |byte| byte >= 48 and byte <= 57 }
end

def token_hash(token: String) -> String = OpenSSL.Digest.sha256_hexdigest(token.bytes)

def cookie_value(token: String, max_age: Int) -> String
  "#{COOKIE_NAME}=#{token}; HttpOnly; Secure; SameSite=Lax; Path=/; Max-Age=#{max_age}"
end

# The token of the single Cookie header: split on `;`, exact name match. The name twice in one header is
# ambiguous and reads as no session.
def cookie_token(conn: Bond.Conn) -> Optional[String]
  values = HTTP.header_values(conn.headers, "cookie")
  return none if values.size != 1

  prefix = "#{COOKIE_NAME}="
  seen = false
  found: Optional[String] = none
  for part in values[0].split(";")
    pair = part.strip
    if pair.start_with?(prefix)
      return none if seen

      seen = true
      token = pair.slice(prefix.length, pair.length - prefix.length)
      if not token.empty?
        found = some(token)
      end
    end
  end

  found
end

def stored_in(cell: ATS[String, String], key: String) -> Optional[String]
  case ATS.get(cell, key)
    ok(found) -> some(found)
    error(_) -> none
  end
end

def int_of(text: String) -> Optional[Int]
  case text.to_i
    ok(value) -> some(value)
    error(_) -> none
  end
end

# A stored `"username|expiry|fingerprint|kind|mode|user_id|size|content_hash"` that has not ended (monotonic
# clock: the store is memory-only, so a wall-clock jump cannot resurrect or spuriously kill a session).
def parse_session(stored: String) -> Optional[Session]
  parts = stored.split("|")
  return none if parts.size != 8

  for expiry in option_list(int_of(parts[1]))
    return none if expiry <= Time.monotonic_ms()

    for mode in option_list(int_of(parts[4]))
      for user_id in option_list(int_of(parts[5]))
        for size in option_list(int_of(parts[6]))
          snap = Users.FileSnap(kind: parts[3], mode: mode, user_id: user_id, size_bytes: size, content_hash: parts[7])
          return some(Session(username: parts[0], fingerprint: parts[2], snap: snap))
        end
      end
    end
  end

  none
end

# Whether the users file still backs `session`: unchanged since the login, or changed with the same user and
# the same password hash still in it. A file that cannot be read or is gone kills the session (fail closed).
def session_current?(sessions: Sessions.Sessions, session: Session) -> Bool
  for path in option_list(Users.path(sessions.options.env))
    return current_at(path, session)
  end

  false
end

def current_at(path: String, session: Session) -> Bool
  case Users.snapshot(path)
    ok(none) -> false
    ok(some(now)) -> same_file_or_user?(path, session, now)
    error(_) -> false
  end
end

def same_file_or_user?(path: String, session: Session, now: Users.FileSnap) -> Bool
  return true if not Users.changed?(session.snap, now)

  case Users.load(path)
    ok(accounts) -> fingerprint_current?(accounts, session)
    error(_) -> false
  end
end

def fingerprint_current?(accounts: List[Users.Account], session: Session) -> Bool
  for account in accounts
    return token_hash(account.password_hash) == session.fingerprint if account.username == session.username
  end

  false
end

# Past MAX_SESSIONS, the entry nearest expiry out (the token key breaks ties, deterministically).
def bound_sessions(store: Store) -> Void
  return if ATS.keys(store.cells).size < MAX_SESSIONS

  evict_earliest(store.cells, &session_expiry)
end

## Out of `cells`, the entry whose stored value scores earliest (`score_of` reads it; a missing entry scores 0);
## the key itself breaks ties, deterministically.
def evict_earliest(cells: ATS[String, String], score_of: Fn[String, Int]) -> Void
  chosen_key: Optional[String] = none
  chosen_score = 0
  for key in ATS.keys(cells)
    score = 0
    for stored in option_list(stored_in(cells, key))
      score = score_of.call(stored)
    end

    evict = chosen_key.none?
    if score < chosen_score
      evict = true
    elsif score == chosen_score
      for current in option_list(chosen_key)
        evict = key.compare(current) < 0
      end
    end

    if evict
      chosen_key = some(key)
      chosen_score = score
    end
  end

  for key in option_list(chosen_key)
    ATS.delete(cells, key)
  end
end

def session_expiry(stored: String) -> Int
  parts = stored.split("|")
  return 0 if parts.size != 8

  int_of(parts[1]).unwrap_or(0)
end

# Expired (or malformed) sessions out, at a login: the store's keys are few, and logins are slot-bounded.
def drain_expired(store: Store) -> Void
  for key in ATS.keys(store.cells)
    for stored in option_list(stored_in(store.cells, key))
      if parse_session(stored).none?
        ATS.delete(store.cells, key)
      end
    end
  end
end

def acquire_slot(store: Store) -> Bool
  case store.slots.recv(0)
    ok(_) -> true
    error(_) -> false
  end
end

def release_slot(store: Store) -> Void
  _ = store.slots.send(true, 0)
end

def login_inner(store: Store, sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case login_request(conn)
    ok(request) -> login_named(store, sessions, conn, Users.normalize(request.username), request.password)
    error(_) ->
      audit("-", "invalid")
      ok(invalid_body(conn))
  end
end

def login_named(
  store: Store,
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  username: String,
  password: String,
) -> Result[Bond.Conn]
  if throttled?(store, username)
    audit(username, "throttled")
    return ok(failure_conn(conn, 429, "throttled", "too many failed attempts, try again later"))
  end

  drain_expired(store)
  login_with(store, sessions, conn, username, password)
end

def login_request(conn: Bond.Conn) -> Result[LoginRequest]
  JSON.decode(try String.from_bytes(conn.body), LoginRequest, true)
end

def invalid_body(conn: Bond.Conn) -> Bond.Conn
  failure_conn(conn, 400, "invalid", "the login body must be {\"username\", \"password\"}")
end

def login_with(
  store: Store,
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  username: String,
  password: String,
) -> Result[Bond.Conn]
  for found in option_list(Users.path(sessions.options.env))
    return login_at(store, conn, found, username, password)
  end

  Logger.warning("webui login: no users file is configured")
  audit(username, "users-unavailable")
  ok(users_unavailable(conn))
end

# The file as it was before the load: a login verifies against the loaded accounts but binds its session to
# this snapshot, re-checked after the load — a file changed in between (a `passwd` landing mid-login) refuses
# the login rather than binding the old fingerprint to the new file.
def login_at(store: Store, conn: Bond.Conn, path: String, username: String, password: String) -> Result[Bond.Conn]
  case Users.snapshot(path)
    ok(before) -> login_loaded(store, conn, path, before, username, password)
    error(e) -> load_failed(conn, username, e)
  end
end

def login_loaded(
  store: Store,
  conn: Bond.Conn,
  path: String,
  before: Optional[Users.FileSnap],
  username: String,
  password: String,
) -> Result[Bond.Conn]
  case Users.load(path)
    ok(accounts) -> login_recheck(store, conn, path, accounts, before, username, password)
    error(e) -> load_failed(conn, username, e)
  end
end

def login_recheck(
  store: Store,
  conn: Bond.Conn,
  path: String,
  accounts: List[Users.Account],
  before: Optional[Users.FileSnap],
  username: String,
  password: String,
) -> Result[Bond.Conn]
  case Users.snapshot(path)
    ok(after) ->
      if snap_changed?(before, after)
        Logger.warning("webui login: the users file changed while loading")
        audit(username, "users-unavailable")
        return ok(users_unavailable(conn))
      end

      for snap in option_list(after)
        return check_password(store, conn, accounts, snap, username, password)
      end

      # Missing at both snapshots: no account can match, but the failure still pays the nobody verify.
      Password.verify_nobody()
      failed_login(store, conn, username)
    error(e) -> load_failed(conn, username, e)
  end
end

## The users file did not load: warn, audit and answer as unavailable.
def load_failed(conn: Bond.Conn, username: String, e: Error) -> Result[Bond.Conn]
  Logger.warning("webui login: the users file did not load: #{e.message}")
  audit(username, "users-unavailable")
  ok(users_unavailable(conn))
end

def snap_changed?(before: Optional[Users.FileSnap], after: Optional[Users.FileSnap]) -> Bool
  for first in option_list(before)
    for now in option_list(after)
      return Users.changed?(first, now)
    end

    return true
  end

  after.some?
end

def check_password(
  store: Store,
  conn: Bond.Conn,
  accounts: List[Users.Account],
  snap: Users.FileSnap,
  username: String,
  password: String,
) -> Result[Bond.Conn]
  # An over-long password is refused by `Password.verify` without its work, which would time differently from
  # a wrong one: pay the nobody verify here so every failure path costs the same.
  if password.bytes.size > Password.MAX_BYTES
    Password.verify_nobody()
    return failed_login(store, conn, username)
  end

  for account in accounts
    if account.username == username
      case Password.verify(password, account.password_hash)
        ok(matched) if matched ->
          clear_failure_entry(store, username)
          audit(username, "succeeded")
          return ok(logged_in(store, conn, username, snap, account.password_hash))
        ok(_) -> return failed_login(store, conn, username)
        error(_) ->
          Password.verify_nobody()
          return failed_login(store, conn, username)
      end
    end
  end

  Password.verify_nobody()
  failed_login(store, conn, username)
end

def failed_login(store: Store, conn: Bond.Conn, username: String) -> Result[Bond.Conn]
  register_failure(store, username)
  audit(username, "failed")
  ok(invalid_login(conn))
end

def users_unavailable(conn: Bond.Conn) -> Bond.Conn = failure_conn(conn, 500, "users_unavailable", "users unavailable")

def invalid_login(conn: Bond.Conn) -> Bond.Conn = failure_conn(conn, 401, "unauthorized", INVALID_LOGIN)

def logged_in(
  store: Store,
  conn: Bond.Conn,
  username: String,
  snap: Users.FileSnap,
  password_hash: String,
) -> Bond.Conn
  # Rotation: the session this login arrived with (if any) ends here; the new token replaces it.
  for old in option_list(cookie_token(conn))
    ATS.delete(store.cells, token_hash(old))
  end

  token = OpenSSL.Random.hex(32)
  put_session(store, token, username, Time.monotonic_ms() + SESSION_MS, token_hash(password_hash), snap)
  body = JSON.encode(JSON.object({"username": JSON.from(username)}))
  Bond.header(json_conn(conn, 200, body), "set-cookie", cookie_value(token, SESSION_MS / 1000))
end

def throttled_locked(store: Store, username: String) -> Bool
  for stored in option_list(stored_in(store.failures, username))
    count = failure_count(stored)
    if count >= THROTTLE_MIN_FAILURES
      parts = stored.split("|")
      for last in option_list(int_of(parts[1]))
        return Time.monotonic_ms() - last < failure_wait_ms(count)
      end
    end
  end

  false
end

def register_locked(store: Store, username: String) -> Void
  count = 1
  fresh = true
  for stored in option_list(stored_in(store.failures, username))
    count = failure_count(stored) + 1
    fresh = false
  end

  if fresh and ATS.keys(store.failures).size >= MAX_FAILURE_ENTRIES
    evict_oldest_failure(store)
  end

  ATS.put(store.failures, username, "#{count}|#{Time.monotonic_ms()}")
end

def failure_wait_ms(count: Int) -> Int
  wait = THROTTLE_BASE_MS
  steps = count - THROTTLE_MIN_FAILURES
  while steps > 0 and wait < THROTTLE_MAX_MS
    wait = wait * 2
    steps = steps - 1
  end

  return THROTTLE_MAX_MS if wait > THROTTLE_MAX_MS

  wait
end

def failure_count(stored: String) -> Int
  parts = stored.split("|")
  return 0 if parts.size != 2

  int_of(parts[0]).unwrap_or(0)
end

def failure_last(stored: String) -> Int
  parts = stored.split("|")
  return 0 if parts.size != 2

  int_of(parts[1]).unwrap_or(0)
end

# The one entry with the oldest last failure (the name itself breaks ties, deterministically).
def evict_oldest_failure(store: Store) -> Void
  evict_earliest(store.failures, &failure_last)
end

def clear_failure_entry(store: Store, username: String) -> Void
  held = acquire_failure_lock(store)
  ATS.delete(store.failures, username)
  release_failure_lock(store, held)
end

# The failure lock: one token in a channel. Taken only around the short accounting sections above, never
# across a password verify; a take that times out (a wedged holder) proceeds unlocked rather than stall a
# login — the counts stay accurate for completed failures, which is all the throttle asks.
# Acquire returns whether the token was actually taken: on a timeout the caller proceeds unlocked (bounded
# sections, so this is a backstop, not a path taken in practice), and `release_failure_lock` must then not
# send — an unconditional send would put a second token in the channel and admit a third caller while the
# real holder is still inside.
def acquire_failure_lock(store: Store) -> Bool
  case store.failure_lock.recv(5000)
    ok(_) -> true
    error(_) -> false
  end
end

def release_failure_lock(store: Store, held: Bool) -> Void
  if held
    _ = store.failure_lock.send(true, 0)
  end
end

def audit(username: String, outcome: String) -> Void
  Logger.warning("webui login #{outcome} user=#{audit_name(username)}")
end

def html_escape(text: String) -> String
  text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;").replace("'", "&#39;")
end

# The username as audited: control bytes removed (they would forge log lines), at most 32 characters.
def audit_name(username: String) -> String
  kept: List[Int] = []
  for byte in username.bytes.to_a
    if byte >= 32 and byte != 127
      kept = kept.push(byte)
    end
  end

  # Bytes of the given text without its ASCII controls: still valid UTF-8, and in 0..255.
  text = String.from_bytes(Bytes.from_list(kept).unwrap!).unwrap!
  return text.slice(0, 32) if text.length > 32

  text
end

def failure_conn(conn: Bond.Conn, status: Int, kind: String, message: String) -> Bond.Conn
  json_conn(conn, status, Protocol.encode_failure(Protocol.Failure(kind: kind, message: message)))
end

def json_conn(conn: Bond.Conn, status: Int, text: String) -> Bond.Conn
  Bond.header(
    Bond.header(Bond.text(conn, status, text), "content-type", "application/json"),
    "cache-control",
    "no-store",
  )
end

def html(conn: Bond.Conn, page: String) -> Bond.Conn
  Bond.header(
    Bond.header(Bond.text(conn, 200, page), "content-type", "text/html; charset=utf-8"),
    "cache-control",
    "no-store",
  )
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(found) -> [found]
    none -> []
  end
end
