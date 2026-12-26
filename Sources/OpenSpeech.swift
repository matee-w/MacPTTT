// VISAI OpenSpeech (https://huggingface.co/VISAI-AI/visai-openspeech-offline-flash-preview)
// รันบนเครื่องด้วย ONNX Runtime: encoder (รับเสียงดิบ 16 kHz) → cross_kv → decoder ทีละ token แบบ greedy
// encoder ใช้ fp32: รุ่น int8 เล็กกว่ามากแต่ถอดเสียงเบาเพี้ยน · decoder int8 แม่นเท่า fp32
// ไฟล์นี้ใช้แค่ Foundation จึงทดสอบแยกจากแอปได้ — ดู Tools/transcribe/main.swift

import Foundation
import COnnxRuntime

struct OpenSpeechError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - ONNX Runtime

/// ห่อ C API ของ ONNX Runtime · โหลดไลบรารีตอนใช้ครั้งแรกเท่านั้น (ต้องใช้ macOS 13.4+ แต่ตัวแอปรองรับ 13.0)
final class OrtRuntime {
    let api: UnsafePointer<OrtApi>
    fileprivate let env: OpaquePointer
    fileprivate let allocator: UnsafeMutablePointer<OrtAllocator>

    init(libraryPath: String) throws {
        guard let lib = dlopen(libraryPath, RTLD_NOW | RTLD_LOCAL), let sym = dlsym(lib, "OrtGetApiBase") else {
            throw OpenSpeechError("Cannot load ONNX Runtime: " + (dlerror().map { String(cString: $0) } ?? libraryPath))
        }
        typealias GetBase = @convention(c) () -> UnsafePointer<OrtApiBase>?
        guard let base = unsafeBitCast(sym, to: GetBase.self)(),
              let api = base.pointee.GetApi(UInt32(ORT_API_VERSION)) else {
            throw OpenSpeechError("ONNX Runtime version mismatch")
        }
        self.api = api
        var env: OpaquePointer?
        try OrtRuntime.check(api, api.pointee.CreateEnv(ORT_LOGGING_LEVEL_ERROR, "MacPTTT", &env))
        self.env = env!
        var allocator: UnsafeMutablePointer<OrtAllocator>?
        try OrtRuntime.check(api, api.pointee.GetAllocatorWithDefaultOptions(&allocator))
        self.allocator = allocator!
    }

    fileprivate func check(_ status: OpaquePointer?) throws { try OrtRuntime.check(api, status) }

    private static func check(_ api: UnsafePointer<OrtApi>, _ status: OpaquePointer?) throws {
        guard let status else { return }
        defer { api.pointee.ReleaseStatus(status) }
        throw OpenSpeechError("ONNX Runtime: " + (api.pointee.GetErrorMessage(status).map { String(cString: $0) } ?? "unknown error"))
    }
}

final class OrtTensor {
    fileprivate let value: OpaquePointer
    private let rt: OrtRuntime

    fileprivate init(_ rt: OrtRuntime, value: OpaquePointer) { self.rt = rt; self.value = value }

    convenience init(_ rt: OrtRuntime, floats: [Float], shape: [Int64]) throws {
        try self.init(rt, floats, shape, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT)
    }

    convenience init(_ rt: OrtRuntime, ints: [Int64], shape: [Int64]) throws {
        try self.init(rt, ints, shape, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64)
    }

    private convenience init<T>(_ rt: OrtRuntime, _ data: [T], _ shape: [Int64],
                                _ type: ONNXTensorElementDataType) throws {
        var v: OpaquePointer?
        try rt.check(rt.api.pointee.CreateTensorAsOrtValue(rt.allocator, shape, shape.count, type, &v))
        self.init(rt, value: v!)
        guard !data.isEmpty else { return }
        let dst = try pointer()
        data.withUnsafeBytes { dst.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }

    deinit { rt.api.pointee.ReleaseValue(value) }

    private func pointer() throws -> UnsafeMutableRawPointer {
        var p: UnsafeMutableRawPointer?
        try rt.check(rt.api.pointee.GetTensorMutableData(value, &p))
        return p!
    }

    /// ค่าแรกของ tensor ชนิด int64
    func firstInt() throws -> Int { Int(try pointer().load(as: Int64.self)) }
}

final class OrtSession {
    private let rt: OrtRuntime
    private let session: OpaquePointer

