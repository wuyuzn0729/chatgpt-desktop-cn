# chatgpt-desktop-cn

Launcher for the **ChatGPT desktop app (Microsoft Store, MSIX package `OpenAI.Codex`)** that does three things:

1. **Persistent Chinese UI** — the desktop app has no official language setting; this keeps it Chinese across restarts.
2. **Custom model provider** — use any OpenAI-compatible API (DeepSeek template included) instead of ChatGPT models, with the context-window ring and the reasoning-effort slider fully working.
3. **Fast startup** — cuts cold start from ~37s to ~12s on networks where OpenAI domains are DNS-poisoned into black holes.

> ⚠️ **Not for the codex CLI.** This patches the *desktop app* only. Also: it flips an unofficial feature flag and uses `config.toml` private fields — both may break on any app update. Use at your own risk (see [Disclaimer](#disclaimer)).
>
> Verified against the app builds of **2026-11** and **26.1201.5006.0** (2026-12): persistent Chinese UI, custom catalog loading (model picker + context ring) and the startup fix all confirmed working. Newer builds may behave differently.
>
> **Heads-up if you also use the codex CLI:** the desktop app and the CLI share `~/.codex/config.toml`. The healer below never overwrites an existing *valid* `model_catalog_json` pointer — but the very first run (fresh config) will set it to this folder's catalog, which then applies to both apps. Keep separate `config.toml` backups if you care.

## How to use

1. Install the ChatGPT/Codex desktop app from the Microsoft Store, and Python 3 (`python --version`).
2. Clone / download this folder anywhere (keep the files together).
3. Edit `C:\Users\<you>\.codex\config.toml` — or just copy `config.example.toml` there — and fill in your API key. **The first launch rebuilds this file for you** if it's missing.
4. Double-click `Start-ChatGPT-CN.bat`. After ~10-15s the UI is Chinese and the model list contains DeepSeek.

Tip: right-click the .bat → Send to → Desktop shortcut.

## How it works

### 1. Persistent Chinese

Chinese is gated behind `enable_i18n` in a statsig experiment layer (`72216192`). **The server rollout overrides the local cache**, so "cache-only" patches (the PowerShell trick circulating online) get reverted as soon as you're online:

| State | runtime `enable_i18n` | UI |
|:--|:--|:--|
| cache patched, online | `null` (server wins) | English |
| rollout blocked + cache patched | `true` | Chinese |

The launcher starts the app with `--host-rules="MAP api.oaistatsig.com 127.0.0.1:9, ..."` (process-scoped, no hosts file, no admin), then seeds the cache over the CDP debug port and reloads.

The switch gets reset by: Store app updates, logout/account switch. Re-run the .bat.

### 2. Custom provider + the context ring

`~/.codex/config.toml` defines a `[model_providers.*]` section pointing at your API, and `model-catalog.json` (private `model_catalog_json` field) defines what the model picker shows. DeepSeek entries are included as a template.

The **context ring** next to the input box only appears when the catalog entry carries `max_context_window`. Without it the ring silently disappears:

```json
"max_context_window": 128000
```

The ring's tooltip reads like "17k used of 950k": the denominator is the window times `effective_context_window_percent` (default 95) — a safety margin for output tokens and auto-compaction. Setting it to 100 is possible but not recommended: you lose compaction headroom and the upstream will 400 at the boundary.

The **reasoning slider** exposes exactly 4 steps for third-party providers (`low/medium/high/xhigh`) regardless of how many the catalog declares — listing all 8 is safe, it renders as 4.

Three hard-won config rules:

1. `model` / `model_provider` / `model_catalog_json` **must be at the very top of the file**, above any `[section]`. Written after one, they attach to that section and are silently ignored.
2. The API key **must be inlined** as `experimental_bearer_token`. `env_key` doesn't work: the GUI is Appx-activated and inherits no environment variables.
3. `model_catalog_json` is picky (private snake_case schema; one missing required field and the whole app fails to start). Required fields: `slug / display_name / description / default_reasoning_level / supported_reasoning_levels[{effort,description}] / shell_type / visibility / supported_in_api / priority / support_verbosity / truncation_policy{mode:bytes|tokens, limit} / experimental_supported_tools / base_instructions`. To add a model, copy an existing entry and change the slug. The catalog is read at startup — restart the app after editing.

### 3. Fast startup

Slow startup is not "the app is heavy": on networks with DNS poisoning, blocked domains resolve to black-hole IPs where **TCP handshakes hang until timeout (~6s each)**, and the app probes several in parallel at boot — tens of seconds of white screen. Offline start is *fast*; that's the tell.

Measured (same machine, same moment):

| Domain | DNS | TCP connect | Verdict |
|:--|--:|--:|:--|
| `api.oaistatsig.com` | 0.05s | 0.07s | Cloudflare fine; blocked only so the local Chinese cache wins |
| `chatgpt.com` | 0.05s | **6.01s timeout** | black hole |
| `api.openai.com` | 0.05s | **6.01s timeout** | black hole (models go through your provider) |
| `api.chatgpt.com` / `ab.chatgpt.com` | ~0.05s | **~6s timeout** | black hole |
| `desktop.chatgpt.com` | 0.06s | **6.00s timeout** | black hole (update check; Store handles updates) |
| `cdn.oaistatic.com` / `persistent.oaistatic.com` | 0.05s | 0.07s | **must stay reachable — blocking blanks the UI** |

`--host-rules` maps them to `127.0.0.1:9` (instant ECONNREFUSED): **37s → 12s measured**. Add your own extra domains in `blocked-hosts.txt`; never add the static/CDN ones.

## Troubleshooting

| Symptom | Cause | Fix |
|:--|:--|:--|
| "Failed to load ChatGPT config … invalid type: string …, expected a sequence" | `[hooks]` written in the old single-string format; current builds require the MatcherGroup structure | Run the launcher once (`codex-config-fix.py` normalizes it). Correct form: `[[hooks.UserPromptSubmit]]` / `matcher = "*"` / `[[hooks.UserPromptSubmit.hooks]]` / `type = "command"` / `command = "..."` |
| Model list shrinks / ring disappears / slider shows only 2 steps | `model_catalog_json` in `~/.codex/config.toml` points somewhere stale (dangling) | `python codex-config-fix.py` re-pins it to this folder's catalog. Note: a pointer at an *existing* catalog is deliberately kept as-is (you may have set your own) |
| Stuck on "Sign in to ChatGPT" after reinstall | Reinstall wiped `~/.codex` (both `config.toml` and `auth.json`); apikey mode relies on `auth.json` existing | Just run the .bat — it rebuilds both |
| Chinese reverts to English | Store update or logout | Re-run the .bat |
| Model requests fail | Wrong key, wrong `wire_api`, or unreachable upstream | Check `config.toml`; try the key with `curl` directly |

Hooks events you can use: `PreModelRequest` / `PostModelRequest` / `PreToolUse` / `PermissionRequest` / `PostToolUse` / `PreCompact` / `PostCompact` / `SessionStart` / `SessionEnd` / `UserPromptSubmit` / `SubagentStart` / `SubagentStop` / `Stop`.

## Files

| File | Purpose |
|:--|:--|
| `Start-ChatGPT-CN.bat` | The only entry point: run this after each boot |
| `start-chatgpt-cn.ps1` | Main logic: config self-heal → kill old processes → Appx activation with `--host-rules` → CDP cache patch |
| `codex-config-fix.py` | config.toml healer: rebuilds if missing, re-pins a *missing/dangling* `model_catalog_json` (existing valid pointers are respected — the desktop app and the codex CLI share this file), normalizes `[hooks]` (idempotent, `--check` supported) |
| `model-catalog.json` | Model picker entries (DeepSeek templates, all with `max_context_window`) |
| `config.example.toml` | Copy to `~/.codex/config.toml` and add your key |
| `blocked-hosts.txt` | Extra black-holed domains (one per line) |

## Disclaimer

- This flips an **unofficial feature flag** for i18n; translation coverage depends on the app build and some strings may remain English.
- Using third-party providers via `config.toml` private fields is **not supported by OpenAI**; ToS risk and breakage-on-update risk are yours.
- Nothing here logs or transmits your API key anywhere; the key lives only in `~/.codex/config.toml` (plaintext — don't sync that folder to public places).

## License

MIT — see [LICENSE](LICENSE).
