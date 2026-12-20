// jscpd duplication gate over first-party .agc sources with the
// tree-sitter-agentica tokenizer (tools/jscpd/tokenizer.mjs).
// Adapted from openmu-server's report-only tools/jscpd_run.mjs,
// turned into a gate: it reads the threshold from .jscpd.json and
// exits 1 when the measured duplication exceeds it.
//
// jscpd's 5.x CLI has no custom-tokenizer hook, so this runner
// wires @jscpd/core 4.x's Detector machinery itself (mirroring
// jscpd's own detectClones): InFilesDetector + MemoryStore +
// Statistic + ConsoleFullReporter + FragmentsHook, with
// AgenticaTokenizer in place of the stock Tokenizer. The @jscpd/*
// modules are loaded from this directory's own node_modules (the
// lockfile in tools/jscpd/package.json; `make dry` installs them
// with npm ci and builds the grammar binding first).
//
// Inputs (flags or env):
//   --binding <path>   built grammar addon (.node)
//                      env JSCPD_AGENTICA_BINDING
//   --ts <path>        the `tree-sitter` npm package directory
//                      env JSCPD_AGENTICA_TS
//   --root <dir>       repository root to walk (default ".")
//   --config <path>    gate config {threshold, minTokens, minLines,
//                      failOnEmpty} (default ".jscpd.json")
//   --threshold <n>    override the config threshold (for proofs)
//
// Files: every .agc under a `src/` path segment below the root,
// skipping dot-directories and node_modules, deps, _build, target,
// vendor, tmp and tools directories.
//
// Exit: 1 when no file is found and failOnEmpty is set, or when
// the duplicated-lines percentage exceeds the threshold; 0 else;
// 2 on a usage/setup error (missing binding/config).

import { lstatSync, readdirSync, readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { AgenticaTokenizer } from "./tokenizer.mjs";

const SKIPPED_DIRS = new Set([
  "node_modules",
  "deps",
  "_build",
  "target",
  "vendor",
  "tmp",
]);

function arg(name) {
  const i = process.argv.indexOf(name);
  return i >= 0 ? process.argv[i + 1] : undefined;
}

function collectFiles(root) {
  const rootAbs = resolve(root);
  const files = [];
  const walk = (dir) => {
    for (const name of readdirSync(dir)) {
      const full = join(dir, name);
      const stat = lstatSync(full);
      // A symlinked dir could loop the walk forever; never follow one.
      if (stat.isSymbolicLink()) continue;
      if (stat.isDirectory()) {
        if (name.startsWith(".")) continue;
        if (SKIPPED_DIRS.has(name)) continue;
        // Only the root's own tools/ (this gate's tooling) is skipped;
        // a packages' src/tools/ is first-party source.
        if (name === "tools" && resolve(dir) === rootAbs) continue;
        walk(full);
      } else if (name.endsWith(".agc")) {
        const segments = relative(root, full).split(sep);
        if (segments.slice(0, -1).includes("src")) files.push(full);
      }
    }
  };
  walk(root);
  return files;
}

// A gate number from the config (or the --threshold override): anything
// else is a usage error, never a silent pass.
function configNumber(value, what) {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) {
    console.error(`jscpd: ${what} must be a finite number >= 0, got ${String(value)}`);
    process.exit(2);
  }
  return value;
}

async function main() {
  const bindingPath = arg("--binding") || process.env.JSCPD_AGENTICA_BINDING;
  const tsPath = arg("--ts") || process.env.JSCPD_AGENTICA_TS;
  if (!bindingPath || !tsPath) {
    console.error("jscpd: --binding and --ts (or JSCPD_AGENTICA_BINDING/JSCPD_AGENTICA_TS) are required");
    process.exit(2);
  }

  const root = arg("--root") || ".";
  const configPath = arg("--config") || ".jscpd.json";
  let config;
  try {
    config = JSON.parse(readFileSync(configPath, "utf8"));
  } catch (e) {
    console.error(`jscpd: cannot read config ${configPath}: ${e.message}`);
    process.exit(2);
  }
  const configThreshold = configNumber(config.threshold, "config threshold");
  const minTokens = configNumber(config.minTokens, "config minTokens");
  const minLines = configNumber(config.minLines, "config minLines");
  const thresholdArg = arg("--threshold");
  const threshold =
    thresholdArg === undefined ? configThreshold : configNumber(Number(thresholdArg), "--threshold");
  if ("failOnEmpty" in config && typeof config.failOnEmpty !== "boolean") {
    console.error(`jscpd: config failOnEmpty must be a boolean, got ${String(config.failOnEmpty)}`);
    process.exit(2);
  }
  const failOnEmpty = config.failOnEmpty === true;

  const here = dirname(fileURLToPath(import.meta.url));
  const requireJscpd = createRequire(join(here, "noop.js"));
  const { MemoryStore, Statistic, getDefaultOptions, getModeHandler } = requireJscpd("@jscpd/core");
  const { TokensMap } = requireJscpd("@jscpd/tokenizer");
  const { ConsoleFullReporter, FragmentsHook, InFilesDetector } = requireJscpd("@jscpd/finder");

  let parser;
  try {
    const Parser = createRequire(join(resolve(tsPath), "noop.js"))("tree-sitter");
    parser = new Parser();
    const language = createRequire(import.meta.url)(resolve(bindingPath)).language();
    parser.setLanguage({ language });
  } catch (e) {
    console.error(
      `jscpd: cannot load the tree-sitter binding (${bindingPath}) or tree-sitter package (${tsPath}): ${e.message}`,
    );
    process.exit(2);
  }

  const options = {
    ...getDefaultOptions(),
    minLines,
    minTokens,
    maxLines: 20000,
    maxSize: "1mb",
    format: ["agentica"],
    mode: getModeHandler("weak"),
    reportersOptions: {},
  };

  const entries = collectFiles(root).map((full) => ({
    path: full,
    content: readFileSync(full, "utf8"),
    detectedFormat: "agentica",
  }));

  if (entries.length === 0) {
    console.error(`jscpd: no .agc files under any src/ below ${root}`);
    process.exit(failOnEmpty ? 1 : 0);
  }

  const statistic = new Statistic();
  const detector = new InFilesDetector(
    new AgenticaTokenizer(parser, TokensMap),
    new MemoryStore(),
    statistic,
    options,
  );
  detector.registerReporter(new ConsoleFullReporter(options));
  detector.registerHook(new FragmentsHook());
  const clones = await detector.detect(entries);

  const total = statistic.getStatistic().total;
  const percentage = total.percentage;
  if (total.lines === 0 || !Number.isFinite(percentage)) {
    console.error(`jscpd: no lines measured over ${entries.length} files (duplication is undefined, not 0%)`);
    process.exit(2);
  }
  console.log(
    `jscpd (tree-sitter-agentica): ${clones.length} clones in ${entries.length} files, ` +
      `${total.duplicatedLines} duplicated lines of ${total.lines} (${percentage.toFixed(2)}%), threshold ${threshold}%`,
  );
  if (percentage > threshold) {
    console.error(`jscpd: duplication ${percentage.toFixed(2)}% exceeds the threshold ${threshold}%`);
    process.exit(1);
  }
}

await main();
