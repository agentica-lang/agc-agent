---
name: writing-docs
description: Write or edit the user guide of Finn (docs/content) and the README so that a person can scan and follow them, with short paragraphs, one idea each, steps, tables and examples. Use when a change adds or updates a page of docs/content, when a page has walls of text, or when asked to make the docs clearer. Not for the CHANGELOG, code comments, AGENTS.md or PR descriptions.
---

# Writing docs for people

The reader is a person with a task and little time. They scan the headings, stop at the one they need, copy a command and leave. A paragraph that holds every fact is correct and useless to them.

## Before you write

1. Name the reader and the task: "someone who wants Finn on their phone", not "the compat listener".
2. Choose the page by that task. Using Finn and building on Finn are different readers: a guide page never carries routes, status codes or limits of the API, it links to the page that does.
3. Check each command, label and default against the code or the running program. Labels of another app come from its source or its screen, with the version you checked.

## Shape of a page

- Open with one or two sentences: what it is and when you want it.
- Then the shortest path that works, as numbered steps. Options, exceptions and details come after it.
- A heading for each thing a reader would look for, in their words: "Stop a background command", not "Shell routes". Split a section that passes about 200 words with `###`.
- Two situations with different steps (this machine and a phone, Linux and macOS) get a section each. Do not merge them with "if" and "except".
- End a guide with "Problems" when things go wrong in known ways: what they see, then what to do.

## Shape of the text

- One idea per paragraph, up to 3 sentences and about 60 words. Never over 120: `make check` fails.
- One fact per sentence. When a sentence needs a second comma pair, a semicolon or brackets inside brackets, make it two.
- Say what the reader does or sees first, then the reason if it helps. Leave out how it works inside.
- Three or more parallel facts are a list. Facts with the same fields (option, default, meaning) are a table with short cells.
- A list item starts with its key word in bold when the list is for looking things up.
- A warning is a short paragraph of its own, next to the step it is about.
- Commands go in a code block, each block something that can be pasted as it is. Show one real example before you describe the general form.

In the source, a paragraph or list item is one line (`AGENTS.md`), so a wall of text looks small in a diff. Judge it on the built page.

## Example

Before:

> The listener stays on `127.0.0.1`, port 4096 (`FINN_COMPAT_PORT` picks another), exists only when `FINN_COMPAT_PASSWORD` is set, and if the port is taken the server does not start at all, so stop the program that has it or pick another port.

After:

> The app connects to port 4096 of this machine.
>
> | Variable | Default | What |
> |---|---|---|
> | `FINN_COMPAT_PASSWORD` | none | turns the listener on |
> | `FINN_COMPAT_PORT` | `4096` | its port |
>
> **The server does not start?** Another program has the port. Stop it, or set `FINN_COMPAT_PORT`.

## Splitting a wall of text

1. List its facts, one per line, before you change anything.
2. Give each fact a place: a step, a row, a list item, another page. Drop only what is wrong, repeated, or of no use to any reader, and say in the PR what you dropped.
3. Write it again under headings, then check your list against the result.
4. Keep the headings that other pages link to, or change the links: `rg 'page.md#' docs README.md`.

## Check

- `make docs` builds with no warning, and `make docs-serve` shows the page: look at it, also at the width of a phone.
- Read only the headings and the first sentence of each paragraph. If the task is not clear from them, the order is wrong.
