---
title: Approvals and security
description: What Finn's model may do on your machine, the deny and allow rules, the approvals, and how to run Finn in a sandbox.
weight: 90
---

# Approvals and security

Finn's model runs commands and edits files as you. Know what it can reach before you point it at a folder.

## The default: no approvals

The approvals are off by default. The model runs any command and edits any file that no deny rule refuses, without asking. Its file tools reach any path you can, like `bash` ([Tools](tools.md#the-session-folder) says how to keep them in the session folder).

So run Finn where a mistake costs little:

- in a container or a VM with only the project mounted;
- as a user that owns only the project;
- with the approvals on, and read each call that asks before you allow it.

Every folder is trusted by default as well: a session loads its repository's own rules, skills, commands, profiles and MCP servers, which start programs. Its `allow` rules let calls run without asking (they never lift your deny rules), and its profiles may replace `plan` and `build`. Set `require_trust` to load them only from the folders you list ([Trusted folders](config.md#trusted-folders)).

## Turn the approvals on

Any of these:

- `finn serve --approvals`, or `FINN_APPROVALS=1` in the server's environment;
- `"approvals": true` in `~/.config/finn/config.json`.

`FINN_APPROVALS=0` keeps them off over the file. A project's `.finn/config.json` cannot change them.

With no rules of yours, they ask only for the risky calls ([What asks](#what-asks)). To be asked for every command and edit, see [Ask for more](#ask-for-more).

## What asks

With the approvals on and no rules of yours, a call waits for your answer when it is one of these, unless a rule or an earlier answer allows it:

- `web_fetch`, the MCP tools, and the tools of an [extension](extensions.md) that has `asks: true`;
- a `bash` command `rm`, `sudo` or `git push`, in any command of the line (`ls; rm x`), and a `bash` line that tree-sitter-bash cannot read clearly;
- a path outside the session folder: any path of a file tool, and for `bash` only the paths that the programs of [How rules check bash](#how-rules-check-bash) name (`cat /etc/hosts` asks, but `ls /etc` and `echo x > /etc/foo` run);
- a read of a `.env` file;
- a change under `.git/` or `.finn/`: with a file tool always, and with `bash` when the text of a command names `.git/` or `.finn/` (`echo x > .git/hooks/h`, `cp x .git/hooks/h`, `sed -i s/a/b/ .finn/config.json`; so `cat .git/HEAD` asks too, and `git status` does not). A redirect of a group (`{ echo x; } > .git/f`) and a command after `cd .git` name no such path, and run.

The other calls of `write_file`, `edit_file`, `apply_patch` and `bash` run without asking: `ls`, `git status`, `npm test`, `echo hi > f` and an edit in the folder, also a patch that deletes a file. These are the defaults, the rules of [Ask for more](#ask-for-more) turned around: `allow bash(*)`, `allow write_file`, `allow edit_file` and `allow apply_patch`, then `ask external_directory(*)`, `ask bash(*.finn/*)`, `allow bash(*.finn/worktrees/*)` (the folders of the subagents' worktrees), `ask bash(*.git/*)`, `ask bash(rm *)`, `ask bash(sudo *)` and `ask bash(git push *)`. They are a convenience, not a wall: a command can do the same thing written another way ([What rules cannot do](#what-rules-cannot-do)).

`read_file`, `glob`, `grep`, `todo_write`, `activate_skill`, `question` and `run_script` never ask for approval, except for a path outside the session folder: a file tool that reaches there asks like `bash` does, with the approvals on and no rule for the folder: an allow rule of `external_directory(FOLDER/*)` covers the folder, and a deny rule refuses it. The folders of the skills the session can load are read without asking, and never written. The calls that a `run_script` script makes are checked one by one, as direct calls.

A read of a `.env` or `.env.*` file asks, but not `.env.example`, with the `read_file` tool or, best effort, with `cat .env` and the like; an `allow read_file(*)` rule turns that off.

When no client is attached for 90 seconds, a call that waits is denied. `finn -p` denies such calls unless you add `--yolo`, which allows the calls of its own turns: with the defaults it runs `ls` and edits files, and denies `rm` and a path outside the folder, as the rules say.

`web_fetch` can send data out: its URL, headers and body go to any public host that the model names. With the approvals off it runs without asking. Only an approval or a sandbox of the operating system (planned, [#213](https://github.com/agentica-lang/agc-agent/issues/213)) keeps your data in.

What it fetches is untrusted. A page may hold instructions aimed at the model (prompt injection), also in text that you do not see: Finn drops only what is hidden with `hidden`, `aria-hidden`, `display:none` or `visibility:hidden`.

With the approvals on:

- The prompt shows the method, the URL, the headers and the body.
- An answer for the session covers that call only. Allowing a GET never allows a later POST.
- A rule matches the URL whatever the method: `deny web_fetch(https://evil.example/*)` denies a POST too, and `allow web_fetch(https://docs.example.com/*)` allows every kind of call to that host.
- A rule sees the URL with the scheme and host in lower case, no trailing dot and no default port.

`web_fetch` reaches public addresses only, whatever the approvals say: it refuses a private, loopback, link-local or reserved address (a metadata endpoint such as 169.254.169.254 included), an IP written in any short or numeric form, `localhost`, user info and control characters in the URL, and it connects to the address it checked, so a DNS answer that changes cannot lead elsewhere ([how](tools.md#web_fetch)). When a name resolves to public and private addresses at once, Finn connects to the public ones only and never dials the private one. There is no setting that allows a private address.

## Ask for more

The defaults let the usual work run. To be asked for a call that they allow, add an `ask` rule to `~/.config/finn/config.json` and restart the server: your rules come after the defaults, so they win. This brings back the behaviour of the earlier versions, where every command and every edit asked:

```json
{
  "approvals": true,
  "permission": [
    "ask bash(*)",
    "ask write_file",
    "ask edit_file",
    "ask apply_patch"
  ]
}
```

The defaults allow what no rule of yours mentions, so if your rules only allow some commands (`"allow bash(git *)"`), put `"ask bash(*)"` first, and the same `ask` lines for the edits and in a project's `.finn/config.json`, or the rest runs. Or ask only for some commands: `"ask bash(npm publish *)"`, `"ask bash(git commit *)"`. A rule that comes after an `ask` can allow a part of it again (`"ask bash(*)", "allow bash(git status *)"`). The defaults are a convenience, not a wall: a command can do the same thing written another way ([What rules cannot do](#what-rules-cannot-do)).

## Answer

Both clients show the call: the tool, its path or command, and what it would write.

- `finn`: Ctrl+Y allows and Ctrl+N denies from the prompt. Tab moves to the approval panel, where `y` allows, `n` denies and `a` allows the same call for the rest of the session; Tab or Esc goes back to the prompt.
- `finn chat`: type `y`, `n` or `a` and Enter.

The [HTTP API](server.md#routes) takes two more answers:

- `allow_prefix` ("always") allows each command of the line by its name and ` *` (`ls *`), when the program is `echo`, `ls`, `pwd`, `sleep`, `which` or `df`. The request shows what it allows. In these cases it allows only the same command again:
  - any other program;
  - an assignment before the name (`FOO=1 rm x`), or a word with `$` or a substitution (`ls $(pwd)`);
  - a line with `>` or `<` anywhere (`echo hi > f`);
  - a line that tree-sitter-bash cannot read clearly.
- `allow_tool` allows every call of the tool.

The accept-edits mode (`PATCH /v1/sessions/ID` with `{"accept_edits": true}`) runs the calls of `write_file`, `edit_file` and `apply_patch` without asking, for paths in the session folder; a path outside it still asks.

Answers and the accept-edits mode last until the server restarts.

**Subagents.** A child's call asks on the stream of its parent, with the child's id, and is answered there. The session allows of the parent count for the child, but the accept-edits mode does not.

**`.git/` and `.finn/`.** With the approvals on, a change there by a file tool always asks, whatever a rule, an answer or accept-edits allows. Git's config and hooks run programs, and `.finn/` holds the rules, skills, profiles and commands of the project. A deny rule refuses it instead. For `bash` it is only a default `ask` on the text of the command, which a later `allow` rule of yours lifts. With the approvals off, the change runs.

## Rules

Finn's rules are [OpenCode's](https://opencode.ai/docs/permissions/), with Finn's tool names. A rule is `ACTION TOOL(PATTERN)`: the action `allow`, `ask` or `deny`, and `TOOL` alone means `TOOL(*)`. In the pattern and the tool, `*` matches any text and `?` one character; a pattern that ends in ` *` also matches without it, so `git *` matches `git`. `~` or `$HOME` at the start of a pattern is your home folder. For the file tools the pattern matches the path, for `bash` each command, for `web_fetch` the URL, and for an MCP tool its JSON input.

A rule matches the real path of a file, links followed. `~` or `$HOME` at the start of a pattern is the home folder.

A pattern with an absolute path also matches the files inside the session folder, which the tools name relative to it: `deny write_file(/*)` denies the writes there too. A `bash` or MCP rule never does this.

**Finn's own files.** By default no tool reads or writes `auth.json`, `server.json`, `config.json` and `chatgpt.json` in the config, state and data folders of Finn, nor the file of `FINN_CONFIG`. They hold your keys and tokens. This holds for any session folder: a session in `~/.config` is denied `finn/auth.json` too.

An `allow` rule in your config file comes later, so it lets one through, and `allow read_file(*)` lifts them all.

An [extension](extensions.md#prompts-and-events) that changes a call (`Core.Event.ToolBefore`) does so before the rules check it: the rules and the approval see the input that will run, and the call's result in the session file starts with the input that ran.

**The last rule that matches wins**, so put the broad rules first:

```json
{
  "permission": [
    "ask bash(*)",
    "allow bash(git *)",
    "allow bash(npm test *)",
    "deny bash(git push *)",
    "deny read_file(*.pem)",
    "allow mcp__fs__read_file(*)"
  ]
}
```

- Before your rules come the defaults of [What asks](#what-asks), and the project's rules come before those (below). The defaults, in order: `allow bash(*)`, `allow write_file`, `allow edit_file` and `allow apply_patch`, before the project's rules; then `ask read_file(*.env)`, `ask read_file(*.env.*)`, `allow read_file(*.env.example)`, `ask external_directory(*)`, `ask bash(*.finn/*)`, `allow bash(*.finn/worktrees/*)` (the folders of the subagents' worktrees), `ask bash(*.git/*)`, `ask bash(rm *)`, `ask bash(sudo *)` and `ask bash(git push *)`.
- When no rule matches, the tool's default holds: with the approvals on, `web_fetch`, the MCP tools and the tools of an extension with `asks: true` ask, and the others run.
- **Deny rules count with the approvals on or off**, and no answer or mode allows what a rule denies. `ask` and `allow` rules count with the approvals on.
- With the approvals off, a call that would ask runs, an unclear `bash` line too: only the deny rules count.
- The rules come from your config file and from the project's `.finn/config.json` ([Configuration](config.md)). The project's `deny` rules always count, after yours; its `allow` and `ask` rules count only under a [trusted folder](config.md#trusted-folders) (by default every folder), after the defaults that allow `bash` and the file tools, so its `ask bash(npm publish *)` asks, and before the other defaults, Finn's denies of its key files and your rules, so its `allow bash(rm *)` never wins over the default `ask`.
- A deny rule of `read_file` also denies `edit_file`, and hides the file from `glob`, `grep` and the `@` completion of `finn`. The rules of `read_file` also check, best effort, the files that `cat`, `head`, `tail`, `grep`, `wc`, `diff` and `cp` name in a `bash` command ([how](#how-rules-check-bash)). The rules of `edit_file` and `write_file` cover the file tools only.
- An old config with `"allow"` or `"deny"` stops the start, and the message lists its rules as `"allow X"` and `"deny X"` for `permission`.
- A rule with a space in its tool (`allow bash (git *)`) or a pattern over 256 characters is refused.

### How rules check bash

Finn reads a `bash` command with [tree-sitter-bash](https://github.com/tree-sitter/tree-sitter-bash) and checks each command of the line by its text: the parts of `;`, `&&`, `||`, `|`, a line end, `( )` and `$( )`. `deny bash(rm *)` refuses `ls && rm x` and `echo $(rm x)`. If any command is denied the call is denied, else if any asks the call asks. A rule matches the command's text as written, so `deny bash(rm *)` does not match `FOO=1 rm x` or `>log rm x`.

A command of `cd`, `rm`, `cp`, `mv`, `mkdir`, `touch`, `chmod`, `chown`, `cat`, `head`, `tail`, `grep`, `wc`, `diff` or `du` with a path outside the session folder also checks `external_directory(FOLDER/*)`, which asks by default (the default `ask external_directory(*)`): an allow rule of `external_directory(FOLDER/*)` covers a folder. A `cd` is checked only by its folder. As in OpenCode, such folders ask by default; with the approvals off they run. The `external_directory` rules govern the file tools too (see [What asks](#what-asks)). A path with `$` or a backtick is not followed, and a `cd` does not move the paths of the commands after it.

The files that `cat`, `head`, `tail`, `grep`, `wc`, `diff` and `cp` read also check `read_file(FILE)`: `cat .env` asks like the `read_file` tool, and `deny read_file(*.env)` denies it. Options and numbers are not files, nor the first word of `grep` (its pattern) unless `-e`, `-f` or `--` is there, nor the last argument of `cp` unless `-t` is there. This is best effort: a glob (`cat .en*`), `$`, `--opt=FILE`, a link, a folder read whole (`grep -r x .`) and other programs (`sed`, `awk`) are not seen. Under `ask *` a read such as `cat README.md` asks, since `read_file(*)` asks. "Always" on these programs allows the same command only.

A line that tree-sitter-bash cannot read, or one it is known to misread (such as nested backticks), asks even when an allow rule matches; a deny rule that matches the line or one of its commands still denies it. Where the parser is missing, every line is unclear: a clone with no C compiler, or a target that has no prebuilt library (a fetched `bash` has one for linux x86_64 and arm64, macos x86_64 and arm64, and windows x86_64).

A `!` command in the clients follows the same rules as a call of `bash`; it never asks, since you typed it.

## Credentials

Keys are stored in `auth.json` and the ChatGPT tokens in `chatgpt.json` in the state folder, each with mode 0600. Finn does not read either file when others may read it or another user owns it, nor `chatgpt.json` when it is a link, and the server says why. Keys and tokens never go to the log, the events, the session files or an error message. The worker of [code mode](tools.md#code-mode) runs with an empty environment, so it never sees them.

## What rules cannot do

Rules are a convenience, not a sandbox. Under the default `allow bash(*)`, nothing stops a command from reading or writing any file that you can. Until the OS sandbox ([#213](https://github.com/agentica-lang/agc-agent/issues/213)) lands, run Finn in a sandbox or a container to keep the model in.

**File rules see little of bash.** They see only the files that a few programs name: `read_file(.env)` stops `cat .env`, but not `sed -n p .env` or `cat .en*`.

**A bash rule matches text.** A deny rule for `rm` does not see `sudo rm x`, `/bin/rm x`, `"rm" x` or `sh -c 'rm x'`. And `allow bash(git *)` allows `git -c core.fsmonitor=./x.sh status`, which runs `x.sh`.

**A worktree is no sandbox.** The [worktree](tools.md#sub-agents) of a subagent isolates the Git changes. Its commands run as your user and reach what you reach. To start one safely, Finn:

- uses only a repository that your [trusted folders](config.md#trusted-folders) cover (by default every folder);
- runs Git with no shell, without your global and system configuration, hooks or filesystem monitor;
- starts none in a repository with a checkout filter that runs a program, or whose Git configuration it cannot inspect.

Beyond that, a checkout trusts the content of the repository.
