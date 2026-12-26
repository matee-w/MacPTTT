// VISAI OpenSpeech Streaming (https://huggingface.co/VISAI-AI/visai-openspeech-streaming-flash-preview)
// รันบนเครื่องด้วย ONNX Runtime — ประมวลผลเสียงแต่ละช่วง 0.4 วินาทีครั้งเดียว และไม่แก้คำที่ออกมาแล้ว
// ขั้นตอนตาม DecSession ใน speech_server/stream.py ของ visai-openspeech-inference-server (Apache 2.0)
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

    /// ค่า int64 / float ตัวแรกๆ ตามจำนวนที่ระบุ
    func ints(_ count: Int) throws -> [Int] {
        let p = try pointer().assumingMemoryBound(to: Int64.self)
        return (0..<count).map { Int(p[$0]) }
    }
    func floats(_ range: Range<Int>) throws -> [Float] {
        let p = try pointer().assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: p + range.lowerBound, count: range.count))
    }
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
        // thread ที่ว่างให้หลับ ไม่วนรองาน — ประหยัด CPU เมื่อรันถี่ๆ
        try rt.check(rt.api.pointee.AddSessionConfigEntry(options, "session.intra_op.allow_spinning", "0"))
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

    func decode(_ tokens: [Int]) -> String {
        // 256–511 = byte เดี่ยว · 888 ขึ้นไป = คำ · ที่เหลือเป็น token ควบคุม
        let bytes = tokens.filter { ((256..<512).contains($0) || $0 >= 888) && $0 < pieces.count }.flatMap { pieces[$0] }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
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
    static let files = (frontend: "frontend.fp32.onnx", encoder: "encoder_chunk_c5.int8.onnx",
                        cross: "dec_stream_cross.int8.onnx", decoder: "dec_stream_step.int8.onnx",
                        tokenizer: "tokenizer.model")

    fileprivate let rt: OrtRuntime
    fileprivate let frontend, encoder, cross, decoder: OrtSession
    fileprivate let tokenizer: OpenSpeechTokenizer

    init(directory: URL, runtimeLibrary: String, threads: Int) throws {
        func path(_ name: String) -> String { directory.appendingPathComponent(name).path }
        tokenizer = try OpenSpeechTokenizer(contentsOf: directory.appendingPathComponent(Self.files.tokenizer))
        rt = try OrtRuntime(libraryPath: runtimeLibrary)
        frontend = try OrtSession(rt, path: path(Self.files.frontend), threads: 1)
        encoder = try OrtSession(rt, path: path(Self.files.encoder), threads: threads)
        cross = try OrtSession(rt, path: path(Self.files.cross), threads: 1)
        decoder = try OrtSession(rt, path: path(Self.files.decoder), threads: threads)
    }
}

/// การพูดหนึ่งครั้ง — เรียกจากคิวเดียวเท่านั้น
final class OpenSpeechStream {
    private static let mels = 80, hop = 160, halfWindow = 256
    private static let chunkMels = 40                 // 0.4 วินาที = 5 encoder frame
    private static let layers = 6, heads = 12, headDim = 64
    private static let maxPromptPos = 64, lastPosition = 575, maxTokens = 448
    private static let eot = 3, wait = 37
    private static let endpointFrames = 8             // เงียบ 0.64 วินาที = จบประโยค
    private static let maxSegmentFrames = 375         // 30 วินาที
    private static let restartFrames = 4500           // 6 นาที: เริ่ม encoder ใหม่เมื่อจบประโยค (ตำแหน่งยาวเกินไม่แม่น)
    private static let stateShapes: [(String, [Int64])] = [
        ("sub0", [1, 1, 1, 80]), ("sub1", [1, 256, 1, 40]), ("sub2", [1, 256, 1, 20]),
        ("k_cache", [18, 1, 12, 70, 64]), ("v_cache", [18, 1, 12, 70, 64]), ("kv_len", []), ("conv", [18, 1, 4, 768]),
    ]
    private static let encoderOutputs = ["enc", "ctc_ids", "n_out"] + stateShapes.map { "new_" + $0.0 }
    private static let pastNames = ["k", "v"].flatMap { n in (0..<layers).map { "past_\(n)\($0)" } }
    private static let crossNames = ["k", "v"].flatMap { n in (0..<layers).map { "cross_\(n)\($0)" } }
    private static let decoderOutputs = ["next_ids"] + ["k", "v"].flatMap { n in (0..<layers).map { "present_\(n)\($0)" } }

