import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const consoleRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const repositoryRoot = resolve(consoleRoot, "../..");
const git = (...args) => execFileSync("git", args, { cwd: repositoryRoot, encoding: "utf8" }).trim();
const gitSha = git("rev-parse", "HEAD");
const status = git(
  "status", "--porcelain", "--untracked-files=all", "--", ".",
  ":(exclude)tools/e2e-simulation-console/public/build-manifest.json",
  ":(exclude)tools/e2e-simulation-console/dist",
);
const output = resolve(consoleRoot, "public/build-manifest.json");

mkdirSync(dirname(output), { recursive: true });
writeFileSync(output, `${JSON.stringify({
  git_sha: gitSha,
  git_short_sha: gitSha.slice(0, 7),
  dirty: status.length > 0,
  generated_at_utc: new Date().toISOString(),
  mode: "simulation-only",
}, null, 2)}\n`);