    init(_ rt: OrtRuntime, path: String, threads: Int) throws {
        self.rt = rt
        var options: OpaquePointer?
        try rt.check(rt.api.pointee.CreateSessionOptions(&options))
        defer { rt.api.pointee.ReleaseSessionOptions(options) }
        try rt.check(rt.api.pointee.SetIntraOpNumThreads(options, Int32(threads)))
        try rt.check(rt.api.pointee.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
        var s: OpaquePointer?
        try rt.check(rt.api.pointee.CreateSession(rt.env, path, options, &s))
        session = s!
    }

    deinit { rt.api.pointee.ReleaseSession(session) }

    func run(_ inputs: [(String, OrtTensor)], outputs: [String]) throws -> [OrtTensor] {
        let inNames = inputs.map { strdup($0.0) }, outNames = outputs.map { strdup($0) }
        defer { (inNames + outNames).forEach { free($0) } }
        let inPtrs = inNames.map { UnsafePointer<CChar>($0) }, outPtrs = outNames.map { UnsafePointer<CChar>($0) }
        let values: [OpaquePointer?] = inputs.map { $0.1.value }
        var results = [OpaquePointer?](repeating: nil, count: outputs.count)
        let status = withExtendedLifetime(inputs) {
            rt.api.pointee.Run(session, nil, inPtrs, values, values.count, outPtrs, outPtrs.count, &results)
        }
        try rt.check(status)
        return results.map { OrtTensor(rt, value: $0!) }
    }
}

// MARK: - Tokenizer

/// อ่านเฉพาะรายการ piece จากไฟล์ SentencePiece (protobuf) — ใช้แปลง token → ข้อความเท่านั้น
struct OpenSpeechTokenizer {
    private let pieces: [[UInt8]]

    init(contentsOf url: URL) throws {
        let d = [UInt8](try Data(contentsOf: url))
        var pieces: [[UInt8]] = []
        var i = 0
        func varint() throws -> Int {
            var value: UInt64 = 0, shift: UInt64 = 0
            while i < d.count, shift < 64 {
                let b = d[i]; i += 1
                value |= UInt64(b & 0x7f) << shift
                if b & 0x80 == 0 { return Int(truncatingIfNeeded: value) }
                shift += 7
            }
            throw OpenSpeechError("Bad tokenizer file")
        }
        /// อ่าน field ถัดไป คืน (หมายเลข, ช่วง byte ถ้าเป็น length-delimited)
        func field(end: Int) throws -> (Int, Range<Int>?) {
            let key = try varint()
            var body: Range<Int>?
            switch key & 7 {
            case 0: _ = try varint()
            case 1: i += 8
            case 5: i += 4
            case 2:
                let n = try varint()
                guard n >= 0, n <= end - i else { throw OpenSpeechError("Bad tokenizer file") }
                body = i..<(i + n)
                i += n
            default: throw OpenSpeechError("Bad tokenizer file")
            }
            guard i <= end else { throw OpenSpeechError("Bad tokenizer file") }
            return (key >> 3, body)
        }
        while i < d.count {
            guard case (1, let message?) = try field(end: d.count) else { continue } // ModelProto.pieces
            let next = i
            i = message.lowerBound
            var piece: [UInt8] = []
            while i < message.upperBound {
                if case (1, let text?) = try field(end: message.upperBound) { piece = Array(d[text]) }
            }
            i = next
            pieces.append(OpenSpeechTokenizer.bytes(of: piece))
        }
        guard !pieces.isEmpty else { throw OpenSpeechError("Bad tokenizer file") }
        self.pieces = pieces
    }

    /// "<0xE0>" = byte เดี่ยว · "▁" = ช่องว่าง
    private static func bytes(of piece: [UInt8]) -> [UInt8] {
        let s = String(decoding: piece, as: UTF8.self)
        if s.count == 6, s.hasPrefix("<0x"), s.hasSuffix(">"), let b = UInt8(s.dropFirst(3).dropLast(), radix: 16) {
            return [b]
        }
        return Array(s.replacingOccurrences(of: "\u{2581}", with: " ").utf8)
    }

