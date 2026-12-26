// ทดสอบ VISAI OpenSpeech โดยไม่ต้องใช้ไมค์ (build: ./build.sh --transcribe)
//   say -v Kanya --data-format=LEI16@16000 -o /tmp/t.wav "สวัสดีครับ"
//   ./transcribe [--lang th|en] [--no-punctuation] [--live] [--streaming] <โฟลเดอร์โมเดล> <libonnxruntime> /tmp/t.wav …
// --streaming ใช้โมเดล streaming (โฟลเดอร์ OpenSpeechStreaming)
// --live ป้อนเสียงทีละ 0.6 วินาทีและแสดงผลระหว่างทางเหมือนตอนพูดจริง

import Foundation

func fail(_ m: String) -> Never { FileHandle.standardError.write(Data((m + "\n").utf8)); exit(1) }

/// WAV 16 kHz mono, PCM 16-bit หรือ float 32-bit
func readWAV(_ path: String) -> [Float] {
    guard let raw = FileManager.default.contents(atPath: path) else { fail("Cannot read \(path)") }
    let d = [UInt8](raw)
    func u32(_ i: Int) -> Int { (0..<4).reduce(0) { $0 | Int(d[i + $1]) << (8 * $1) } }
    func u16(_ i: Int) -> Int { Int(d[i]) | Int(d[i + 1]) << 8 }
    var i = 12, bits = 0
    while i + 8 <= d.count {
        let id = String(decoding: d[i..<i + 4], as: UTF8.self), size = u32(i + 4), body = i + 8
        if id == "fmt " {
            bits = u16(body + 14)
            guard u16(body + 2) == 1, u32(body + 4) == 16000, bits == 16 || bits == 32 else {
                fail("\(path): need 16 kHz mono 16-bit PCM or 32-bit float")
            }
        } else if id == "data" {
            let end = min(d.count, body + size)
            return bits == 16
                ? stride(from: body, to: end - 1, by: 2).map { Float(Int16(bitPattern: UInt16(u16($0)))) / 32768 }
                : stride(from: body, to: end - 3, by: 4).map { Float(bitPattern: UInt32(u32($0))) }
        }
        i = body + size + size % 2
    }
    fail("\(path): not a WAV file")
}

var options = OpenSpeechOptions()
var live = false
var streaming = false
var args = Array(CommandLine.arguments.dropFirst())
while let a = args.first, a.hasPrefix("--") {
    args.removeFirst()
    switch a {
    case "--lang" where !args.isEmpty: options.language = args.removeFirst()
    case "--no-punctuation": options.punctuation = false
    case "--live": live = true
    case "--streaming": streaming = true
    default: fail("Unknown option \(a)")
    }
}
guard args.count >= 3 else { fail("usage: transcribe [options] <model dir> <libonnxruntime> <wav>…") }

do {
    var t = Date()
    if streaming {
        let model = try OpenSpeechStreamingModel(directory: URL(fileURLWithPath: args[0]), runtimeLibrary: args[1], threads: 2)
        FileHandle.standardError.write(Data(String(format: "loaded in %.2fs\n", Date().timeIntervalSince(t)).utf8))
        for path in args.dropFirst(2) {
            let audio = readWAV(path), stream = try OpenSpeechStream(model: model, options: options)
            t = Date()
            for start in stride(from: 0, to: audio.count, by: 1600) {
                let before = stream.text
                try stream.feed(Array(audio[start..<min(start + 1600, audio.count)]))
                if live, stream.text != before { print(String(format: "  %.1fs", Double(start + 1600) / 16000), stream.text) }
            }
            try stream.finish()
            print(String(format: "%@\t%.1fs\t%.2fs\t%@", (path as NSString).lastPathComponent,
                         Double(audio.count) / 16000, Date().timeIntervalSince(t), stream.text))
        }
        exit(0)
    }
    let model = try OpenSpeechModel(directory: URL(fileURLWithPath: args[0]), runtimeLibrary: args[1], threads: 4)
    FileHandle.standardError.write(Data(String(format: "loaded in %.2fs\n", Date().timeIntervalSince(t)).utf8))
    for path in args.dropFirst(2) {
        let audio = readWAV(path), utterance = OpenSpeechUtterance(options: options)
        if live {
            for start in stride(from: 0, to: audio.count, by: 9600) {
                utterance.append(Array(audio[start..<min(start + 9600, audio.count)]))
                if let r = try utterance.transcribe(with: model) { print("  …", r.text, r.boundaries) }
            }
        } else {
            utterance.append(audio)
        }
        t = Date()
        let text = try utterance.transcribe(with: model)?.text ?? ""
        print(String(format: "%@\t%.1fs\t%.2fs\t%@", (path as NSString).lastPathComponent,
                     Double(audio.count) / 16000, Date().timeIntervalSince(t), text))
    }
} catch {
    fail(error.localizedDescription)
}
