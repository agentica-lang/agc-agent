AGENTICA ?= agentica
# A path is made absolute: the recipes run it from the package folders.
override AGENTICA := $(if $(findstring /,$(AGENTICA)),$(abspath $(AGENTICA)),$(AGENTICA))
# The tests of the clients start the client with the same binary.
export AGENTICA

# The members of the workspace (agentica.toml): one folder per package, each with its own agentica.toml.
PACKAGES = sse llm protocol monty bash client core cli tui_client examples/extension
# How many files, packages or checks run at once.
JOBS ?= 4
# `make unit SHARD=1/3` runs the first of three parts of the test files of each package.
SHARD ?=
# Flags of the test command of `unit`, such as `--timing`.
TEST_FLAGS ?=
# Packages that never depend on the server or a client, so they can move to a repo of their own.
LEAVES = llm sse protocol monty bash
SERVER_AND_CLIENTS = core|client|cli|tui_client|web_client
# A client, and `client` (the code every client shares), reach the server only through the protocol: they never
# depend on these (or on another client).
NOT_FOR_CLIENTS = core|llm|mcp|monty|cli|tui_client|web_client

# A fake key in the environment of every recipe: the bash test of core checks that the tool does not pass it on.
export AGC_TEST_SECRET = sk-test-secret-must-not-reach-bash

# The id of this test run, in the environment of every program the tests start (and the servers those start), so
# `leftovers` finds a server that a test left running. The make that `unit` starts per package inherits it.
ifndef FINN_TEST_RUN
FINN_TEST_RUN := $(shell od -An -N8 -tx8 /dev/urandom | tr -d ' \n')
endif
export FINN_TEST_RUN

# $(call none,DESCRIPTION,RG ARGS): fails when rg finds a match or cannot search (rg: 0 found, 1 none, 2 error).
none = rg -n $(2); case $$? in 1) ;; 0) echo "coupling: $(1)" >&2; exit 1 ;; *) exit 2 ;; esac

# $(call core_imports,FOLDER,ALLOWED): the rg arguments that find an import of core/src/FOLDER from another core folder
# than those of ALLOWED (a|b), or with a `..` after its first folder; `core/src/log.agc` (the server log) and
# `core/src/xdg.agc` (the user's config folder) are allowed everywhere. Needs rg with PCRE2; without it rg fails,
# and so does the rule.
core_imports = -P -g 'core/src/$(1)/**' '^import \w+ from "\.\./((?!($(2))/|(log|xdg)")|[^"]*/\.\.(/|"))' .

# The llama-server of `smoke-llama`, fetched by scripts/ into .tools/ (gitignored). LLAMA_URL uses a running one.
LLAMA_SERVER ?= $(CURDIR)/.tools/llama.cpp/llama-server
LLAMA_MODEL ?= $(CURDIR)/.tools/models/qwen2.5-0.5b-instruct-q4_k_m.gguf
# The model of `live-fireworks`.
FIREWORKS_MODEL ?= accounts/fireworks/models/deepseek-v4p1-flash-1017

# $(call tests,PACKAGE,FOLDER[,JOBS[,FLAGS]]): runs the .agc tests of FOLDER, JOBS files at a time (one for the tests
# that share a real server or cost money), with FLAGS for the test command; a run that passes no test fails, so tests
# that are no longer found never pass in silence.
tests = out=$$(cd $(1) && $(AGENTICA) test $(4) --jobs $(or $(3),$(JOBS)) $(2)); status=$$?; echo "$$out"; [ $$status -eq 0 ] || exit 1; \
  echo "$$out" | tail -n 1 | grep -Eq '^[1-9][0-9]* passed' || { echo "no test passed in $(1)/$(2)" >&2; exit 1; }

# What `unit` tests of a package, from its folder: with SHARD=K/N every N-th test file, so no new file is left out.
TEST_FILES = $(if $(SHARD),$$(find tests -name '*_test.agc' | sort | awk -v k=$(word 1,$(subst /, ,$(SHARD))) -v n=$(word 2,$(subst /, ,$(SHARD))) 'NR % n == k % n'),tests)

