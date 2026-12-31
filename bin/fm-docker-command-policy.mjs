#!/usr/bin/env node
// Semantic owner of the Docker cleanup PreToolUse policy.
//
// Reuses the shared shell tokenizer and command-position analysis from
// fm-arm-command-policy.mjs so wrappers, subshells, command substitutions, and
// shell -c payloads are classified the same way across command guards.
// Never executes, sources, or expands the command text.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { walkCommandPositions } from "./fm-arm-command-policy.mjs";

const REASONS = {
  "docker-system-prune": "docker system prune removes all unused containers, images, networks, and build cache on the host; remove only specific resources you created.",
  "docker-volume-removal": "docker volume rm removes persistent host data that may belong to other stacks; remove only volumes named for your own compose project or manage them explicitly.",
  "foreign-container-removal": "docker rm -f removes containers outside the active compose project; remove only containers named for $COMPOSE_PROJECT_NAME or without -f.",
  "docker-cleanup-unclassifiable": "this command mentions a machine-wide Docker cleanup inside shell syntax the guard cannot classify safely; rewrite it as a direct command using your own compose project name.",
};

function deny(code) {
  return { decision: "deny", code, reason: REASONS[code] || REASONS["docker-cleanup-unclassifiable"] };
}

function allow() {
  return { decision: "allow", code: "", reason: "" };
}

function basename(value) {
  const parts = value.split("/");
  return parts[parts.length - 1] || value;
}

function parseArguments(argv) {
  const result = { command: null, root: "", home: "" };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--command" && i + 1 < argv.length) {
      result.command = argv[i + 1];
      i += 1;
    } else if (arg.startsWith("--command=")) {
      result.command = arg.slice("--command=".length);
    } else if (arg === "--root" && i + 1 < argv.length) {
      result.root = argv[i + 1];
      i += 1;
    } else if (arg.startsWith("--root=")) {
      result.root = arg.slice("--root=".length);
    } else if (arg === "--home" && i + 1 < argv.length) {
      result.home = argv[i + 1];
      i += 1;
    } else if (arg.startsWith("--home=")) {
      result.home = arg.slice("--home=".length);
    }
  }
  return result;
}

function assignmentValue(word, name) {
  if (!word || word.subs.length > 0) return null;
  if (!word.literal) return null;
  const prefix = `${name}=`;
  if (!word.value.startsWith(prefix)) return null;
  return word.value.slice(prefix.length);
}

function assignmentFromWords(words, name) {
  let value = "";
  let found = false;
  for (const word of words) {
    if (!word.value.startsWith(`${name}=`)) continue;
    found = true;
    const resolved = assignmentValue(word, name);
    value = resolved === null ? "" : resolved;
  }
  return { found, value };
}

function scanComposeAssignments(command) {
  const matches = [];
  const re = /(?:^|[\s;|&(){}])COMPOSE_PROJECT_NAME=([^\s;|&()]*)/g;
  let match;
  while ((match = re.exec(command)) !== null) matches.push(match[1]);
  return matches;
}

function stripWrappingQuotes(value) {
  if (value.length >= 2 && ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'")))) {
    return value.slice(1, -1);
  }
  return value;
}

function resolveName(word, project) {
  if (word.subs.length > 0) return "";
  let value = word.literal ? stripWrappingQuotes(word.value) : word.value;
  if (word.literal) {
    return value;
  }
  if (!project) return "";
  if (/\$(?:\{[^}]*\}|[A-Za-z_][A-Za-z0-9_]*)/.test(value.replace(/\$\{COMPOSE_PROJECT_NAME\}|\$COMPOSE_PROJECT_NAME(?![A-Za-z0-9_])/g, ""))) {
    return "";
  }
  value = value
    .replace(/\$\{COMPOSE_PROJECT_NAME\}/g, project)
    .replace(/\$COMPOSE_PROJECT_NAME(?![A-Za-z0-9_])/g, project);
  return value;
}

function ownedContainer(word, project) {
  if (!project) return false;
  const name = resolveName(word, project).replace(/^\/+/, "");
  if (!name || !/^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(name)) return false;
  // Compose names containers as <project>-<service>-<instance> (or with
  // underscores in older versions). A literal project name is also accepted.
  return name === project || name.startsWith(`${project}-`) || name.startsWith(`${project}_`);
}

