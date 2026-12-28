# MacPTTT (Mac Push Talk to Text)

macOS menu-bar app: push-to-talk Thai/English dictation (hold a configurable key, default Left Option; text is typed while speaking) using the built-in Speech framework (SFSpeechRecognizer, th-TH). No start/stop sounds. App: Sources/main.swift. Default engine is VISAI OpenSpeech once its model is downloaded (offered at first launch); macOS Speech is the fallback and the other choice. OpenSpeech code: Sources/OpenSpeech.swift (Foundation + ONNX Runtime C API only, so it also compiles and runs on Linux); ONNX Runtime is downloaded to vendor/ by build.sh, bundled in Contents/Frameworks and loaded with dlopen on first use (needs macOS 13.4). Build: ./build.sh (swiftc + codesign), ./build.sh --install copies to /Applications.

Status: builds cleanly; Thai + English (auto-detect), on-device by default (offline); optional Apple-server fallback for languages with no on-device model (Settings.allowCloud, off by default), configurable hotkey (cancels if used as a shortcut), waveform overlay, types while speaking (LiveTyper), Thai voice commands (VoiceCommands), launch at login (SMAppService), app icon from Tools/make-icon.swift. ./build.sh --dist makes a universal DMG in dist/

OpenSpeech model files (OpenSpeechStore in main.swift: pinned revisions + SHA-256) go to ~/Library/Application Support/MacPTTT/OpenSpeechStreaming. It is the streaming model (append-only text, int8). The offline model was tried and removed: re-running it for live text was slow, used too much CPU and kept rewriting words. Test it with `./build.sh --transcribe` and `say -v Kanya --data-format=LEI16@16000 -o /tmp/t.wav "..."`; `--live` shows the partial results.

Testing without a mic: generate Thai speech with `say -v Kanya "..." -o /tmp/t.aiff` (check `say -v '?' | grep th_TH` for the voice name), and test transcription with a small separate Swift script using SFSpeechURLRecognitionRequest + th-TH. Report whether supportsOnDeviceRecognition is true for th-TH on this Mac.

The user must grant Microphone, Speech Recognition and Accessibility permissions themselves; ask them when needed. `./build.sh --setup-signing` (once, by the user) creates a self-signed "MacPTTT Self-Signed" certificate that later builds use, so permissions survive rebuilds; without it signing is ad-hoc and Accessibility must be re-granted after each rebuild.

## Agent skills

### Issue tracker

Issues live in GitHub Issues for matee-w/macpttt (via the `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default vocabulary: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: `GLOSSARY.md` + `docs/adr/` at the repo root (created lazily). See `docs/agents/domain.md`.
