# Heal / rebuild ~/.codex/config.toml for the ChatGPT desktop launcher.
#
# What it does (and deliberately does NOT do):
#   - If ~/.codex/config.toml or auth.json is missing (e.g. after a reinstall),
#     rebuilds them with a working standard shape (DeepSeek provider template).
#   - Ensures the top-level `model_catalog_json` key points to the catalog
#     shipped in this folder. It does NOT touch `model`, `model_provider`,
#     or effort keys -- which model you use is your choice.
#   - Normalizes legacy single-string [hooks] entries into the MatcherGroup
#     structure the current Codex expects (startup otherwise fails with
#     "invalid type: string ..., expected a sequence").
#
# Usage: python codex-config-fix.py [--check] [--quiet]
# Exit codes: 0 = already consistent, 1 = fixed / needs fixing, 2 = error

import os
import re
import shutil
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
CATALOG = os.path.join(HERE, "model-catalog.json")
CONFIG = os.path.join(os.path.expanduser("~"), ".codex", "config.toml")
AUTH = os.path.join(os.path.expanduser("~"), ".codex", "auth.json")

DEFAULT_MODEL = "deepseek-chat"

# Template for a fresh config. Replace the placeholder key with your real
# DeepSeek API key (or point it at any other OpenAI-compatible upstream).
DEFAULT_CONFIG = """model_catalog_json = {catalog}
model = "{model}"
model_provider = "deepseek"

[model_providers.deepseek]
name = "DeepSeek"
base_url = "https://api.deepseek.com/v1"
experimental_bearer_token = "sk-REPLACE-WITH-YOUR-KEY"
wire_api = "chat"
request_max_retries = 8
stream_max_retries = 8
stream_idle_timeout_ms = 3600000

[desktop]
conversationDetailMode = "STEPS_COMMANDS"
sansFontSize = 14
codeFontSize = 13
localeOverride = "zh-CN"
show-context-window-usage = true

[windows]
sandbox = "unelevated"
"""

KEY_RE = re.compile(r'^(?P<k>[A-Za-z0-9_\-]+)\s*=\s*(?P<v>.*)$')
HOOK_LINE_RE = re.compile(r"^([A-Za-z][A-Za-z0-9_]*)\s*=\s*(['\"])(.+?)\2\s*$")


def toml_str(s):
    return '"' + s.replace("\\", "\\\\") + '"'


def ensure_files(quiet, check_only=False):
    """Rebuild config.toml / auth.json if missing (self-heal after reinstall)."""
    changed = False

    if check_only:
        missing = [p for p in (CONFIG, AUTH) if not os.path.isfile(p)]
        for p in missing:
            if not quiet:
                print(f"[config-fix] needs rebuild: {p}")
        return bool(missing)

    os.makedirs(os.path.dirname(CONFIG), exist_ok=True)

    if not os.path.isfile(AUTH):
        with open(AUTH, "w", encoding="utf-8", newline="\n") as f:
            f.write('{\n  "auth_mode": "apikey",\n  "OPENAI_API_KEY": "sk-local-placeholder"\n}\n')
        changed = True
        if not quiet:
            print("[config-fix] rebuilt auth.json (placeholder; real auth lives in config.toml)")

    if not os.path.isfile(CONFIG):
        body = DEFAULT_CONFIG.format(catalog=toml_str(CATALOG), model=DEFAULT_MODEL)
        with open(CONFIG, "w", encoding="utf-8", newline="\n") as f:
            f.write(body)
        changed = True
        if not quiet:
            print("[config-fix] rebuilt config.toml (DeepSeek template; edit the API key!)")

    return changed


