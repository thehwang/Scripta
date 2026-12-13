# Scripta CLI — installation for Agents

Skill ZIP does **not** ship binaries or models. The machine needs `scripta-cli` + Whisper weights (and Ollama for summaries).

## Recommended: one-line Skill runtime (no GUI)

```bash
curl -fsSL https://raw.githubusercontent.com/thehwang/Scripta/main/scripts/install-skill.sh | bash
```

Also shipped as `scripts/install-skill.sh` inside this skill (run after user confirms).

Installs:

| Component | Location |
|-----------|----------|
| `scripta-cli` | `~/Library/Application Support/Scripta/bin/scripta-cli` |
| `ggml-base.bin` | `~/Library/Application Support/Scripta/models/ggml-base.bin` |

Optional summaries:

```bash
curl -fsSL https://raw.githubusercontent.com/thehwang/Scripta/main/scripts/install-skill.sh | SCRIPTA_INSTALL_OLLAMA=1 bash
```

Pin a release: `SCRIPTA_VERSION=v3.4.12`. Local zip: `SCRIPTA_CLI_ZIP=/path/to/scripta-cli-macos.zip`.

Requires a GitHub Release asset named **`scripta-cli-macos.zip`** (produced by CI on tagged releases). Until that asset exists, the installer can fall back to a local `swift build -c release --product scripta-cli` checkout.

## App install (GUI + models + Ollama)

```bash
curl -fsSL https://raw.githubusercontent.com/thehwang/Scripta/main/scripts/install.sh | bash
```

Or download a release zip from https://github.com/thehwang/Scripta/releases and run `install.sh` inside it.

## Build CLI from source

```bash
cd /path/to/Scripta
swift build -c release --product scripta-cli
./scripts/scripta doctor --format json
```

| Env | Purpose |
|-----|---------|
| `SCRIPTA_CLI` | Absolute path to `scripta-cli` or wrapper |
| `SCRIPTA_ROOT` | Checkout root containing `scripts/scripta` |
| `SCRIPTA_BIN_DIR` | Directory containing built `scripta-cli` |
| `SCRIPTA_CLI_ZIP` | Local `scripta-cli-macos.zip` for install-skill.sh |
| `SCRIPTA_VERSION` | Release tag for download |

## Doctor checklist

```bash
scripta doctor --format json
# or: ~/Library/Application\ Support/Scripta/bin/scripta-cli doctor --format json
```

Expect:

- `whisper.present: true`
- `ollama.reachable: true` (needed for `summarize` / `process`)
- `status: ok` (or fix whatever `degraded` reports)

`transcribe` can work with Whisper alone; `summarize` / `process` need Ollama + a local model (default `qwen2.5:3b`).
