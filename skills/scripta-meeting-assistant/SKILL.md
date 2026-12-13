---
name: scripta-meeting-assistant
description: >-
  Transcribe and summarize local meeting audio with Scripta's on-device CLI
  (whisper.cpp + Ollama). List/export Final transcripts from ScriptaScripts.
  Use when the user provides a local audio or transcript path, asks to process
  a meeting recording, run scripta doctor/process/session, or work with Scripta
  history — not for live capture or cloud ASR.
---

# Scripta Meeting Assistant

Thin orchestration over the local `scripta` CLI. **No engines in this skill** — transcription and summary run on the user's Mac only.

## Preconditions

1. Resolve the CLI (prefer this order):
   - `scripts/scripta-agent.sh` from this skill (same argv as `scripta`)
   - `~/Library/Application Support/Scripta/bin/scripta-cli` (install-skill.sh default)
   - Repo checkout: `scripts/scripta`, or `SCRIPTA_CLI` / `PATH`
2. Run **`scripta doctor --format json`** (via the wrapper) before first `transcribe` / `process` / `summarize`.
3. Only act on paths the **user explicitly provided** (or a `session id` from `session list`). Do not invent or scan for meeting files.

### If CLI or Whisper model is missing

Do **not** install silently.

1. Tell the user you need to download the official **scripta-cli** (Apple Silicon macOS) and **ggml-base.bin** (~142 MB) from GitHub / Hugging Face into `~/Library/Application Support/Scripta/`.
2. After they confirm, run the skill's installer (self-contained; downloads only those components):

```bash
bash scripts/install-skill.sh
# optional summaries: SCRIPTA_INSTALL_OLLAMA=1 bash scripts/install-skill.sh
```

Or the published one-liner (same script on `main`):

```bash
curl -fsSL https://raw.githubusercontent.com/thehwang/Scripta/main/scripts/install-skill.sh | bash
```

3. Re-run `doctor --format json`. Proceed only when `whisper.present` is true.
4. If `ollama.reachable` is false, `transcribe` / `session` may still work; for `summarize` / `process`, ask before `SCRIPTA_INSTALL_OLLAMA=1` or point at [references/installation.md](references/installation.md).

## Workflows

### A. New audio → transcript + summary

```bash
scripta doctor --format json
scripta process "<user-audio-path>" --output "<user-or-sibling-dir>"
# add --overwrite only after the user confirms replacing existing outputs
```

Prefer `process` over separate `transcribe` + `summarize` unless the user already has a transcript.

### B. Summarize an existing transcript

```bash
scripta summarize "<user-transcript.md|json>" --output "<dir>"
```

### C. Work with App history (Final archives only)

```bash
scripta session list [--limit N]
scripta session export "<id>" --output "<dir>"
# --include-audio only if the user asked for audio copies
```

`session list` only surfaces sessions with Final `transcript.md`. Live captions are never the archive.

## Hard rules

| Rule | Detail |
|------|--------|
| Local only | Do **not** upload audio, transcripts, or summaries to third-party APIs or unrelated tools. Scripta CLI keeps processing local (`privacy.audio_uploaded` / `transcript_uploaded` stay false). |
| Explicit paths | No home-directory or Documents crawls. No guessing meeting folders. |
| Overwrite | Default is no overwrite. Ask the user before passing `--overwrite`. |
| Install consent | Never run `install-skill.sh` or `curl \| bash` without user approval. |
| No live record | Do not try to start Scripta.app capture, ScreenCapture, or mic recording from this skill. |
| Failures | Trust **exit codes** + JSON on stdout. Do not invent success from stderr prose. |
| Privacy wording | "Scripta does not upload for transcription/summary" ≠ "the whole Agent chat never leaves the machine." See [references/privacy-and-consent.md](references/privacy-and-consent.md). |

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 2 | Invalid arguments |
| 3 | Dependency missing (Whisper model / Ollama) |
| 4 | Transcription / decode failure |
| 5 | Ollama failure |
| 6 | Path / permission / overwrite conflict |

## Output handling

- Prefer reporting **result file paths** from JSON (`transcript`, `summary`, `report`, session `folder`) rather than pasting full meeting text into chat.
- If the user needs content in-chat, quote sparingly and keep it in this conversation only — still no third-party tools.

## Out of scope

- Real-time dual-channel recording (App only)
- Deleting sessions
- Cloud ASR / cloud LLM for these files
- Bundling models or `scripta-cli` binaries inside this skill ZIP
