---
title: Providers
description: The model providers Finn talks to, how to log in to one, and how to add an OpenAI-compatible API of your own.
weight: 20
---

# Providers

A provider is where the model runs: a company's API or a server of your own. The server offers several at once, and each session uses one. Pick it with `/model PROVIDER/NAME` in a session, or `--provider` for a new one.

## The providers

| Provider | Offered when | Key | API |
|---|---|---|---|
| `local` | always | `FINN_API_KEY` (optional) | `FINN_API` at `FINN_BASE_URL` |
| `anthropic` | always | see [Anthropic](#anthropic) | Anthropic Messages |
| `openai` | its key is set or stored | `OPENAI_API_KEY` | OpenAI Responses |
| `openrouter` | its key is set or stored | `OPENROUTER_API_KEY` | OpenAI chat completions |
| `fireworks` | its key is set or stored | `FIREWORKS_API_KEY` | OpenAI chat completions |
| `groq` | its key is set or stored | `GROQ_API_KEY` | OpenAI chat completions |
| `deepseek` | its key is set or stored | `DEEPSEEK_API_KEY` | OpenAI chat completions |
| `opencode-go` | its key is set or stored | `OPENCODE_API_KEY` | the API of each model: chat completions, OpenAI Responses or Anthropic Messages ([OpenCode Go](#opencode-go)) |
| `chatgpt` | you signed in with `finn login chatgpt` | your ChatGPT plan ([ChatGPT](#chatgpt-plus-or-pro)) | OpenAI Responses (Codex) |

Your config file can add more, or replace one of these: see [Your own provider](#your-own-provider).

A model call fails when its API sends nothing for 2 minutes in the middle of an answer.

Finn reuses HTTP connections to the same provider origin. A request waiting for a free connection uses part of its request timeout. Model lists can use gzip or deflate. Model answers stream as uncompressed server-sent events.

## Log in

```sh
finn login              # pick a provider, then paste its key
finn login openrouter   # or name it
finn logout openrouter  # remove its stored key
finn logout             # remove every stored key (and the base URL of local)
```

In `finn` (the full screen), `/login` and `/logout` do the same. The key is asked for and hidden; it is never an argument.

A login checks the key with one call to the provider (`GET /models`, or `/key` for OpenRouter) and stores it in `~/.config/finn/auth.json` (`$XDG_CONFIG_HOME/finn/auth.json` when that is set), with mode 0600. Finn does not read the file when others may read it or another user owns it, and the server says why. A key is never logged.

A key variable in the environment wins over a stored key.

The login list also shows `Claude Pro/Max: coming`. It is listed but cannot be used: picking it says there is no login for it yet.

## Pick a provider and a model

- In a session: `/model` alone lists the models or shows the current one. `/model NAME` changes the model on the session's provider, and `/model PROVIDER/NAME` changes both, from the next turn on. On OpenRouter, `/model openrouter/anthropic/NAME` keeps the session on OpenRouter.
- For a new session: `finn --provider NAME --model NAME` (or `finn chat` with the same options).
- For the server: `FINN_PROVIDER` (`finn serve --provider`) is the provider of a session that names none, and `FINN_MODEL` (`--model`) its model.
- A session that names none, with no variable set, uses the provider and model last picked ([the order](config.md#the-provider-and-model-of-a-new-session)). `finn login X` says `use finn --provider X, or /model, to use it` when a choice or `FINN_PROVIDER` is already set.

The server takes any model name. `/model NAME` with a name that the session's provider does not list but another provider does, whole or in part, changes nothing and names those models (`/model local/NAME` keeps the name on `local`). When the first turn after `/model` fails, the client says so; check the name. When the local server does not answer, the client says that `/model PROVIDER/NAME` picks another provider.

When a session leaves the OpenAI Responses API, Finn keeps its earlier `apply_patch` calls and their results in the conversation. It sends those calls as historical function calls with the patch text in a JSON argument. It does not run them again or make `apply_patch` available on the new API.

## OpenCode Go

`opencode-go` is the OpenCode Go subscription, at `https://opencode.ai/inference/go/v1`. The requests go compressed with gzip. Give it the key of your OpenCode account, then pick a model:

```sh
finn login opencode-go        # or set OPENCODE_API_KEY
finn --provider opencode-go   # the model is deepseek-v4.1-flash; --model NAME picks another
```

Each model is served with the API that [models.dev](https://models.dev) gives it: OpenAI chat completions, OpenAI Responses (`/responses`) or Anthropic Messages (`/messages`, the key in `x-api-key`), at the URL above; a Responses or Messages model is called at the URL its entry gives instead when that has the same scheme, host and port, so your key goes to no other host. A model the catalog does not list uses chat completions. `/model` leaves out the models whose API Finn does not speak, such as Google's, and choosing one is refused. Each call carries `x-opencode-client: finn` and `x-opencode-session` with the session id, which OpenCode requires to route a call.

## Local: llama.cpp and other servers

`local` is any server with an OpenAI-compatible API. By default it is a llama.cpp `llama-server` at `http://127.0.0.1:8080/v1`:

```sh
llama-server -m model.gguf --port 8080
finn
```

| Variable | `finn serve` flag | Default |
|---|---|---|
| `FINN_BASE_URL` | `--base-url` | `http://127.0.0.1:8080/v1` |
| `FINN_API` | `--api` | `openai` (chat completions); or `openai_responses` |
| `FINN_API_KEY` | | none |
| `FINN_MODEL` | `--model` | `default` |

`finn login local` (or `/login local`) sets the base URL without a variable: it asks for the URL, checks that `GET /models` answers there, and stores it in `auth.json`, so the server uses it (and its `/props`) from then on, also after a restart. The check sends `FINN_API_KEY` as a Bearer token when it is set, as the turns do, so a server that needs a key can log in. The URL is `http://` or `https://`, a host and a path, with no user, password, query or fragment. `FINN_BASE_URL` wins over a stored URL. `finn logout local` goes back to the default.

## Anthropic

`anthropic` uses the Anthropic Messages API at `ANTHROPIC_BASE_URL`, else Anthropic's own. Its credential is the first of:

1. `ANTHROPIC_API_KEY`;
2. `ANTHROPIC_AUTH_TOKEN`;
3. a key stored by `finn login anthropic`;
4. the token of `ant auth login` (the Anthropic CLI), fetched again after a 401.

Finn asks for the prompt cache on every request. `FINN_API=anthropic` (`finn serve --api anthropic`) makes it the server's provider, with `claude-opus-5-5` as its default model.

## ChatGPT Plus or Pro

`chatgpt` runs the Codex models of your ChatGPT plan, with no API key:

```sh
finn login chatgpt      # or /login chatgpt in finn
```

Finn opens a dialog with a URL and a code. Open the URL and sign in. Press `c` in Finn to copy just the code, then paste it in the browser within 15 minutes. Finn uses your configured clipboard. Delivery through tmux or OSC 52 cannot be confirmed. If copying is unavailable or pasting fails, type the displayed code instead.

`Esc` closes the dialog and stops this client from waiting. It does not cancel authorization on the server or undo a clipboard write already in progress. If you complete authorization in the browser, the server can still save the login.

After sign-in, Finn lists the models of your plan and keeps the tokens in `chatgpt.json` in the state folder (`~/.local/state/finn`), mode 0600, apart from `auth.json`. The first of the list is the default model. An expired token is refreshed when a call gets a 401, once for all sessions at a time. `finn logout chatgpt` removes the file.

Finn refreshes the ChatGPT model list in the background when the server starts and every six hours. It uses the current Codex client version on every request. Run `/model refresh` to fetch and display the list immediately without signing in again or switching models.

Finn keeps the start of a session's requests the same and names the session to Codex, so that most of the prompt comes from the prompt cache. A subagent uses the cache key of the session that started it. The footer shows the part that was cached. The requests go to Codex compressed with gzip.

Finn keeps the last successful list in `chatgpt-models.json` beside the login file. If Codex is unavailable, you can still pick a model from that list. When upgrading, Finn reads the list from an older login file until the first successful refresh. Logging out removes both files.

## Your own provider

The `providers` list of your config file (`~/.config/finn/config.json`) adds an OpenAI-compatible API, or replaces a preset of the same name:

```json
{
  "providers": [
    {
      "name": "together",
      "api": "openai",
      "base_url": "https://api.together.xyz/v1",
      "key_env": "TOGETHER_API_KEY",
      "models": ["meta-llama/Llama-3.3-70B-Instruct-Turbo"]
    }
  ]
}
```

- `name` and `base_url` are required. A name has no `/`.
- `api` is `openai` (chat completions, the default) or `openai_responses`.
- With `key_env`, the provider is offered only when that variable is set or a login stored its key. Without it, the provider needs no key.
- `models` are the names a client offers in `/model`.
- `image_models` are the models that take images, as the catalog may not say so for a model of yours ([Sessions](sessions.md#images)).

An entry that replaces a preset keeps what the preset sets besides the URL, the key variable and the models: the default model and the headers of `opencode-go`, that `opencode-go` serves each model with its own API, and where a login checks a key.

The server warns when two providers take the same key variable: that key would go to both URLs.

## Costs

When the [models.dev](https://models.dev) catalog has the prices of the model, each usage event has its cost in USD: the call's, the turn's and the session's. The server loads the catalog at the start and keeps it a day. `FINN_MODELS_URL=off` turns it off.
