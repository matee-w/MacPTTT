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

## กฎการทำงาน: โค้ดอยู่บนคลาวด์ build บนเครื่อง local

GitHub เป็นที่เก็บโค้ดหลัก โฟลเดอร์ใน cloud session กับโฟลเดอร์บนเครื่อง local เป็นคนละชุด และไม่ sync กันเอง

### คำสั่งของโปรเจกต์

- Build: `./build.sh` (ต้องรันบน macOS)
- Test: ยังไม่มี automated test ให้ถือว่า build ผ่านคือเกณฑ์ขั้นต่ำ
- ใช้ `./build.sh --install` เฉพาะเมื่อผู้ใช้สั่ง เพราะจะปิดแอปที่รันอยู่และแทนที่ตัวใน /Applications

### ขั้นตอนเมื่อทำงานจาก cloud session

1. แก้โค้ดใน cloud session เท่านั้น ไม่แก้ในโฟลเดอร์บนเครื่อง local
2. commit แล้ว push ขึ้น branch ของงานนั้น ไม่ push ตรงเข้า `main`
3. ในโฟลเดอร์ local รัน `git status` ก่อน ถ้ามีงานค้างที่ยังไม่ commit ให้หยุดถามผู้ใช้ ห้าม stash หรือลบเอง
4. ในโฟลเดอร์ local รัน `git fetch` สลับไป branch เดียวกัน แล้วรัน `git pull --ff-only`
5. ตรวจว่า `git rev-parse HEAD` ของทั้งสองฝั่งตรงกันก่อน build
6. build และ test บนเครื่อง local เท่านั้น
7. ถ้าไม่ผ่าน ให้อ่าน error กลับไปแก้ที่ cloud แล้วเริ่มจากข้อ 2 ใหม่ ถ้าติด error เดิมครบ 3 รอบ ให้หยุดแล้วสรุปให้ผู้ใช้

ถ้า session รันอยู่บนเครื่อง local เอง ให้แก้และ build ในโฟลเดอร์นั้นได้เลย แล้ว commit และ push เมื่อเสร็จ

### ถ้าเชื่อมเครื่อง local ไม่ได้

- แจ้งผู้ใช้ให้ตรวจว่าเปิด Claude Desktop อยู่ ไม่ build บนคลาวด์แทนโดยไม่บอก
- push งานขึ้น branch ไว้ก่อน และบอกให้ชัดว่ายังไม่ได้ build

### ข้อห้าม

- ห้ามจบงานโดยมีโค้ดที่ยังไม่ได้ push เพราะไฟล์ที่อยู่แค่บน VM อาจหาย
- ห้าม commit ผลลัพธ์จากการ build, ไฟล์ `.env`, key หรือ token
- ห้ามเปิดอ่านหรือแสดงค่าใน `.env`
- ห้าม force push
- ห้ามอ่านหรือแก้ไฟล์นอกโฟลเดอร์โปรเจกต์บนเครื่อง local ถ้าผู้ใช้ไม่ได้สั่ง

### รายงานเมื่อเสร็จ

บอกชื่อ branch, commit ที่ใช้ build, ผล build และ test
