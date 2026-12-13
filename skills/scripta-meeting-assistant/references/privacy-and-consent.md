# Privacy and consent (Scripta Skill)

## What Scripta guarantees

When using the local `scripta` CLI via this skill:

- Audio and transcripts are processed **on the user's Mac** (whisper.cpp + Ollama localhost).
- CLI JSON includes `"privacy": { "audio_uploaded": false, "transcript_uploaded": false }` for Scripta's own pipeline.
- This skill must **not** send meeting audio, transcripts, or summaries to third-party upload APIs, pastebins, or unrelated tools.

## What this does **not** mean

- It does **not** mean the entire Agent chat session stays offline. The host Agent product may still send conversation text to its own model provider.
- Prefer citing **file paths** over dumping full transcripts into the chat when possible.

## Consent and recordings

- Only process files the user explicitly supplied.
- Do not start microphone or screen recording from this skill.
- If the user later asks about recording others, remind them to obtain any legally required consent; the CLI MVP does not record.

## Overwrite and deletion

- Default: refuse to overwrite existing outputs (exit `6`) unless the user confirms `--overwrite`.
- Session **delete** is out of skill scope.