    /// ข้อความ + ตำแหน่งท้าย token ทุกตัวยกเว้นตัวสุดท้าย (นับเป็น Character)
    func decode(_ tokens: [Int]) -> (text: String, boundaries: [Int]) {
        var bytes: [UInt8] = []
        var ends: [Int] = []
        for t in tokens where OpenSpeechModel.isText(t) && t < pieces.count {
            bytes += pieces[t]
            ends.append(bytes.count)
        }
        let start = bytes.firstIndex { $0 != 0x20 } ?? bytes.count
        let text = String(decoding: bytes[start...], as: UTF8.self)
        // นับ Character สะสมครั้งเดียว: แปลง byte offset → จำนวน Character (ท้าย token กลางตัวอักษรไม่ใช้)
        var charCount: [Int: Int] = [:]
        var offset = start
        for (n, c) in text.enumerated() {
            offset += c.utf8.count
            charCount[offset] = n + 1
        }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let boundaries = ends.dropLast().compactMap { charCount[$0] }.filter { $0 <= trimmed.count }
        return (trimmed, boundaries)
    }
}

// MARK: - Model

struct OpenSpeechOptions {
    /// "th", "en" หรือ nil = ให้โมเดลตรวจเอง
    var language: String?
    var punctuation = true
}

final class OpenSpeechModel {
    static let sampleRate = 16000
    static let files = (encoder: "encoder5.fp32.onnx", cross: "cross_kv3.int8.onnx",
                        decoder: "dec_lean_argmax.int8.onnx", tokenizer: "tokenizer.model")

    // ค่าจาก spec.json ของโมเดล
    private static let layers = 6, heads: Int64 = 12, headDim: Int64 = 64
    private static let maxPromptPos = 64, maxNewTokens = 448
    private static let eot = 3
    static func isText(_ id: Int) -> Bool { (256..<512).contains(id) || id >= 888 }

    private let rt: OrtRuntime
    private let encoder: OrtSession
    private let cross: OrtSession
    private let decoder: OrtSession
    private let tokenizer: OpenSpeechTokenizer

    init(directory: URL, runtimeLibrary: String, threads: Int) throws {
        func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
        tokenizer = try OpenSpeechTokenizer(contentsOf: directory.appendingPathComponent(Self.files.tokenizer))
        rt = try OrtRuntime(libraryPath: runtimeLibrary)
        encoder = try OrtSession(rt, path: path(Self.files.encoder), threads: threads)
        cross = try OrtSession(rt, path: path(Self.files.cross), threads: threads)
        decoder = try OrtSession(rt, path: path(Self.files.decoder), threads: threads)
    }

    private static func prompt(_ o: OpenSpeechOptions) -> [Int] {
        let language: [Int]
        switch o.language {
        case "th": language = [18]
        case "en": language = [19]
        default: language = []
        }
        // sot, ภาษา, transcribe, itn (เขียนตัวเลขเป็นเลข), pnc/nopnc, notimestamps, nospeakerchange
        return [2] + language + [12, 13, o.punctuation ? 15 : 16, 7, 9]
    }

    /// ถอดเสียง 16 kHz mono ไม่เกิน 30 วินาที · คืน nil ถ้าถูกยกเลิก
    func transcribe(_ audio: [Float], options: OpenSpeechOptions,
                    isCancelled: () -> Bool = { false }) throws -> (text: String, boundaries: [Int])? {
        guard audio.count >= Self.sampleRate / 10 else { return ("", []) }
        let encoded = try encoder.run([
            ("audio", OrtTensor(rt, floats: audio, shape: [1, Int64(audio.count)])),
            ("audio_lens", OrtTensor(rt, ints: [Int64(audio.count)], shape: [1])),
        ], outputs: ["enc", "enc_lens"])
        if isCancelled() { return nil }

        let range = 0..<Self.layers
        let crossNames = range.map { "cross_k\($0)" } + range.map { "cross_v\($0)" } + ["cross_add"]
        let crossValues = try cross.run([("enc", encoded[0]), ("enc_lens", encoded[1])], outputs: crossNames)
        let crossInputs = Array(zip(crossNames, crossValues))
        // กันโมเดลพูดวนซ้ำ: เสียงสั้นไม่ควรได้ token มากเกินจริง
        let limit = min(Self.maxNewTokens, 24 + audio.count * 20 / Self.sampleRate)

        guard let tokens = try decode(crossInputs, options, limit: limit, isCancelled: isCancelled) else { return nil }
        let result = tokenizer.decode(tokens)
        // เสียงสั้นมากบางครั้งถูกตรวจเป็นภาษาจีน ซึ่งแอปไม่รองรับ — ถอดใหม่เป็นภาษาไทย
        if options.language == nil, result.text.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
            var thai = options
            thai.language = "th"
            return try decode(crossInputs, thai, limit: limit, isCancelled: isCancelled).map(tokenizer.decode)
        }
        return result
    }

