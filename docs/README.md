# Documentation index

- [setup.md](setup.md) — fresh-clone preparation, bootstrap, API key, user-space `subtitleme` install, artifacts/clean, usage.
- [architecture.md](architecture.md) — three independent commands (`generate`, `translate`, `mux`), pipeline stages, services, simplified caches.
- [providers.md](providers.md) — `AudioIntel`, `LlmBackend`, prompt/validation behavior, actual config.
- [audio-native.md](audio-native.md) — native audio stack (whisper.cpp + sherpa-onnx), C shim API, models, linking notes.
- [development.md](development.md) — local toolchain, build/test commands, gotchas, observed runs.
- [toy-run.md](toy-run.md) — toy-film RU→EN history: earlier combined-pipeline runs, 3:50–4:20 fix, current separated-command flow.

Project overview and commands: [../README.md](../README.md). Agent rules: [../AGENTS.md](../AGENTS.md).
