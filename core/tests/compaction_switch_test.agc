import Protocol from "pkg/protocol/protocol"
import Compaction from "../src/agent/compaction"
import Config from "../src/config/config"
import Fake from "support/fake_llm"
import H from "support/harness"

# A session that moves to a model with a smaller window compacts before its first call there. The model that held the
# context writes the summary, since the new one may not take the history; a second turn has nothing left to fold.
def test_a_move_to_a_smaller_model_compacts_first_with_the_model_that_held_the_context() -> Result[Void]
  replies = [
    "models_big.json",
    "text.sse",
    "text_cached.sse",
    "models_small.json",
    "summary.sse",
    "text.sse",
    "text.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    try Test.eq(try said_in_turns(h, id, ["Say hello.", "Again."]), [])
    model = (try H.session(h, id)).model
    try moved(h, id, "other", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on.", "And on."]), [])
    asked = try requests(h, 7)
    try Test.eq(
      asked.map { |r| r.path },
      [
        "/v1/models",
        "/v1/chat/completions",
        "/v1/chat/completions",
        "/other/models",
        "/v1/chat/completions",
        "/other/chat/completions",
        "/other/chat/completions",
      ],
    )

    summary_request = try JSON.parse(asked[4].body)
    try Test.eq([string(summary_request, "model"), contents(summary_request)[0]], [model, Compaction.SYSTEM])
    after = try JSON.parse(asked[5].body)
    try Test.eq(string(after, "model"), "m1")
    Test.eq(contents(after).drop(1), ["Say hello.", summary(), "Go on."])
  end
end

# `models` of the config: the window of a model goes before `FINN_CONTEXT_WINDOW`, a million here, also after a move
# and a restart.
def test_a_model_with_a_window_of_its_own_compacts_by_it() -> Result[Void]
  setup = H.Setup(
    replies: ["text.sse", "text_cached.sse", "summary.sse", "text_cached.sse", "summary.sse", "text.sse"],
    providers: ["other"],
    model_limits: {"other/m1": Config.ModelLimits(context_window: 120)},
  )

  H.using(setup) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    H.restarted(h, setup, "") do |again|
      try Test.eq(try said_in_turns(again, id, ["And on."]), [])
      Test.eq((try requests(again, 6)).map { |r| r.path.split("/")[1] }, ["v1", "v1", "v1", "other", "other", "other"])
    end
  end
end

# A model with a limit of its own does not compact at the `compact_at` of the server; one with none does.
def test_the_limit_of_a_model_replaces_those_of_the_server() -> Result[Void]
  setup = H.Setup(
    replies: ["text.sse", "text_cached.sse", "text_cached.sse", "summary.sse", "text.sse"],
    providers: ["other"],
    compact_at: 96,
    model_limits: {"other/m1": Config.ModelLimits(compact_percent: 90)},
  )

  H.using(setup) do |h|
    id = try H.new_session(h)
    first = try H.session(h, id)
    try moved(h, id, "other", "m1")
    _ = try said_in_turns(h, id, ["Say hello.", "Again.", "Go on."])
    try moved(h, id, first.provider, first.model)
    try Test.eq(try said_in_turns(h, id, ["And on."]), [])
    asked = try requests(h, 5)
    try Test.eq(asked.map { |r| r.path.split("/")[1] }, ["other", "other", "other", "other", "v1"])
    Test.assert(asked[3].body.include?("You summarize part"), "the fourth request is not the summary")
  end
end

# The model that held the context fails, and is not tried again as other calls are: the session's own model writes the
# summary, and the session stays on it.
def test_the_new_model_writes_the_summary_when_the_old_one_cannot() -> Result[Void]
  replies = [
    "models_big.json",
    "text.sse",
    "text_cached.sse",
    "models_small.json",
    "503:bad_request.json",
    "summary.sse",
    "text.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    asked = (try requests(h, 7)).drop(4)
    try Test.eq(
      asked.map { |r| r.path },
      ["/v1/chat/completions", "/other/chat/completions", "/other/chat/completions"],
    )

    Test.eq(contents(try JSON.parse(asked[2].body)).drop(1), ["Say hello.", summary(), "Go on."])
  end
end

# A message that only the new model was sent is not in the summary request to the old one, here by `/compact` after
# turns that failed on the new model; it stays in the history.
def test_the_old_model_never_gets_a_message_sent_to_the_new_one() -> Result[Void]
  refused = "400:bad_request.json"
  replies = ["text.sse", "text_cached.sse", refused, refused, "summary.sse", "text.sse"]
  H.using(H.Setup(replies: replies, providers: ["other"])) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq((try said_in_turns(h, id, ["A secret.", "Again, please."])).size, 2)
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    asked = (try requests(h, 6)).drop(4)
    try Test.eq(asked.map { |r| r.path }, ["/v1/chat/completions", "/other/chat/completions"])
    try Test.eq(asked.map { |r| r.body.include?("A secret.") }, [false, true])
    Test.assert(asked[0].body.include?("Again."), "the summary leaves out what the old model was sent")
  end
end

# The same after a fold whose request the third model refuses: the fold moved the message to another place.
def test_a_second_fold_in_a_turn_does_not_go_to_the_old_model() -> Result[Void]
  replies = [
    "models_big.json",
    "text.sse",
    "text_cached.sse",
    "models_big.json",
    "400:bad_request.json",
    "models_small.json",
    "summary.sse",
    "400:context_overflow.json",
    "summary.sse",
    "text.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other", "third"])) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    _ = try said_in_turns(h, id, ["A secret."])
    try moved(h, id, "third", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    asked = (try requests(h, 10)).drop(6)
    try Test.eq(
      asked.map { |r| r.path },
      ["/v1/chat/completions"] + ["/third/chat/completions", "/third/chat/completions", "/third/chat/completions"],
    )

    Test.eq(asked[0].body.include?("A secret."), false)
  end
end

# A turn that was stopped before its call sent nothing to its model, here the old one again.
def test_a_turn_stopped_before_its_call_does_not_widen_what_the_old_model_was_sent() -> Result[Void]
  replies = [
    "models_big.json",
    "text.sse",
    "text_cached.sse",
    "models_big.json",
    "400:bad_request.json",
    "models_big.json@hold",
    "summary.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    first = try H.session(h, id)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    _ = try said_in_turns(h, id, ["A secret."])
    try moved(h, id, first.provider, first.model)
    _ = try H.send(h, id, "Go on.")
    _ = try requests(h, 6)
    _ = try H.post(h, Protocol.stop_path(id), "")
    _ = try H.idle(h, id)
    H.release(h)
    try moved(h, id, "other", "m1")
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    asked = try H.next_request(h)
    Test.eq([asked.path, "#{asked.body.include?("A secret.")}"], ["/v1/chat/completions", "false"])
  end
end

# The compaction model of the old provider never held the context: the model that did writes the summary.
def test_the_old_provider_summarizes_with_the_model_of_the_session() -> Result[Void]
  replies = ["text.sse", "text_cached.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, compact_model: "cheap", providers: ["other"])) do |h|
    id = try H.new_session(h)
    model = (try H.session(h, id)).model
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    asked = (try requests(h, 3)).last
    Test.eq([asked.path, string(try JSON.parse(asked.body), "model")], ["/v1/chat/completions", model])
  end
end

# The window that a turn of the old model asked for comes after the move: it is not the one of the new model.
def test_a_window_told_after_a_move_is_not_the_new_models() -> Result[Void]
  replies = ["models_big.json@hold", "text.sse", "models_small.json", "text.sse"]
  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    _ = try H.next_request(h)
    try moved(h, id, "other", "m1")
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    _ = try H.next_request(h)
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    Test.eq((try requests(h, 2)).map { |r| r.path }, ["/other/models", "/other/chat/completions"])
  end
end

# After a logout of the old provider the session's own model writes the summary.
def test_a_provider_logged_out_gets_no_summary_request() -> Result[Void]
  replies = ["models_small.json", "text.sse", "text_cached.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, logins: ["paid"], providers: ["other"])) do |h|
    login = Protocol.encode_login(Protocol.Login(key: "sk-paid"))
    try Test.eq((try H.call(h, "POST", Protocol.auth_path("paid"), login, H.auth(h))).status, 200)
    id = try H.new_session_in(h, h.work, none, some("paid"))
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq((try H.call(h, "DELETE", Protocol.auth_path("paid"), "", H.auth(h))).status, 200)
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    Test.eq((try requests(h, 4)).drop(1).map { |r| r.path.split("/")[1] }, ["paid", "paid", "other"])
  end
end

# A move in the tree gives the history of another branch, which the model of the last call may not have been sent.
def test_a_move_in_the_tree_forgets_the_model_of_the_last_call() -> Result[Void]
  replies = ["text.sse", "text_cached.sse", "text.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, providers: ["other"])) do |h|
    id = try H.new_session(h)
    first = try H.session(h, id)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    _ = try said_in_turns(h, id, ["Go on."])
    tree = try Protocol.decode_session_tree((try H.get(h, Protocol.tree_path(id))).text)
    last = tree.nodes.last
    try Test.eq(
      (try H.post(h, Protocol.branch_path(id), Protocol.encode_branch(Protocol.Branch(entry: last.id)))).status,
      200,
    )

    try moved(h, id, first.provider, first.model)
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    Test.eq((try requests(h, 4)).last.path, "/v1/chat/completions")
  end
end

# A turn of the old provider that fetches its token after a move to another one does not take the session back.
def test_a_token_fetched_after_a_move_stays_with_its_provider() -> Result[Void]
  replies = ["401:unauthorized.json@hold", "text.sse", "openai_chat/text.sse"]
  H.using(H.Setup(api: "anthropic", fresh_token: "fresh", replies: replies, providers: ["other"])) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hi.")
    _ = try H.next_request(h)
    try moved(h, id, "other", "m1")
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    _ = try H.next_request(h)
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    Test.eq((try H.next_request(h)).path, "/other/chat/completions")
  end
end

# The other way round, the limit of the smaller model no longer counts.
def test_a_move_to_a_larger_model_does_not_compact() -> Result[Void]
  replies = ["models_small.json", "text.sse", "text_cached.sse", "models_big.json", "text.sse"]
  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    paths = (try requests(h, 5)).drop(3).map { |r| r.path }
    Test.eq(paths, ["/other/models", "/other/chat/completions"])
  end
end

# After `/compact` nothing measured the context: a move to a smaller model does not fold the summary again.
def test_a_compacted_session_is_not_compacted_again_after_a_move() -> Result[Void]
  replies = ["models_big.json", "text.sse", "text_cached.sse", "summary.sse", "models_small.json", "text.sse"]
  setup = H.Setup(replies: replies, context_window: 0, providers: ["other"])
  H.using(setup) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    try moved(h, id, "other", "m1")
    H.restarted(h, setup, "") do |again|
      try Test.eq(try said_in_turns(again, id, ["Go on."]), [])
      paths = (try requests(again, 6)).drop(4).map { |r| r.path }
      Test.eq(paths, ["/other/models", "/other/chat/completions"])
    end
  end
end

private

# Sends each text as a turn of its own and waits for its end; the failures told meanwhile.
def said_in_turns(h: H.Harness, id: String, texts: List[String]) -> Result[List[String]]
  sub = try H.subscribe(h, id, some((try H.session(h, id)).last_event_id))
  for text in texts
    _ = try H.send(h, id, text)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
  end

  H.close(sub)
  ok(failures(sub.seen))
end

def moved(h: H.Harness, id: String, provider: String, model: String) -> Result[Void]
  answer = try H.update(h, id, Protocol.UpdateSession(provider: some(provider), model: some(model)))
  Test.eq(answer.status, 200)
end

def requests(h: H.Harness, count: Int) -> Result[List[Fake.Seen]]
  seen: List[Fake.Seen] = []
  for _i in 1..count
    seen = seen.push(try H.next_request(h))
  end

  ok(seen)
end

def failures(seen: List[H.Seen]) -> List[String]
  seen.flat_map do |s|
    case s.event
      Protocol.Event.Error(failure) -> [failure.kind]
      _ -> []
    end
  end
end

def string(json: JSON.Value, key: String) -> String
  JSON.string(JSON.get(json, key).unwrap_or(JSON.null())).unwrap_or("")
end

def contents(request: JSON.Value) -> List[String]
  none_yet: List[JSON.Value] = []
  JSON.list(JSON.get(request, "messages").unwrap_or(JSON.null())).unwrap_or(none_yet).map { |m| string(m, "content") }
end

def summary() -> String = "Summary of the session so far:\n\nThe user said hello and the agent greeted back."
