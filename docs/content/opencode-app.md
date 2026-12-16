---
title: OpenCode app
description: Chat with Finn from the OpenCode app, on this machine or on your phone, with a password and approvals.
weight: 45
---

# OpenCode app

The [OpenCode](https://opencode.ai) app can use Finn as its server: Finn answers the part of the OpenCode API that a chat needs. You pick a session or start one, send messages, follow the answer as it is written, stop it, and approve or refuse what Finn wants to run.

## Start the server for the app

The app reaches Finn through a second listener, which exists only when `FINN_COMPAT_PASSWORD` is set. Choose a long password: whoever has it can run commands on your machine through Finn.

```sh
finn stop    # the running server does not have the listener
read -rsp "Password: " FINN_COMPAT_PASSWORD && export FINN_COMPAT_PASSWORD
finn serve --approvals
```

`read -rsp` keeps the password out of the shell's history (bash). `--approvals` makes Finn ask before a call that no rule allows; without it the model runs commands without asking ([Approvals and security](security.md)). The server runs until Ctrl+C in that terminal.

The listener is on `127.0.0.1`, port 4096: enough for an app on the same machine. `FINN_COMPAT_HOST` and `FINN_COMPAT_PORT` change it.

## Reach it from your phone

The listener is plain HTTP, so use a VPN between the phone and the machine (Tailscale or WireGuard, for example). It encrypts the traffic and works away from home. Listen on the machine's address in the VPN:

```sh
FINN_COMPAT_HOST=VPN_ADDRESS finn serve --approvals
```

On a home network that you trust, the machine's address in that network works too, but the password then travels in the clear: do it only for a try, and never on a public network. Do not forward the port on your router.

## Add the server in the app

| Field | Value |
|---|---|
| URL | `http://ADDRESS:4096` (`http://127.0.0.1:4096` on the same machine) |
| User | `opencode` |
| Password | the one of `FINN_COMPAT_PASSWORD` |

If the app cannot connect, check that `finn serve` is still running, that the address is the one in `FINN_COMPAT_HOST`, and that the firewall lets the port through.

## Answer an approval

When Finn asks, the app shows the whole command, or the file and the change, with these answers:

- **Once**: runs this call.
- **Always**: allows the same call, or for a command the pattern that the app shows, in this session only. No rule is stored. A change under `.git/` or `.finn/` does not offer it.
- **Reject**: the call does not run.

An answer from the terminal, a timeout or a stop also removes the request from the app. The app's own auto-approve setting answers every request for you: leave it off.

## What does not work yet

- Files and images in a message of the app. The [terminal clients](cli.md) send images.
- The steps of a subagent: the app shows only the call that started it, and its approvals.
- Archiving, forking and compacting a session from the app.

The routes, events and limits in detail are in [Server API and events](server.md#opencode-app-compatibility).