def normalize_hooks(text):
    """Rewrite legacy string-style [hooks] entries into MatcherGroup form.

    Old (startup crashes with 'invalid type: string, expected a sequence'):
        [hooks]
        UserPromptSubmit = 'pwsh -NoProfile -File xxx.ps1'
    Correct:
        [[hooks.UserPromptSubmit]]
        matcher = "*"
        [[hooks.UserPromptSubmit.hooks]]
        type = "command"
        command = "pwsh -NoProfile -File xxx.ps1"
    """
    lines = text.splitlines()
    out, i, changed = [], 0, False
    while i < len(lines):
        ln = lines[i]
        if ln.strip() == "[hooks]":
            out.append(ln)
            i += 1
            while i < len(lines):
                m = HOOK_LINE_RE.match(lines[i])
                if not m:
                    break
                event, _, cmd = m.group(1), m.group(2), m.group(3)
                escaped = cmd.replace("\\", "\\\\").replace('"', '\\"')
                out += [
                    f"[[hooks.{event}]]",
                    'matcher = "*"',
                    "",
                    f"[[hooks.{event}.hooks]]",
                    'type = "command"',
                    f'command = "{escaped}"',
                ]
                changed = True
                i += 1
            continue
        out.append(ln)
        i += 1
    return "\n".join(out).rstrip("\n") + "\n", changed


def split_top(text):
    """Split into (top-level lines, rest-as-is). Top level = before the first [section]."""
    lines = text.splitlines()
    for i, ln in enumerate(lines):
        if ln.lstrip().startswith("["):
            return lines[:i], lines[i:]
    return lines, []


def from_toml_str(s):
    """Reverse of toml_str: strip quotes and unescape backslashes."""
    s = s.strip()
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        return s[1:-1].replace("\\\\", "\\")
    return s


def catalog_is_valid(v):
    """A catalog pointer is valid if the file it names exists.

    The desktop app and the codex CLI share ~/.codex/config.toml. If the user
    already pointed model_catalog_json at their own (existing) catalog --
    e.g. for the CLI -- we must NOT hijack it. Only a missing or dangling
    pointer (stale copy of this folder, deleted file) gets re-pinned to ours.
    """
    return os.path.isfile(from_toml_str(v))


def main(argv):
    check_only = "--check" in argv
    quiet = "--quiet" in argv

    if not os.path.isfile(CATALOG):
        print(f"[config-fix] catalog not found: {CATALOG}", file=sys.stderr)
        return 2

    healed = ensure_files(quiet, check_only)
    if check_only:
        if healed:
            return 1
        if not os.path.isfile(CONFIG):
            return 2
        with open(CONFIG, "r", encoding="utf-8") as f:
            _, hooks_bad = normalize_hooks(f.read())
        if hooks_bad and not quiet:
            print("[config-fix] hooks section needs normalizing (string -> MatcherGroup)")
        return 1 if hooks_bad else 0
    if not os.path.isfile(CONFIG):
        print(f"[config-fix] cannot create {CONFIG}", file=sys.stderr)
        return 2

    with open(CONFIG, "r", encoding="utf-8") as f:
        raw = f.read()

    original, hooks_fixed = normalize_hooks(raw)
    if hooks_fixed and not quiet:
        print("[config-fix] normalized [hooks] (string -> MatcherGroup)")

    want = {"model_catalog_json": toml_str(CATALOG)}
    head, tail = split_top(original)

    found = {}
    new_head = []
    for ln in head:
        m = KEY_RE.match(ln)
        if m and m.group("k") in want:
            k = m.group("k")
            if k in found:
                continue  # keep first occurrence only (TOML forbids duplicates)
            found[k] = True
            if k == "model_catalog_json" and catalog_is_valid(m.group("v")):
                # user's own valid catalog (e.g. shared with the codex CLI) -- respect it
                new_head.append(ln)
                want.pop(k)
                if not quiet:
                    print(f"[config-fix] keeping existing model_catalog_json: {ln.strip()}")
            else:
                new_head.append(f"{k} = {want[k]}")
        else:
            new_head.append(ln)

    if "model_catalog_json" not in found:
        # must live at the very top, before any [section]
        new_head = [f"model_catalog_json = {want['model_catalog_json']}"] + new_head

    while new_head and not new_head[0].strip():
        new_head.pop(0)

    rebuilt = "\n".join(new_head + tail).rstrip("\n") + "\n"

    if rebuilt == original and not hooks_fixed:
        if not quiet and not healed:
            print("[config-fix] consistent, nothing to do")
        return 1 if healed else 0

    if check_only:
        print("[config-fix] needs fixing (run without --check)")
        return 1

    shutil.copyfile(CONFIG, CONFIG + ".bak")
    with open(CONFIG, "w", encoding="utf-8", newline="\n") as f:
        f.write(rebuilt)
    if not quiet:
        print("[config-fix] fixed (backup at config.toml.bak)")
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