    private func decode(_ crossInputs: [(String, OrtTensor)], _ options: OpenSpeechOptions, limit: Int,
                        isCancelled: () -> Bool) throws -> [Int]? {
        let range = 0..<Self.layers
        let pastNames = range.map { "past_k\($0)" } + range.map { "past_v\($0)" }
        let outNames = ["next_ids"] + range.map { "present_k\($0)" } + range.map { "present_v\($0)" }
        var past = try pastNames.map { _ in try OrtTensor(rt, floats: [], shape: [1, Self.heads, 0, Self.headDim]) }

        func step(_ token: Int, position: Int) throws -> Int {
            let out = try decoder.run([
                ("tokens", OrtTensor(rt, ints: [Int64(token)], shape: [1, 1])),
                ("pos", OrtTensor(rt, ints: [Int64(position)], shape: [1])),
            ] + Array(zip(pastNames, past)) + crossInputs, outputs: outNames)
            past = Array(out.dropFirst())
            return try out[0].firstInt()
        }

        var next = Self.eot
        for (i, token) in Self.prompt(options).enumerated() { next = try step(token, position: i) }
        var tokens: [Int] = []
        while next != Self.eot, tokens.count < limit {
            if isCancelled() { return nil }
            tokens.append(next)
            next = try step(next, position: Self.maxPromptPos + tokens.count - 1)
        }
        return tokens
    }
}

// MARK: - Audio

enum OpenSpeechAudio {
    static let maxWindow = 30 * OpenSpeechModel.sampleRate
    private static let minWindow = 20 * OpenSpeechModel.sampleRate
    private static let frame = OpenSpeechModel.sampleRate / 50 // 20 ms

    private static func energies(_ audio: ArraySlice<Float>) -> [Float] {
        stride(from: audio.startIndex, to: audio.endIndex, by: frame).map { start in
            let s = audio[start..<min(start + frame, audio.endIndex)]
            return s.reduce(0) { $0 + $1 * $1 } / Float(s.count)
        }
    }

    /// จุดตัดเสียงที่ยาวเกิน 30 วินาที: ช่วง 200 ms ที่เงียบที่สุดระหว่างวินาทีที่ 20–30
    static func cut(_ audio: [Float]) -> Int {
        let e = energies(audio[minWindow..<maxWindow]), n = 10
        var sum = e[..<n].reduce(0, +), best = sum, at = 0
        for i in 1...(e.count - n) {
            sum += e[i + n - 1] - e[i - 1]
            if sum < best { best = sum; at = i }
        }
        return minWindow + (at + n / 2) * frame
    }
}

/// สะสมเสียงของการพูดหนึ่งครั้ง · ถอดซ้ำเฉพาะช่วงท้าย (≤ 30 วินาที) ส่วนก่อนหน้านั้นถอดครั้งเดียวแล้วเก็บข้อความไว้
/// append เรียกจาก thread ใดก็ได้ · transcribe ต้องเรียกทีละครั้ง (คิวเดียว)
final class OpenSpeechUtterance {
    private let options: OpenSpeechOptions
    private let lock = NSLock()
    private var samples: [Float] = []
    private var closed = (text: "", boundaries: [Int]())

    init(options: OpenSpeechOptions) { self.options = options }

    func append(_ s: [Float]) { lock.lock(); samples += s; lock.unlock() }

    private func snapshot() -> [Float] { lock.lock(); defer { lock.unlock() }; return samples }

    func transcribe(with model: OpenSpeechModel,
                    isCancelled: () -> Bool = { false }) throws -> (text: String, boundaries: [Int])? {
        var audio = snapshot()
        while audio.count > OpenSpeechAudio.maxWindow {
            let cut = OpenSpeechAudio.cut(audio)
            guard let part = try model.transcribe(Array(audio[..<cut]), options: options, isCancelled: isCancelled)
            else { return nil }
            closed = Self.join(closed, part)
            lock.lock(); samples.removeFirst(cut); lock.unlock()
            audio = snapshot()
        }
        guard let open = try model.transcribe(audio, options: options, isCancelled: isCancelled) else { return nil }
        return Self.join(closed, open)
    }

    static func join(_ a: (text: String, boundaries: [Int]),
                     _ b: (text: String, boundaries: [Int])) -> (text: String, boundaries: [Int]) {
        if a.text.isEmpty { return b }
        if b.text.isEmpty { return a }
        let offset = a.text.count + 1
        return (a.text + " " + b.text, a.boundaries + [a.text.count, offset] + b.boundaries.map { $0 + offset })
    }
}