    private let model: OpenSpeechModel
    private let prompt: [Int]

    // mel: เก็บเสียงเฉพาะส่วนที่ frame ถัดไปยังต้องใช้
    private var samples: [Float] = []
    private var firstSample = 0
    private var sampleCount = 0
    private var melCount = 0
    private var pendingMels: [Float] = []

    // encoder
    private var state: [(String, OrtTensor)] = []
    private var position = 0

    // decoder ของประโยคปัจจุบัน
    private var crossValues: [[Float]] = []           // ต่อ (k/v, layer, head)
    private var past: [OrtTensor] = []
    private var history: [Int] = []
    private var decoderPosition = 0
    private var tokens: [Int] = []
    private var segmentFrames = 0
    private var blankRun = 0
    private var heardSpeech = false
    private var closedText = ""

    init(model: OpenSpeechModel, options: OpenSpeechOptions) throws {
        self.model = model
        prompt = Self.prompt(options)
        try resetEncoder()
        try resetDecoder()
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

    /// ข้อความทั้งหมดถึงตอนนี้ — มีแต่ต่อท้าย ไม่แก้ของเดิม
    var text: String {
        var open = model.tokenizer.decode(tokens)
        while open.last == "\u{FFFD}" { open.removeLast() } // ตัวอักษรที่ยังมาไม่ครบ byte
        open.unicodeScalars.removeAll { (0x4E00...0x9FFF).contains($0.value) } // เสียงสั้นมากบางครั้งได้อักษรจีน
        return closedText.isEmpty ? open : open.isEmpty ? closedText : closedText + " " + open
    }

    func feed(_ audio: [Float]) throws {
        samples += audio
        sampleCount += audio.count
        guard sampleCount >= Self.halfWindow else { return }
        try addMels(upTo: (sampleCount - Self.halfWindow) / Self.hop + 1, last: false)
        // เก็บช่วงสุดท้ายไว้จนกว่าจะรู้ว่ามีเสียงต่อหรือไม่
        while pendingMels.count > Self.chunkMels * Self.mels { try runChunk(final: false) }
    }

    func finish() throws {
        guard sampleCount > 0 else { return }
        try addMels(upTo: sampleCount / Self.hop + 1, last: true)
        while pendingMels.count > Self.chunkMels * Self.mels { try runChunk(final: false) }
        if !pendingMels.isEmpty { try runChunk(final: true) }
    }

    private func addMels(upTo end: Int, last: Bool) throws {
        guard end > melCount else { return }
        // เริ่มก่อนหน้า 2 frame เพื่อให้ขอบหน้าต่างเหมือนคำนวณทั้งไฟล์
        let start = max(0, melCount - 2) * Self.hop
        var part = Array(samples[(start - firstSample)...])
        if !last { part = Array(part.prefix((end - 1) * Self.hop + Self.halfWindow - start)) }
        let mel = try model.frontend.run([
            ("audio", OrtTensor(model.rt, floats: part, shape: [1, Int64(part.count)])),
            ("audio_lens", OrtTensor(model.rt, ints: [Int64(part.count)], shape: [1])),
        ], outputs: ["mel"])[0]
        let skip = melCount - start / Self.hop
        pendingMels += try mel.floats(skip * Self.mels..<(skip + end - melCount) * Self.mels)
        melCount = end
        let keep = max(0, melCount - 2) * Self.hop
        samples.removeFirst(min(samples.count, keep - firstSample))
        firstSample = keep
    }

    private func resetEncoder() throws {
        position = 0
        state = try Self.stateShapes.map { name, shape in
            (name, name == "kv_len" ? try OrtTensor(model.rt, ints: [0], shape: shape)
                : try OrtTensor(model.rt, floats: [Float](repeating: 0, count: Int(shape.reduce(1, *))), shape: shape))
        }
    }

    private func resetDecoder() throws {
        crossValues = [[Float]](repeating: [], count: 2 * Self.layers * Self.heads)
        past = try Self.pastNames.map { _ in
            try OrtTensor(model.rt, floats: [], shape: [1, Int64(Self.heads), 0, Int64(Self.headDim)])
        }
        history = prompt
        decoderPosition = 0
        tokens = []
        segmentFrames = 0
        heardSpeech = false
    }

    private func runChunk(final: Bool) throws {
        let size = Self.chunkMels * Self.mels
        var mel = Array(pendingMels.prefix(size))
        pendingMels.removeFirst(mel.count)
        let valid = mel.count / Self.mels
        mel += [Float](repeating: 0, count: size - mel.count)

        let out = try model.encoder.run([
            ("mel", OrtTensor(model.rt, floats: mel, shape: [1, Int64(Self.chunkMels), Int64(Self.mels)])),
            ("n_valid", OrtTensor(model.rt, ints: [Int64(valid)], shape: [])),
            ("pos", OrtTensor(model.rt, ints: [Int64(position)], shape: [])),
        ] + state, outputs: Self.encoderOutputs)
        let frames = try out[2].firstInt()
        state = Array(zip(Self.stateShapes.map(\.0), out[3...]))
        position += frames
        segmentFrames += frames
        for id in try out[1].ints(frames) {
            blankRun = id == 0 ? blankRun + 1 : 0
            heardSpeech = heardSpeech || id != 0
        }
        try addCross(out[0], frames: frames)

        let endpoint = heardSpeech && blankRun >= Self.endpointFrames
        let close = final || endpoint || segmentFrames >= Self.maxSegmentFrames
        let ended = try decode(final: close)
        if close || ended {
            closedText = text
            try resetDecoder()
            if position >= Self.restartFrames { try resetEncoder() }
        }
    }

    private func addCross(_ encoded: OrtTensor, frames: Int) throws {
        guard frames > 0 else { return }
        let enc = try OrtTensor(model.rt, floats: encoded.floats(0..<frames * 768), shape: [1, Int64(frames), 768])
        let kv = try model.cross.run([("enc", enc), ("enc_lens", OrtTensor(model.rt, ints: [Int64(frames)], shape: [1]))],
                                     outputs: ["cross_k", "cross_v"]) // [layer, 1, head, frame, dim]
        let block = frames * Self.headDim, perTensor = Self.layers * Self.heads
        for (t, tensor) in kv.enumerated() {
            for i in 0..<perTensor { crossValues[t * perTensor + i] += try tensor.floats(i * block..<(i + 1) * block) }
        }
    }

    /// ถอดต่อจนโมเดลขอรอเสียงเพิ่ม · คืน true ถ้าประโยคจบเอง
    private func decode(final: Bool) throws -> Bool {
        let frames = crossValues[0].count / Self.headDim
        guard frames > 0 else { return false }
        let shape = [1, Int64(Self.heads), Int64(frames), Int64(Self.headDim)]
        let cross = try Self.crossNames.enumerated().map { i, name in
            (name, try OrtTensor(model.rt, floats: Array(crossValues[i * Self.heads..<(i + 1) * Self.heads].joined()),
                                 shape: shape))
        } + [("cross_add", try OrtTensor(model.rt, floats: [Float](repeating: 0, count: frames),
                                         shape: [1, 1, 1, Int64(frames)]))]
        while tokens.count < Self.maxTokens, decoderPosition < Self.lastPosition {
            let p = decoderPosition < prompt.count ? decoderPosition
                : min(Self.maxPromptPos + decoderPosition - prompt.count, Self.lastPosition)
            let out = try model.decoder.run([
                ("tokens", OrtTensor(model.rt, ints: [Int64(history[decoderPosition])], shape: [1, 1])),
                ("pos", OrtTensor(model.rt, ints: [Int64(p)], shape: [1])),
            ] + Array(zip(Self.pastNames, past)) + cross, outputs: Self.decoderOutputs)
            past = Array(out.dropFirst())
            decoderPosition += 1
            if decoderPosition < prompt.count { continue }
            let next = try out[0].firstInt()
            if next == Self.eot { return true }
            if next == Self.wait, final { return true }
            history.append(next)
            if next == Self.wait { return false }
            tokens.append(next)
        }
        return true
    }
}
