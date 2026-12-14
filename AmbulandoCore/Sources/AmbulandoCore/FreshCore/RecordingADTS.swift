import AVFoundation

/// Only the mono AAC-LC, single raw block variant written by our recorder.
enum RecordingADTS {
    static func writer(_ url: URL, rate: Double) throws -> AVAudioFile {
        guard rate == 44100 || rate == 48000 else { throw Multipart.invalid }
        return try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000
        ])
    }

    /// Called only with the writer closed. A crash can leave one unfinished frame.
    static func recover(_ url: URL) throws -> (size: Int, seconds: Int) {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        var bytes = Data()
        var size = 0, frames = 0, rate = 0
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 256 << 10) }), !chunk.isEmpty {
            bytes.append(chunk)
            var i = 0
            while bytes.count - i >= 7 {
                let hz = (bytes[i+2] >> 2) & 15
                let current = hz == 3 ? 48000 : 44100
                guard bytes[i] == 255, bytes[i+1] & 0xf7 == 0xf1,
                      bytes[i+2] >> 6 == 1, hz == 3 || hz == 4,
                      rate == 0 || current == rate, bytes[i+2] & 1 == 0,
                      bytes[i+3] >> 6 == 1, bytes[i+6] & 3 == 0 else { throw Multipart.invalid }
                rate = current
                let length = Int(bytes[i+3] & 3) * 2048 + Int(bytes[i+4]) * 8 + Int(bytes[i+5] >> 5)
                guard length > 7 else { throw Multipart.invalid }
                if i + length > bytes.count { break }
                i += length
                frames += 1
            }
            size += i
            bytes = Data(bytes.dropFirst(i))
        }
        guard frames > 0, size <= Multipart.limit else { throw Multipart.invalid }
        if !bytes.isEmpty { try handle.truncate(atOffset: UInt64(size)) }
        return (size, max(1, frames * 1024 / rate))
    }

    /// Check the actual OS encoder and decoder at the current input rate before opening the microphone tap.
    static func verify(rate: Double) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aac")
        defer { try? FileManager.default.removeItem(at: url) }
        var file: AVAudioFile? = try writer(url, rate: rate)
        guard let tone = AVAudioPCMBuffer(pcmFormat: file!.processingFormat, frameCapacity: 4096) else { throw Multipart.invalid }
        tone.frameLength = 4096
        for i in 0..<4096 { tone.floatChannelData![0][i] = sin(Float(i) * 0.1) * 0.5 }
        for _ in 0..<64 { try file!.write(from: tone) }
        let prefix = try Data(contentsOf: url)
        for _ in 0..<16 { try file!.write(from: tone) }
        file = nil
        let result = try Data(contentsOf: url)
        guard prefix.count > 8192, result.count > prefix.count, result.starts(with: prefix),
              try recover(url).size == result.count else { throw Multipart.invalid }
        try decode(url)
        try prefix.dropLast(3).write(to: url, options: .atomic)
        _ = try recover(url)
        try decode(url)
    }

    private static func decode(_ url: URL) throws {
        let reader = try AVAudioFile(forReading: url)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 8192) else { throw Multipart.invalid }
        try reader.read(into: pcm)
        guard pcm.frameLength > 4096,
              UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)).contains(where: { abs($0) > 0.1 })
        else { throw Multipart.invalid }
    }
}

/// The audio tap and stop can overlap. Closing the file under the same lock
/// ensures recovery never scans a file still being written.
private final class RecordingSink: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var failed = false
    var hasFailed: Bool { lock.withLock { failed } }

    init(_ url: URL, rate: Double) throws { file = try RecordingADTS.writer(url, rate: rate) }
    func finish() { lock.withLock { file = nil } }
    func append(_ input: AVAudioPCMBuffer) {
        lock.withLock {
            guard let file, !failed, input.frameLength > 0 else { return }
            guard let samples = input.floatChannelData, input.format.sampleRate == file.processingFormat.sampleRate,
                  let mono = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: input.frameLength)
            else { failed = true; return }
            mono.frameLength = input.frameLength
            mono.floatChannelData![0].update(from: samples[0], count: Int(input.frameLength))
            do { try file.write(from: mono) } catch { failed = true }
        }
    }
}

@MainActor public final class BackupCapture {
    private let engine = AVAudioEngine()
    private var sink: RecordingSink?
    private var id: String?
    private let queue: TransferQueue
    private var stopped = false
    #if os(iOS)
    private var activated = false
    #endif

    public init(queue: TransferQueue) { self.queue = queue }

    private nonisolated static func install(_ node: AVAudioInputNode, sink: RecordingSink) {
        node.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in sink.append(buffer) }
    }

    public func start(target: ChatTarget) async throws {
        guard !stopped, id == nil else { throw CancellationError() }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        activated = true
        #endif
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let rate = format.sampleRate
        guard format.channelCount > 0, !format.isInterleaved, format.commonFormat == .pcmFormatFloat32 else { throw Multipart.invalid }
        try await Task.detached { try RecordingADTS.verify(rate: rate) }.value
        try Task.checkCancellation()
        guard !stopped, input.outputFormat(forBus: 0) == format else { throw CancellationError() }
        let url = try queue.beginBackup(target: target)
        id = queue.activeRecording
        let writer = try RecordingSink(url, rate: rate)
        sink = writer
        Self.install(input, sink: writer)
        try engine.start()
    }

    public func checkpoint() throws {
        guard let id, engine.isRunning, sink?.hasFailed == false else { throw Multipart.invalid }
        queue.checkpoint(id)
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        if let sink {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            sink.finish()
        }
        if let id { queue.endBackup(id) }
        #if os(iOS)
        if activated { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
    }
}
