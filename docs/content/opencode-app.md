---
title: OpenCode app
description: Chat with Finn from the OpenCode app, on this machine or on your phone, with a password and approvals.
weight: 45
---

# OpenCode app

The [OpenCode](https://opencode.ai) app can use Finn as its server: Finn answers the part of the OpenCode API that a chat needs. You pick a session or start one, send messages, follow the answer as it is written, stop it, and approve or refuse what Finn wants to run.

Two rules for every setup: **always a long password**, since whoever has it can run commands on your machine through Finn, and **HTTPS as soon as the app is on another device**, since Finn's listener is plain HTTP and the password would travel in the clear.

## Start the server for the app

The app reaches Finn through a second listener, which exists only when `FINN_COMPAT_PASSWORD` is set:

```sh
finn stop    # the running server does not have the listener
printf 'Password: '; read -rs FINN_COMPAT_PASSWORD; echo; export FINN_COMPAT_PASSWORD
finn serve --approvals
```

`read -rs` keeps the password out of the shell's history (bash and zsh). The log says `OpenCode compat http://127.0.0.1:4096 (user opencode)` when the listener is open. The server runs until Ctrl+C in that terminal.

The listener stays on `127.0.0.1`, port 4096; `FINN_COMPAT_PORT` picks another port. Do not confuse it with the port of OpenCode's own server.

`--approvals` makes Finn ask before a risky call; without it the model runs commands without asking. Commands such as `ls` and edits in the session folder run, and `rm`, `sudo`, `git push`, a path outside the folder, a web fetch and an MCP tool ask: see [What asks](security.md#what-asks), and [Ask for more](security.md#ask-for-more) to be asked for every command and edit.

## HTTPS for another device

Leave Finn on `127.0.0.1` and put a program that speaks HTTPS in front of it, on the same machine.

**Tailscale**, for your own devices only: nothing is open to the internet. With Tailscale on both devices, and HTTPS certificates turned on for your tailnet:

```sh
tailscale serve 4096
```

It prints the address, `https://MACHINE.TAILNET.ts.net`.

**A reverse proxy**, when you have a domain that points to the machine. With Caddy, which gets the certificate itself:

```sh
caddy reverse-proxy --from finn.example.com --to 127.0.0.1:4096
```

This one can be reached by anyone who can reach the machine, so only the password protects it. Prefer a VPN. Another proxy must pass `/api/event` on as it comes, with no buffering, or the answers arrive late.

`FINN_COMPAT_HOST` opens the listener itself to a network, with no HTTPS: only inside a VPN that encrypts the traffic, never on a public network or a forwarded port.

## Add the server in the app

| Field | Value |
|---|---|
| URL | the `https://` address; on the same machine, `http://127.0.0.1:4096` |
| User | `opencode` |
| Password | the one of `FINN_COMPAT_PASSWORD` |

If the app cannot connect, check that `finn serve` is still running and that its log has the `OpenCode compat` line.

The app lists only the sessions whose folder exists: one whose folder was deleted (a temporary folder, say) is left out, nothing is deleted, and it is listed again if the folder comes back.

## Open a project

The app's folder picker works: it lists the folders of the machine, from the home folder to `/`, finds a folder by name under the project, and a session started in any of them is a Finn session there. Whoever has the password sees the names of the folders and files of the machine (and can read [images](#see-an-image) and files in session folders), except those that a [deny rule](security.md#rules) of `read_file` hides; links are not shown, and what the picker finds by name under a folder leaves out hidden names and folders of dependencies and build output.

You can rename or delete a session in the app and see subagent sessions nested under their parent. The app can show images attached to messages and list files in session folders. To open a file it needs a ticket, valid for five minutes for that path only. Views that try to read without a ticket cannot open the file.

## Answer an approval

When Finn asks, the app shows the whole command, or the file and the change, with these answers:

- **Once**: runs this call.
- **Always**: allows the same call, or for a command the pattern that the app shows, in this session only. No rule is stored. A change under `.git/` or `.finn/` does not offer it.
- **Reject**: the call does not run.

An answer from the terminal, a timeout or a stop also removes the request from the app. The app's own auto-approve setting answers every request for you: leave it off.

## Stop a background command

The app lists the commands that the model left running in the background. Open one to read its output as it grows, or stop it: Finn kills the command with everything it started, and tells the model that it ended. The output stays readable after that.

## See an image

Ask for an image and the app shows it: the model writes it in its answer as a Markdown image, `![shot](docs/shot.png)`, and the app reads the file from the machine (PNG, JPEG, GIF or WebP, up to 20 MB). A session made before Finn had this keeps its old instructions: ask it for a Markdown image. A path in plain code, such as `docs/shot.png`, shows the image only with "Media in the timeline" on in the settings of the app (Experimental). Whoever has the password can read the images of the machine this way, except those that a [deny rule](security.md#rules) of `read_file` hides.

## Archive a session

Archiving a session in the app takes it out of the session lists of the app, on every device, and of Finn's own clients and web page. Nothing is deleted, a running turn goes on, and restoring it from the app brings it back. `finn --session ID` and `/resume ID` open an archived session by its id.

## What does not work yet

- A file picked with `@` is only named in the text, which the model reads with its tools. Attachments other than [images](sessions.md#images) are refused.
- Opening the steps of a subagent directly from the tool call that started it.
- Forking a session from the app.

The routes, events and limits in detail are in [Server API and events](server.md#opencode-app-compatibility).