function dockerArguments(position) {
  const words = position.words.slice(position.index + 1);
  let index = 0;
  while (index < words.length) {
    const value = words[index].value;
    if (value === "--") {
      index += 1;
      break;
    }
    if (value === "--host" || value === "-H" || value === "--context" || value === "-c" || value === "--config" || value === "-l" || value === "--log-level" || value === "--tlscacert" || value === "--tlscert" || value === "--tlskey") {
      index += 2;
      continue;
    }
    if (value.startsWith("--")) {
      index += 1;
      continue;
    }
    if (/^-[A-Za-z]/.test(value)) {
      // Boolean short flags may cluster; -H, -c, and -l consume the next word
      // when they are the last short option in the token.
      const last = value[value.length - 1];
      if (value.length === 2 && ["H", "c", "l"].includes(last)) {
        index += 2;
      } else {
        index += 1;
      }
      continue;
    }
    break;
  }
  return { subcommand: words[index]?.value || "", rest: words.slice(index + 1) };
}

function firstNonOption(words) {
  for (let i = 0; i < words.length; i += 1) {
    const value = words[i].value;
    if (value === "--") return i + 1 < words.length ? i + 1 : -1;
    if (value.startsWith("-")) continue;
    return i;
  }
  return -1;
}

function evaluateDocker(position, activeProject) {
  if (basename(position.command?.value || "") !== "docker") return null;
  const inline = assignmentFromWords(position.words.slice(0, position.index), "COMPOSE_PROJECT_NAME");
  const project = inline.found ? inline.value : activeProject;
  const { subcommand, rest } = dockerArguments(position);
  if (!subcommand) return null;

  if (subcommand === "system") {
    const actionIndex = firstNonOption(rest);
    if (actionIndex >= 0 && rest[actionIndex].value === "prune") return deny("docker-system-prune");
    return null;
  }

  if (subcommand === "volume") {
    const actionIndex = firstNonOption(rest);
    const action = actionIndex >= 0 ? rest[actionIndex].value : "";
    if (action === "rm" || action === "remove") return deny("docker-volume-removal");
    return null;
  }

  if (subcommand === "container") {
    const actionIndex = firstNonOption(rest);
    if (actionIndex < 0) return null;
    const action = rest[actionIndex].value;
    if (action !== "rm" && action !== "remove") return null;
    return evaluateRm(rest.slice(actionIndex + 1), project);
  }

  if (subcommand === "rm" || subcommand === "remove") {
    return evaluateRm(rest, project);
  }

  return null;
}

function evaluateRm(words, project) {
  let force = false;
  let optionsEnded = false;
  const operands = [];
  for (const word of words) {
    const value = word.value;
    if (!optionsEnded && value === "--") {
      optionsEnded = true;
      continue;
    }
    if (!optionsEnded && value.startsWith("--")) {
      if (value === "--force" || value === "--force=true") force = true;
      continue;
    }
    if (!optionsEnded && /^-[A-Za-z]/.test(value)) {
      const letters = value.slice(1);
      if (value.includes("=")) {
        if (value.startsWith("-f=") || value.startsWith("--force=")) force = value.endsWith("true");
      } else if (letters.includes("f")) {
        force = true;
      }
      continue;
    }
    operands.push(word);
  }
  if (!force) return null;
  for (const operand of operands) {
    if (!ownedContainer(operand, project)) return deny("foreign-container-removal");
  }
  return null;
}