.PHONY: install check coupling fmt-check dry grammar native-source native-gen native-header native-check native-lib prebuilt-e2e prebuilt-e2e-run check-library-test unit unit-package leftovers smoke pty peer test smoke-llama smoke-monty live-fireworks smoke-anthropic live-anthropic-core smoke-opencode

# The packages from outside this repository go into each package's deps/ (gitignored).
install: native-source
	cd llm && $(AGENTICA) install
	cd core && $(AGENTICA) install
	cd tui_client && $(AGENTICA) install
	cd examples/extension && $(AGENTICA) install

# Each file of a package is checked by itself (that is what `check .` does, one after the other), JOBS at a time.
check: coupling dry install
	for pkg in $(PACKAGES); do \
	  (cd $$pkg && find . -name '*.agc' -not -path './deps/*' -not -path './_build/*' | sort \
	    | xargs -P $(JOBS) -n 2 $(AGENTICA) check) || exit 1; \
	done

coupling:
	@$(call none,$(LEAVES) depend on the server or a client,$(foreach p,$(LEAVES),-g '$(p)/**') \
	  -e 'subdir *= *"($(SERVER_AND_CLIENTS))"' -e '"pkg/($(SERVER_AND_CLIENTS))/' .)
	@$(call none,a client depends on the server or the llm or another client,-g 'client/**' -g 'cli/**' -g 'tui_client/**' \
	  -e 'subdir *= *"($(NOT_FOR_CLIENTS))"' -e '"pkg/($(NOT_FOR_CLIENTS))/' .)
	@$(call none,a dependency on this repository whose tag is not finn-<ts> (there are no member tags),-P -g '**/agentica.toml' \
	  '^[^#\n]*\{(?=[^}]*agentica-lang/agc-agent")(?=[^}]*\bsubdir\b)(?![^}]*\btag *= *"finn-[0-9]+")[^}]*\}' .)
	@pins=$$(rg -o --no-filename -g '**/agentica.toml' 'tag *= *"finn-[0-9]+"' . | sort -u | wc -l); \
	  [ "$$pins" -le 1 ] || { echo "coupling: the packages pin $$pins different finn tags (one tag for all)" >&2; exit 1; }
	@sh scripts/check-docs.sh
	@$(call none,a package imports another package's src/ (use its public module),-g '*.agc' 'pkg/[a-z0-9_-]+/src/' .)
	@$(call none,core/src/tools imports another core folder,$(call core_imports,tools,tools))
	@$(call none,core/src/approval imports a core folder but tools,$(call core_imports,approval,tools))
	@$(call none,core/src/ext imports a core folder but tools,$(call core_imports,ext,tools))
	@$(call none,core/src/providers imports another core folder,$(call core_imports,providers,providers))
	@$(call none,core/src/agent imports a core folder but tools approval and providers,$(call core_imports,agent,tools|approval|providers))
	@$(call none,core/src/session imports http,$(call core_imports,session,agent|tools|ext|approval|config|providers))
	@$(call none,a session file outside the actor imports one of its parts,-g 'core/src/session/**' \
	  $(foreach f,actor turn stream branch questions state,-g '!core/src/session/$(f).agc') '^import \w+ from "(turn|stream|branch|questions|state)"' .)
	@$(call none,a session file but storage.agc reaches the session files (prompt.agc and folder.agc read the session's working folder),-g 'core/src/session/**' \
	  $(foreach f,storage prompt folder,-g '!core/src/session/$(f).agc') '\b(File|Dir)\.|Path\.(remove|rename)\b' .)
	@$(call none,core/src/config imports a core folder but tools approval and providers,$(call core_imports,config,tools|approval|providers))
	@$(call none,core/src/http imports a core folder but session config and providers,$(call core_imports,http,session|config|providers))
	@$(call none,core/src/http imports a file of session but session.agc,-g 'core/src/http/**' '^import \w+ from "\.\./session/(?!session")' -P .)

# The header of bash's native module, made by native-gen from the extern block (bash/src/tree.agc); native-check fails
# when the committed one is stale. The clone is made again when it is not NATIVE_GEN_COMMIT or has no cli.agc (a clone
# that stopped midway).
NATIVE_GEN = .tools/native-gen-0.4.0
NATIVE_GEN_COMMIT = 42a1fd2b39a08bc1524aa9c5a2d2525f0f29aba0
native-gen:
	@if [ ! -f '$(NATIVE_GEN)/native-gen/cli.agc' ] || \
	  [ "$$(git -C '$(NATIVE_GEN)' rev-parse HEAD 2>/dev/null)" != $(NATIVE_GEN_COMMIT) ]; then \
	  rm -rf '$(NATIVE_GEN)' && \
	  git clone -q --depth 1 --branch native-gen-0.4.0 https://github.com/agentica-lang/packages '$(NATIVE_GEN)' && \
	  [ "$$(git -C '$(NATIVE_GEN)' rev-parse HEAD)" = $(NATIVE_GEN_COMMIT) ] || \
	  { echo 'native-gen: the tag native-gen-0.4.0 is not $(NATIVE_GEN_COMMIT)' >&2; exit 1; }; \
	fi
native-header: native-gen
	cd bash && $(AGENTICA) ../$(NATIVE_GEN)/native-gen/cli.agc src/tree.agc --output native/bash_native.h
native-check: native-gen native-source
	cd bash && $(AGENTICA) ../$(NATIVE_GEN)/native-gen/cli.agc src/tree.agc --output native/bash_native.h --check
	@diff -r -x LICENSE -x parser.c -x grammar.json -x node-types.json bash/native/grammar $(TREE_SITTER_BASH)/src || \
	  { echo 'native-check: bash/native/grammar is not src/ of $(TREE_SITTER_BASH) (but its LICENSE and the stub parser.c)' >&2; exit 1; }

# tree-sitter-bash's parser (9.5 MB), which bash/native/grammar/parser.c includes, is in the submodule
# TREE_SITTER_BASH, outside bash/: a fetched package holds no file over 1 MiB. native-source (scripts/native-source.sh)
# makes sure that the submodule holds the parser that the stub names by its sha256, and fails outside a git clone.
TREE_SITTER_BASH = vendor/tree-sitter-bash
native-source:
	@sh scripts/native-source.sh

# The library of bash's native module for this system, built from source by agentica (the C compiler is CC) into
# tmp/native-lib/, the file that [native.bash.prebuilt] names. NATIVE_CACHE is the package cache of the build; the
# library is the path that agentica prints.
NATIVE_CACHE ?= $(CURDIR)/tmp/native-cache
native-lib: native-source
	@case '$(NATIVE_CACHE)' in */tmp/native-cache) ;; *) echo 'native-lib: NATIVE_CACHE must be a tmp/native-cache folder' >&2; exit 1 ;; esac
	mkdir -p tmp/native-lib && rm -f tmp/native-lib/* tmp/native-build.log && rm -r -f '$(NATIVE_CACHE)'
	cd bash && XDG_CACHE_HOME='$(NATIVE_CACHE)' LOCALAPPDATA='$(NATIVE_CACHE)' AGENTICA_NATIVE_BUILD=bash \
	  $(AGENTICA) install > ../tmp/native-build.log 2>&1; status=$$?; tr -d '\r' < ../tmp/native-build.log; \
	  [ $$status -eq 0 ] || { echo 'native-lib: the build failed' >&2; exit 1; }
	built=$$(tr -d '\r' < tmp/native-build.log | sed -n 's/^built native bash: //p'); \
	[ -n "$$built" ] || { echo 'native-lib: agentica built no library' >&2; exit 1; }; \
	cp "$$built" tmp/native-lib/

# check-library.sh fails closed: with no tool on PATH it is exit 2, never a pass.
check-library-test:
	@for ext in so dylib dll; do \
	  env PATH=/nonexistent /bin/sh scripts/check-library.sh x.$$ext >/dev/null 2>&1; \
	  [ $$? -eq 2 ] || { echo "check-library-test: x.$$ext without its tool did not exit 2" >&2; exit 1; }; \
	done

# A fresh project fetches bash from a copy of this repository and uses the library of tmp/native-lib, served on
# 127.0.0.1, with no compiler, as one that reads [native.bash.prebuilt] does. prebuilt-e2e builds the library first;
# prebuilt-e2e-run takes the one that is there (the workflow tests the library that it ships).
prebuilt-e2e: native-lib
	$(MAKE) --no-print-directory prebuilt-e2e-run
prebuilt-e2e-run:
	$(AGENTICA) scripts/prebuilt_e2e.agc '$(AGENTICA)' tmp/native-lib

fmt-check:
	printf '%s\n' $(PACKAGES) | xargs -P $(JOBS) -I{} sh -c 'cd {} && $(AGENTICA) fmt --check .'

# Duplication over the .agc sources in src/, tokenized with the real tree-sitter-agentica grammar: the runner
# (tools/jscpd/run.mjs, @jscpd/* 4.x from the lockfile in tools/jscpd) drives jscpd's Detector with a custom
# tokenizer, and the grammar binding (tools/jscpd_agentica, with its own pinned lockfile: tree-sitter,
# node-addon-api and node-gyp are installed by `npm ci` in the work dir, scripts included for tree-sitter's
# prebuild) is built here with that locked node-gyp from the grammar's parser.c/scanner.c — nothing floats.
# Needs Node and a C++ toolchain (python3, make, a C++ compiler). The threshold in .jscpd.json is the measured
# baseline for those locked versions — ratchet it down as clones go.
# The grammar checkout: CI checks out the pinned agentica-lang/tree-sitter-agentica at .tree-sitter-agentica
# (GRAMMAR_REF, kept in sync with .github/workflows/ci.yml); a checkout next to this repo is used instead when
# there is one; otherwise the `grammar` target clones the pinned ref into .tree-sitter-agentica. An existing
# checkout at another HEAD is refused, so local and CI always measure with the same grammar.
GRAMMAR_DIR ?= $(if $(wildcard .tree-sitter-agentica/src/parser.c),.tree-sitter-agentica,$(if $(wildcard ../tree-sitter-agentica/src/parser.c),../tree-sitter-agentica,.tree-sitter-agentica))
GRAMMAR_REF = 5087a9d50d207ed72dcd70b6ac55a0a4cc45ee0d

grammar:
	@dir="$(GRAMMAR_DIR)"; \
	if [ -f "$$dir/src/parser.c" ]; then \
		if [ ! -e "$$dir/.git" ]; then \
			echo "grammar: $$dir has src/parser.c but is not a git checkout, so it cannot be verified as the pinned $(GRAMMAR_REF)" >&2; \
			echo "grammar: check out $(GRAMMAR_REF) in $$dir as a git clone, or remove $$dir so the pinned grammar is cloned instead" >&2; \
			exit 1; \
		fi; \
		head=$$(git -C "$$dir" rev-parse HEAD); \
		echo "grammar: using $$dir at $$head"; \
		if [ "$$head" != "$(GRAMMAR_REF)" ]; then \
			echo "grammar: $$dir is at $$head, not the pinned $(GRAMMAR_REF)" >&2; \
			echo "grammar: check out $(GRAMMAR_REF) in $$dir (git -C $$dir checkout $(GRAMMAR_REF)) or remove $$dir so the pinned grammar is used instead" >&2; \
			exit 1; \
		fi; \
	elif [ "$(origin GRAMMAR_DIR)" = "command line" ] || [ "$(origin GRAMMAR_DIR)" = "environment" ]; then \
		echo "grammar: GRAMMAR_DIR=$$dir has no src/parser.c" >&2; \
		echo "grammar: point GRAMMAR_DIR at a tree-sitter-agentica checkout at $(GRAMMAR_REF), or unset GRAMMAR_DIR so the pinned grammar is cloned into .tree-sitter-agentica" >&2; \
		exit 1; \
	else \
		echo "grammar: cloning tree-sitter-agentica@$(GRAMMAR_REF) into .tree-sitter-agentica"; \
		rm -rf .tree-sitter-agentica; \
		git clone https://github.com/agentica-lang/tree-sitter-agentica.git .tree-sitter-agentica && git -C .tree-sitter-agentica checkout $(GRAMMAR_REF); \
	fi

dry: grammar
	npm --prefix tools/jscpd ci --ignore-scripts --no-audit --no-fund
	rm -rf .tools/jscpd-agentica
	mkdir -p .tools/jscpd-agentica
	cp tools/jscpd_agentica/binding.cc tools/jscpd_agentica/binding.gyp tools/jscpd_agentica/package.json tools/jscpd_agentica/package-lock.json .tools/jscpd-agentica/
	cp $(GRAMMAR_DIR)/src/parser.c $(GRAMMAR_DIR)/src/scanner.c .tools/jscpd-agentica/
	cp -r $(GRAMMAR_DIR)/src/tree_sitter .tools/jscpd-agentica/
	cd .tools/jscpd-agentica && npm ci && ./node_modules/.bin/node-gyp rebuild --release
	node tools/jscpd/run.mjs --binding .tools/jscpd-agentica/build/Release/tree_sitter_agentica_binding.node --ts .tools/jscpd-agentica/node_modules/tree-sitter --config .jscpd.json

# The packages run at once, and the files of each (`agentica test --jobs`).
# After them, whether they passed or not, `leftovers` fails the run when one left a server running.
unit: native-source
	printf '%s\n' $(PACKAGES) | xargs -P $(JOBS) -I{} $(MAKE) --no-print-directory unit-package PACKAGE={}; \
	  status=$$?; $(MAKE) --no-print-directory leftovers || exit 1; exit $$status

# Fails when a server that this test run started (FINN_TEST_RUN) still runs, and ends it (Linux: it reads /proc).
leftovers:
	$(AGENTICA) scripts/leftovers.agc

# The packages without tests of their own: core's tests run the example extension.
NO_TESTS = examples/extension

# The cli tests run the client and the fake server from bytecode compiled once, not from source in every process; the
# core tests run the example extension so too.
unit-package:
	@if [ -n "$(filter $(PACKAGE),$(NO_TESTS))" ]; then echo "$(PACKAGE): no tests (NO_TESTS)"; exit 0; fi; \
	if [ "$(PACKAGE)" = core ]; then mkdir -p core/_build/bin && \
	  $(AGENTICA) compile examples/extension/main.agc -o core/_build/bin/extension.agcb >/dev/null && \
	  export EXTENSION_BYTECODE='$(CURDIR)/core/_build/bin/extension.agcb'; fi; \
	if [ "$(PACKAGE)" = cli ]; then mkdir -p cli/_build/bin && \
	  $(AGENTICA) compile cli/main.agc -o cli/_build/bin/cli.agcb >/dev/null && \
	  $(AGENTICA) compile cli/tests/support/fake_main.agc -o cli/_build/bin/fake.agcb >/dev/null && \
	  $(AGENTICA) compile core/main.agc -o cli/_build/bin/core.agcb >/dev/null; fi; \
	if [ "$(PACKAGE)" = cli ]; then export CLI_BYTECODE='$(CURDIR)/cli/_build/bin/cli.agcb' \
	  FAKE_BYTECODE='$(CURDIR)/cli/_build/bin/fake.agcb' CORE_BYTECODE='$(CURDIR)/cli/_build/bin/core.agcb'; fi; \
	$(call tests,$(PACKAGE),$(TEST_FILES),,$(TEST_FLAGS))

# The entry points run, with their packages read from the workspace; bin/finn also from another folder, through a
# relative symlink to the bin folder and one to the script (in .tools/, gitignored). Run directly, a program has no
# version; bin/finn gives it the time of the commit.
smoke: install
	out=$$(FINN_VERSION= $(AGENTICA) core/main.agc --version) && echo "$$out" | grep -qx 'Finn Agent core unknown (llm [0-9.]*)'
	out=$$(FINN_VERSION= $(AGENTICA) cli/main.agc --version) && echo "$$out" | grep -qx 'Finn Agent cli unknown'
	mkdir -p .tools/smoke && ln -sfn ../../bin .tools/smoke/bin && ln -sf '$(CURDIR)/bin/finn' .tools/smoke/finn
	cd / && finn='$(CURDIR)/.tools/smoke/bin/finn' && out=$$("$$finn" --version) && \
	  echo "$$out" | grep -Eqx 'Finn Agent core [0-9]{14} \(llm [0-9.]*\)' && \
	  echo "$$out" | grep -Eqx 'Finn Agent cli [0-9]{14}' && \
	  "$$finn" --help | grep -q '^usage: finn' && "$$finn" serve --help | grep -q '^usage: finn serve' && \
	  "$$finn" chat --help | grep -q '^Usage: finn' && ! "$$finn" serve --bogus 2>/dev/null && \
	  '$(CURDIR)/.tools/smoke/finn' --version | grep -Eqx 'Finn Agent cli [0-9]{14}'
	out=$$('$(CURDIR)/bin/finn' tui --version) && echo "$$out" | grep -Eqx 'Finn Agent tui [0-9]{14}'

# The TUI client under a pseudo-terminal, against the server against a fake model (Python, standard library only). The
# client and the core are compiled once, and the tests run JOBS at a time, one process each.
pty: install
	JOBS=$(JOBS) python3 tui_client/tests/run_pty.py; status=$$?; $(MAKE) --no-print-directory leftovers || exit 1; \
	  exit $$status

# The commands bash's parser finds against those real bash runs (Python standard library only).
peer: native-source
	python3 -m unittest bash/tests/test_bash_peer.py -v

test: check native-check unit smoke pty peer prebuilt-e2e

# The llm tests against a real llama-server with Qwen2.5-0.5B (fetched and checked by sha256 first), or the one at
# LLAMA_URL. Local only, never in CI.
smoke-llama:
	@if [ -n "$$CI" ]; then echo "smoke-llama: refused in CI" >&2; exit 1; fi
	if [ -z "$$LLAMA_URL" ]; then scripts/fetch-llama.sh && scripts/fetch-model.sh; fi
	mkdir -p llm/_build/llama-logs
	export LLAMA_SERVER='$(LLAMA_SERVER)' LLAMA_MODEL='$(LLAMA_MODEL)' LLAMA_LOG_DIR='$(CURDIR)/llm/_build/llama-logs'; \
	$(call tests,llm,smoke,1)

# The monty tests against the real worker: the pinned wheel of this platform, fetched from PyPI into .tools/cache with
# its sha256 checked, or the binary at MONTY_BIN.
smoke-monty:
	$(call tests,monty,real,1)

# A real Fireworks call, which costs money: local only, with the owner's yes, never in CI. Skips without the key.
live-fireworks:
	@if [ -n "$$CI" ]; then echo "live-fireworks: refused in CI" >&2; exit 1; fi; \
	if [ -z "$$FIREWORKS_API_KEY" ]; then echo "live-fireworks: FIREWORKS_API_KEY is unset, skipped"; exit 0; fi; \
	export FIREWORKS_MODEL='$(FIREWORKS_MODEL)'; $(call tests,llm,live/fireworks_test.agc,1)

# Four real calls to Anthropic's cheap model (a text turn, a tool round, a cache read), which cost money: local only,
# with the owner's yes, never in CI. Without ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN it takes the token of
# `ant auth login`, never printed; it skips when ant is missing or not logged in.
smoke-anthropic:
	@if [ -n "$$CI" ]; then echo "smoke-anthropic: refused in CI" >&2; exit 1; fi; \
	if [ -z "$$ANTHROPIC_API_KEY$$ANTHROPIC_AUTH_TOKEN" ]; then \
	  if ! command -v ant >/dev/null; then echo "smoke-anthropic: no key, no token and no ant, skipped"; exit 0; fi; \
	  ANTHROPIC_AUTH_TOKEN=$$(ant auth print-credentials --access-token 2>/dev/null) || ANTHROPIC_AUTH_TOKEN=; \
	  if [ -z "$$ANTHROPIC_AUTH_TOKEN" ]; then echo "smoke-anthropic: ant is not logged in, skipped"; exit 0; fi; \
	  export ANTHROPIC_AUTH_TOKEN; \
	fi; \
	mkdir -p llm/_build; export ANTHROPIC_LIVE_REPORT='$(CURDIR)/llm/_build/anthropic-live.txt'; \
	rm -f "$$ANTHROPIC_LIVE_REPORT"; $(call tests,llm,live/anthropic_test.agc,1); cat "$$ANTHROPIC_LIVE_REPORT"

# A real core session on Anthropic's cheap model (three calls: a tool round, then a second turn that must read the
# cache), which costs money: local only, with the owner's yes, never in CI. The credential as for smoke-anthropic.
live-anthropic-core:
	@if [ -n "$$CI" ]; then echo "live-anthropic-core: refused in CI" >&2; exit 1; fi; \
	if [ -z "$$ANTHROPIC_API_KEY$$ANTHROPIC_AUTH_TOKEN" ]; then \
	  if ! command -v ant >/dev/null; then echo "live-anthropic-core: no key, no token and no ant, skipped"; exit 0; fi; \
	  ANTHROPIC_AUTH_TOKEN=$$(ant auth print-credentials --access-token 2>/dev/null) || ANTHROPIC_AUTH_TOKEN=; \
	  if [ -z "$$ANTHROPIC_AUTH_TOKEN" ]; then echo "live-anthropic-core: ant is not logged in, skipped"; exit 0; fi; \
	  export ANTHROPIC_AUTH_TOKEN; \
	fi; \
	mkdir -p core/_build; export ANTHROPIC_LIVE_REPORT='$(CURDIR)/core/_build/anthropic-live.txt'; \
	rm -f "$$ANTHROPIC_LIVE_REPORT"; $(call tests,core,live/anthropic_test.agc,1); cat "$$ANTHROPIC_LIVE_REPORT"

# The same few turns on a real OpenCode 2.5.1 (the binary of OPENCODE_BIN, `opencode` by default; skipped when missing,
# refused when it is another version) and on Finn's compat listener, read back through /api and compared: first on a
# fake model (free, field by field), then, with FIREWORKS_API_KEY, on a real one (a few short turns, which cost
# money: local only, with the owner's yes, never in CI), by shape. FIREWORKS_MODEL, exported or on the command line,
# is its model; without one the test's own default (glm-5p3-flash) applies, not the one of `live-fireworks`. A
# difference that `core/live/opencode_test.agc` does not list fails.
smoke-opencode:
	@if [ -n "$$CI" ]; then echo "smoke-opencode: refused in CI" >&2; exit 1; fi; \
	$(if $(filter file,$(origin FIREWORKS_MODEL)),unset FIREWORKS_MODEL,export FIREWORKS_MODEL='$(FIREWORKS_MODEL)'); \
	work=$$(mktemp -d "$${TMPDIR:-/tmp}/finn-smoke-oc.XXXXXX") || exit 1; export TMPDIR="$$work"; \
	export SMOKE_OPENCODE_REPORT="$$work/report.txt"; \
	( $(call tests,core,live/opencode_test.agc,1,--max-steps unlimited --test-timeout-ms 900000) ); status=$$?; \
	cat "$$SMOKE_OPENCODE_REPORT" 2>/dev/null; rm -rf "$$work"; exit $$status

# The user guide (docs/, Hugo with the docs theme, a submodule): Hugo 0.167 or later, Dart Sass on PATH (or in
# DART_SASS) and Node for the highlighter of the agentica blocks. A Hugo warning fails it, a broken page link too.
DOCS_THEME := docs/themes/docs-theme
DART_SASS ?= $(HOME)/.local/opt/dart-sass

.PHONY: docs docs-serve

$(DOCS_THEME)/highlight/node_modules: $(DOCS_THEME)/highlight/package.json $(DOCS_THEME)/highlight/package-lock.json
	npm ci --prefix $(DOCS_THEME)/highlight --ignore-scripts --no-audit --no-fund
	touch $@

docs docs-serve: export PATH := $(DART_SASS):$(PATH)

docs: $(DOCS_THEME)/highlight/node_modules
	@test -e $(DOCS_THEME)/hugo.toml || { echo "docs needs its theme: git submodule update --init $(DOCS_THEME)" >&2; exit 1; }
	hugo --cleanDestinationDir --source docs --panicOnWarning $(HUGO_FLAGS)
	@# The highlighter fails on a site with no agentica block.
	if grep -rqE 'class="?agc-code' docs/public; then node $(DOCS_THEME)/highlight/highlight.mjs docs/public; fi

docs-serve:
	hugo server --source docs
