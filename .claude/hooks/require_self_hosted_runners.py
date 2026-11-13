#!/usr/bin/env python3
"""PreToolUse hook: blocks GitHub-hosted runners in GitHub Actions workflows.

Picap only runs Actions on its own runners (ARC on k8s-shared-oci). GitHub-hosted
runners (ubuntu-*, windows-*, macos-*) are billed per minute: in September 2026
they cost USD 17.69, almost all from CI jobs that could run on our runners.

Exit code 2 blocks the tool call and shows stderr to Claude.
"""
import json
import re
import sys

HOSTED = re.compile(r"\b(ubuntu|windows|macos)-(latest|\d[\w.]*)\b", re.IGNORECASE)
WORKFLOW_PATH = re.compile(r"\.github/workflows/[^\s'\"]*\.ya?ml", re.IGNORECASE)

MESSAGE = """BLOQUEADO: en picap-inc los workflows de GitHub Actions solo pueden usar runners propios.
  - runs-on: self-hosted      -> amd64 (reemplazo directo de ubuntu-latest)
  - runs-on: heavy-duty-arm   -> arm64 (solo si el job necesita ARM)
Los runners de GitHub ({found}) se cobran por minuto. Ver la seccion de runners en CLAUDE.md.
El runner trae Docker, build-essential, git, jq, python3 y sudo; NO trae Postgres, Redis,
Node, Ruby ni Chrome: usa services:, actions/setup-node, ruby/setup-ruby o
`npx playwright install --with-deps`."""


def strip_yaml_comments(text):
    # Mentioning ubuntu-latest in a comment is fine; only real keys count.
    lines = []
    for line in text.splitlines():
        stripped = line.lstrip()
        if stripped.startswith("#"):
            continue
        lines.append(re.sub(r"\s#.*$", "", line))
    return "\n".join(lines)


def texts_to_check(tool_name, tool_input):
    if tool_name in ("Write", "Edit", "MultiEdit"):
        path = tool_input.get("file_path", "")
        if not WORKFLOW_PATH.search(path.replace("\\", "/")):
            return []
        if tool_name == "Write":
            texts = [tool_input.get("content", "")]
        elif tool_name == "Edit":
            texts = [tool_input.get("new_string", "")]
        else:
            texts = [e.get("new_string", "") for e in tool_input.get("edits", [])]
        return [strip_yaml_comments(t) for t in texts]
    if tool_name == "Bash":
        command = tool_input.get("command", "")
        return [command] if ".github/workflows" in command else []
    return []


def main():
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return 0
    for text in texts_to_check(event.get("tool_name", ""), event.get("tool_input") or {}):
        match = HOSTED.search(text)
        if match:
            print(MESSAGE.format(found=match.group(0)), file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