function rawMentionsCleanup(command) {
  const normalized = command
    .replace(/\\\r?\n/g, "")
    .replace(/\\(.)/g, "$1")
    .replace(/["']/g, "")
    .replace(/\r?\n/g, " ")
    .toLowerCase();
  if (!/\bdocker\b/.test(normalized)) return false;
  if (/\bdocker\b[\s\S]*\bsystem\b[\s\S]*\bprune\b/.test(normalized)) return true;
  if (/\bdocker\b[\s\S]*\bvolume\b[\s\S]*\b(?:rm|remove)\b/.test(normalized)) return true;
  if (/\bdocker\b[\s\S]*\b(?:container\s+)?(?:rm|remove)\b[\s\S]*(?:^|\s)(?:--force(?:\s|$)|-f(?:\s|$)|-[A-Za-z]*f[A-Za-z]*(?:\s|$))/.test(normalized)) return true;
  return false;
}

export function decide(command) {
  let activeProject = process.env.COMPOSE_PROJECT_NAME || "";
  const initialScan = scanComposeAssignments(command);
  let denial = null;
  let classifiedDocker = false;
  const walk = walkCommandPositions(command, (position) => {
    if (denial) return;
    if (position.command) {
      const name = basename(position.command.value);
      if (name === "export" || name === "declare" || name === "typeset" || name === "local") {
        const assignment = assignmentFromWords(position.words.slice(position.index + 1), "COMPOSE_PROJECT_NAME");
        if (assignment.found) activeProject = assignment.value;
        return;
      }
      if (name === "unset" && position.words.slice(position.index + 1).some((word) => word.value === "COMPOSE_PROJECT_NAME")) {
        activeProject = "";
        return;
      }
    } else {
      const assignment = assignmentFromWords(position.words, "COMPOSE_PROJECT_NAME");
      if (assignment.found) {
        activeProject = assignment.value;
        return;
      }
    }
    if (basename(position.command?.value || "") === "docker") classifiedDocker = true;
    const result = evaluateDocker(position, activeProject);
    if (result) {
      denial = result;
      return;
    }
    // Compound-command nodes keep their control keyword as the command and
    // list the body words after it. Inspect a docker word inside the body so
    // `if true; then docker ...; fi` and `do docker ...; done` still get the
    // exact same rule instead of falling through to the raw fallback.
    const controlKeyword = basename(position.command?.value || "");
    if (["if", "then", "else", "elif", "while", "until", "do", "time", "coproc", "function", "case", "in"].includes(controlKeyword)) {
      for (let i = position.index + 1; i < position.words.length; i += 1) {
        if (basename(position.words[i].value) !== "docker") continue;
        classifiedDocker = true;
        const nested = evaluateDocker({ ...position, command: position.words[i], index: i }, activeProject);
        if (nested) denial = nested;
        break;
      }
    }
  });
  if (denial) return denial;
  if (walk.unsupported || walk.error) {
    // Unsupported compound commands, or shell syntax that cannot be tokenized,
    // only deny when the raw text still names a machine-wide cleanup shape.
    // Dynamic COMPOSE_PROJECT_NAME assignments in unsupported syntax are
    // treated like the environment value present at hook time.
    const fallbackProject = initialScan.length > 0 ? initialScan[initialScan.length - 1] : activeProject || (process.env.COMPOSE_PROJECT_NAME || "");
    if (!classifiedDocker && rawMentionsCleanup(command)) {
      if (/\bdocker\b[\s\S]*\bvolume\b[\s\S]*\b(?:rm|remove)\b/i.test(command)) return deny("docker-volume-removal");
      if (/\bdocker\b[\s\S]*\bsystem\b[\s\S]*\bprune\b/i.test(command)) return deny("docker-system-prune");
      // A force rm inside unsupported syntax is only allowed when every
      // recognizable container-looking token belongs to the active project.
      const tokens = command.replace(/["']/g, "").split(/\s+/);
      const afterRm = [];
      let sawRm = false;
      for (const token of tokens) {
        if (/^(?:rm|remove)$/i.test(token)) sawRm = true;
        else if (sawRm && token && !token.startsWith("-") && !/[;&|()]/.test(token)) afterRm.push(token);
      }
      if (afterRm.length === 0 || afterRm.some((token) => !token.startsWith(`${fallbackProject}-`) && !token.startsWith(`${fallbackProject}_`))) {
        return deny("foreign-container-removal");
      }
    }
    return allow();
  }
  return allow();
}

function invokedDirectly() {
  if (!process.argv[1]) return false;
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (invokedDirectly()) {
  const args = parseArguments(process.argv.slice(2));
  const command = args.command === null ? "" : args.command;
  const result = decide(command, args.root, args.home);
  if (result.decision === "deny") {
    process.stdout.write(`deny\t${result.code}\t${result.reason}\n`);
  } else {
    process.stdout.write("allow\n");
  }
}
