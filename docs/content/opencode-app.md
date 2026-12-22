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

**Why `--approvals`?** With it, Finn asks before a risky call, such as `rm`, `sudo` or `git push`. Without it, the model runs every command without asking. See [What asks](security.md#what-asks). To approve every command and edit, see [Ask for more](security.md#ask-for-more).

## Desktop

For the app on the same computer as Finn. No HTTPS is needed, because nothing leaves the machine. Get the app from [opencode.ai](https://opencode.ai/download).

1. If the app opens on **Connect to a server**, go on with step 2. Else open **Settings**, then **Server** (**Servers** when there are several), and choose **Add server**.
2. The app asks for a pairing link. Finn has none: choose **Use password**.
3. Fill in the form:

   | Field | Value |
   |---|---|
   | Server address | `http://127.0.0.1:4096` |
   | Server name, if it asks | any name, such as `Finn` |
   | Password | the one of `FINN_COMPAT_PASSWORD` |

4. Choose **Connect** or **Add server**.

Ignore the hint under the password: `opencode service get password` gives the one of OpenCode's own server. An older app may ask for a user too: it is `opencode`.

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

   On Linux it may need `sudo`.

4. Leave it running. It prints an address such as `https://MACHINE.TAILNET.ts.net`.
5. On the other device, connect Tailscale, and open the OpenCode app or `https://app.opencode.ai` in the browser.
6. Follow the steps of [Desktop](#desktop) with this address as the server address.

### With your own domain

Use this when a domain points to the machine. Caddy gets the certificate by itself:

```sh
caddy reverse-proxy --from finn.example.com --to 127.0.0.1:4096
```

Anyone who can reach the machine can now try passwords, so prefer a VPN.

Another proxy works too. It must pass `/api/event` on with no buffering, or the answers arrive late.

### Inside a VPN, with no HTTPS

`FINN_COMPAT_HOST` makes Finn listen on another address of the machine. Use it only inside a VPN that encrypts the traffic, never on a public network or a forwarded port.

```sh
export FINN_COMPAT_HOST=10.8.0.2    # the address of this machine in the VPN
finn serve --approvals
```

The server address in the app is then `http://10.8.0.2:4096`. This works in the installed app only: a browser refuses plain HTTP from `https://app.opencode.ai`.

## Keep it running

On Linux, systemd can start Finn with your user and restart it when it fails.

1. Make a password in a file that only you can read, and print it. The password is the part after `=`:

   ```sh
   mkdir -p ~/.config/finn ~/.config/systemd/user
   (umask 077; echo "FINN_COMPAT_PASSWORD=$(openssl rand -hex 24)" > ~/.config/finn/app.env)
   cat ~/.config/finn/app.env
   ```

2. Write `~/.config/systemd/user/finn.service`, with two changes for your machine:

   - `ExecStart`: the path that `command -v finn` prints.
   - `PATH`: the folder of `agentica` (`command -v agentica`), and those of the tools that the model should find, such as `%h/.cargo/bin`. Its commands get this `PATH`, not the one of your shell.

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
| restart, after an update of Finn say | `finn stop`, then `systemctl --user restart finn` |

`finn stop` waits for the running turns, up to a minute; `restart` alone cuts them. Stop the server before you update Finn: a newer `finn stop` may have to cut the turns of an older server.

**Do not use `finn restart`.** After it, or a yes to a client that offers to restart the server, another server takes the place of the service. That one has no password, so the app cannot connect, and its approvals may be off.

To keep the approvals on for any server, put `"approvals": true` in [the config file](config.md#the-users-config-file).

A key of a provider that you export in your shell is not there for the service. Log in with `finn login`, or add it to `app.env`.

`tailscale serve` stops with its terminal. For a phone that connects at any time, run it in the background: `tailscale serve --bg 4096`.

## Work in the app

### Open a project

Pick a folder in the app's project picker. It lists the folders of the machine that runs Finn, not those of the phone.

The list shows hidden folders, but no links. The search by name skips hidden folders, and those of dependencies and build output.

### Change the model

The app lists the models of the providers you are logged in to. Log in from the terminal with `finn login` ([Providers](providers.md)).

You can change the model in the middle of a session. When the new model has a smaller context and the history does not fit its limit, Finn [compacts](sessions.md#compaction) the history before the first call.

The compact command of the app folds the history when you ask, while nothing runs.

### Answer an approval

When Finn asks, the app shows the whole command, or the file and the change:

- **Allow once** runs this call.
- **Allow always** allows the same call in this session, until the server restarts. For a command, it allows the pattern that the app shows. No rule is stored.
- **Deny** does not run it.

**Answer within 90 seconds.** After that, Finn refuses the call and the turn goes on without it. The app being open does not stop the clock: only a client of Finn (`finn`, `finn chat` or its web page) open on the session does.

You can answer from the app or the terminal: the first answer counts. An edit of a file under `.git/` or `.finn/` always asks, so it has no **Allow always**.

**Leave "Auto-accept permissions" off**, in the app and in each project. It answers yes to every request for you.

### Answer a question

The model can ask you something in the middle of its work, once you turn it on: put `"questions": true` in [the config file](config.md#the-users-config-file) and restart the server.

The app shows the questions with their options. Pick one, or write your own answer. The turn waits until you do. Closing the questions without an answer stops the turn.

### Stop a turn or a background command

Stopping a turn in the app stops the model. Closing the app does not: the turn goes on.

A turn that you sent from `finn` goes on too when you quit `finn`. Its subagents do not: they stop after 30 seconds, also with the app open. `FINN_DISCONNECT_GRACE_MS=0` for the server turns that off.

The app also lists the commands that the model left running. Open one to read its output as it grows, or stop it. Finn then ends the command with everything it started, and tells the model.

### Images

- **Send one.** Attach it to the message, with a [model that takes images](sessions.md#images).
- **See one.** Ask for it, and the model puts it in its answer. PNG, JPEG, GIF and WebP work, up to 20 MB.

When the model writes only the path of an image, turn on "Media in the timeline" in **Settings**, **Experimental**. Or ask for a Markdown image.

### Rename, archive and delete

You can do the three from the app. An archived session leaves the lists of the app, on every device, and those of Finn's own clients and the web page.

Archiving deletes nothing, and you can restore the session from the app. To open it by its id, use `finn --session ID` or `/resume ID`.

Deleting stops the turn and removes the session. Archive it if you may want it back.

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
| The app stopped connecting after an update | A server that is not the service runs: `finn stop`, then `systemctl --user restart finn`. |
| The server does not start: a Finn server already runs | Run `finn stop` first. |
| The server does not start: the port is taken | Another program, perhaps OpenCode's own server, has port 4096. Stop it, or set `FINN_COMPAT_PORT` to another port (in `app.env` for the service). Use that port in the address, or in `tailscale serve`. |
| Answers arrive late or all at once | The proxy holds them back: turn off its buffering for `/api/event`. |
| A request went away before I answered | It waited 90 seconds, and Finn refused the call. Ask the model to try again. |
| A command is not found, but it works in my terminal | The service has a `PATH` of its own: add the folder there ([Keep it running](#keep-it-running)). |
| A model is missing | Log in to its provider with `finn login`. |
| A session is missing | It may be archived, or its folder was deleted. It comes back with the folder. |

## What does not work yet

- Attachments other than images.
- Sending the content of a file picked with `@`: only its name goes, and the model reads the file with its tools.
- Opening a file in some views of the app.
- Opening the steps of a subagent from the call that started it. Open its session under its parent instead.
- Forking a session.
- The context size in the app's list of models, which says 200,000 for every model. The session's context view has the right one.

The routes and events behind the app are in [OpenCode API](opencode-api.md).
