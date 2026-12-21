---
title: OpenCode app
description: Use Finn from the OpenCode app on your computer or your phone. How to start the server, connect each device, work in the app, and fix what goes wrong.
weight: 45
---

# OpenCode app

The [OpenCode](https://opencode.ai) app can use Finn as its server, so you get a graphical client on your computer and on your phone. Finn runs on your machine, and the app shows and controls its sessions.

A session is the same one everywhere: start it in the terminal, follow it on the phone, and go on in the terminal.

| You want | Read |
|---|---|
| the app on the computer that runs Finn | [Start the server](#start-the-server), then [Desktop](#desktop) |
| the app on your phone or another computer | the same, then [Phone](#phone-or-another-computer) |
| Finn ready at every start of the computer | [Keep it running](#keep-it-running) |

The names of buttons and settings are those of OpenCode 2.5.1.

## Start the server

The app needs a password. Finn listens for the app only when `FINN_COMPAT_PASSWORD` is set.

1. Stop the server that runs now, since it does not listen for the app:

   ```sh
   finn stop
   ```

2. Type a password. This way it does not stay in the history of the shell (bash and zsh):

   ```sh
   printf 'Password: '; read -rs FINN_COMPAT_PASSWORD; echo; export FINN_COMPAT_PASSWORD
   ```

3. Start the server with approvals on:

   ```sh
   finn serve --approvals
   ```

The log says `OpenCode compat http://127.0.0.1:4096 (user opencode)` when it is ready. The server runs until you press Ctrl+C in that terminal.

**Use a long password.** Whoever has it can run commands on your machine through Finn.

**Why `--approvals`?** With it, Finn asks before a risky call, such as `rm`, `sudo` or `git push`. Without it, the model runs every command without asking. See [What asks](security.md#what-asks).

## Desktop

For the app on the same computer as Finn. No HTTPS is needed, because nothing leaves the machine.

1. In the app, open **Settings**, then **Servers**, and add a server.
2. If it asks for a pairing link, choose **Use password**. Finn has no pairing links.
3. Fill in the form:

   | Field | Value |
   |---|---|
   | Server address | `http://127.0.0.1:4096` |
   | Server name | any name, such as `Finn` |
   | Password | the one you typed in the terminal |

An older app may ask for a user too: it is `opencode`.

The app may run a server of its own. That one is not Finn: pick the server you added.

## Phone or another computer

Finn listens only on its own machine and speaks plain HTTP. For another device, put a program in front of it that adds HTTPS. Otherwise your password travels in the clear.

### With Tailscale

The simplest way, for your own devices only. Nothing is open to the internet.

1. Install Tailscale on both devices, with the same account.
2. Turn on HTTPS certificates for your tailnet, in the admin page of Tailscale.
3. On the computer with Finn, run:

   ```sh
   tailscale serve 4096
   ```

4. It prints an address such as `https://MACHINE.TAILNET.ts.net`. Add it in the app as in [Desktop](#desktop), with this address as the server address.

### With your own domain

Use this when a domain points to the machine. Caddy gets the certificate by itself:

```sh
caddy reverse-proxy --from finn.example.com --to 127.0.0.1:4096
```

Anyone who can reach the machine can now try passwords, so prefer a VPN.

Another proxy works too. It must pass `/api/event` on with no buffering, or the answers arrive late.

### Inside a VPN, with no HTTPS

`FINN_COMPAT_HOST` makes Finn listen on a network address. Use it only inside a VPN that encrypts the traffic, never on a public network or a forwarded port.

## Keep it running

On Linux, systemd can start Finn with your user and restart it when it fails.

1. Make a password in a file that only you can read, and print it to type it in the app:

   ```sh
   mkdir -p ~/.config/finn
   (umask 077; echo "FINN_COMPAT_PASSWORD=$(openssl rand -hex 24)" > ~/.config/finn/app.env)
   cat ~/.config/finn/app.env
   ```

2. Write `~/.config/systemd/user/finn.service`. `PATH` must have the folders of `finn` and `agentica`:

   ```ini
   [Unit]
   Description=Finn server for the OpenCode app

   [Service]
   Environment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin
   EnvironmentFile=%h/.config/finn/app.env
   ExecStart=%h/.local/bin/finn serve --approvals
   Restart=on-failure
   RestartSec=5

   [Install]
   WantedBy=default.target
   ```

3. Stop the server that runs now, and start the service:

   ```sh
   finn stop
   systemctl --user daemon-reload
   systemctl --user enable --now finn
   ```

The service runs while you are logged in. To start it with the computer, run `loginctl enable-linger`.

| To | Run |
|---|---|
| see the log | `journalctl --user -u finn` |
| restart, after an update of Finn say | `systemctl --user restart finn` |

A key of a provider that you export in your shell is not there for the service. Log in with `finn login`, or add it to `app.env`.

## Work in the app

### Open a project

Pick a folder in the app's project picker. It lists the folders of the machine that runs Finn, not those of the phone.

Finding a folder by name leaves out hidden folders, and those of dependencies and build output.

### Change the model

The app lists the models of the providers you are logged in to. Log in from the terminal with `finn login` ([Providers](providers.md)).

You can change the model in the middle of a session. When the new model has a smaller context and the history does not fit its limit, Finn [compacts](sessions.md#compaction) the history before the first call.

The compact command of the app folds the history when you ask, while nothing runs.

### Answer an approval

When Finn asks, the app shows the whole command, or the file and the change:

- **Once** runs this call.
- **Always** allows the same call for the rest of this session. For a command, it allows the pattern that the app shows. No rule is stored.
- **Reject** does not run it.

You can answer from the app or the terminal: the first answer counts. A change under `.git/` or `.finn/` always asks, so it has no **Always**.

**Leave the app's auto-approve setting off.** It answers yes to every request for you.

### Stop a turn or a background command

Stopping a turn in the app stops the model. Closing the app does not: the turn goes on.

The app also lists the commands that the model left running. Open one to read its output as it grows, or stop it. Finn then ends the command with everything it started, and tells the model.

### Images

- **Send one.** Attach it to the message, with a [model that takes images](sessions.md#images).
- **See one.** Ask for it, and the model puts it in its answer. PNG, JPEG, GIF and WebP work, up to 20 MB.

When the model writes only the path of an image, turn on "Media in the timeline" in **Settings**, **Experimental**. Or ask for a Markdown image.

### Rename, archive and delete

You can do the three from the app. An archived session leaves the lists of the app, on every device, and those of Finn's own clients.

Archiving deletes nothing, and you can restore the session from the app. To open it by its id, use `finn --session ID` or `/resume ID`.

## What someone with the password can see

Besides running commands, whoever has the password can:

- see the names of the files and folders of the machine;
- read the images of the machine, and the files in session folders.

A [deny rule](security.md#rules) of `read_file` hides a path from both.

## Problems

| What you see | What to do |
|---|---|
| The app cannot connect | Check that the server runs and that its log has the `OpenCode compat` line. Without it, `FINN_COMPAT_PASSWORD` was not set. |
| It connects on the computer, not on the phone | Use the `https://` address, and check that the phone is on the VPN. |
| The server does not start | Another program, perhaps OpenCode's own server, has port 4096. Stop it, or set `FINN_COMPAT_PORT` to another port and use it in the address. |
| Answers arrive late or all at once | The proxy holds them back: turn off its buffering for `/api/event`. |
| A model is missing | Log in to its provider with `finn login`. |
| A session is missing | It may be archived, or its folder was deleted. It comes back with the folder. |

## What does not work yet

- Attachments other than images.
- A file picked with `@` goes as its name only, which the model then reads with its tools.
- Opening the steps of a subagent from the call that started it. Open its session under its parent instead.
- Forking a session.
- The context size in the app's list of models: it says 200,000 for every model. The one in the session's context view is right.

The routes and events behind the app are in [Server API and events](server.md#opencode-app-compatibility).
