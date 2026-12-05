import Accelerate
import AVFoundation
import Foundation

/// Exports the audio of one playlist item between its start and end markers
/// as an MP3, at the level it plays in the app.
///
/// The clip goes through the same stages as a cue in `ChannelGainAU`:
/// left/right balance, the limiter's boost when it is on, a look-ahead
/// limiter holding the output at full scale, then the master fader. A stem
/// set to 400% in the playlist therefore exports as loud as it plays rather
/// than at the quiet level of the file on disk.
///
/// macOS can decode MP3 but has no MP3 encoder, so the clip is trimmed to a
/// temporary 16-bit WAV with `AVAudioFile` and handed to `lame` (or `ffmpeg`
/// when only that is installed). Frame positions come from `AVAudioFile`,
/// the same source the waveform uses for its markers, so what is exported
/// matches what the markers show.
final class ClipExporter: ObservableObject {
    @Published private(set) var isRunning = false

    enum Failure: LocalizedError {
        case noEncoder
        case emptyRange
        case encoderFailed(String)

        var errorDescription: String? {
            switch self {
            case .noEncoder:
                return "No MP3 encoder was found. Install one with “brew install lame” and try again."
            case .emptyRange:
                return "The end marker is not after the start marker, so there is nothing to export."
            case .encoderFailed(let message):
                return message.isEmpty ? "The MP3 encoder failed." : message
            }
        }
    }

    /// Path of the first encoder found, searching the usual Homebrew and
    /// system locations as well as PATH. Nil when neither is installed.
    static func encoderPath() -> (tool: String, url: URL)? {
        let fm = FileManager.default
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        for tool in ["lame", "ffmpeg"] {
            for dir in dirs {
                let url = URL(fileURLWithPath: dir).appendingPathComponent(tool)
                if fm.isExecutableFile(atPath: url.path) { return (tool, url) }
            }
        }
        return nil
    }

    /// The playlist item's volume settings, applied to the clip the way
    /// playback applies them.
    struct Mix {
        var master: Float = 1
        var left: Float = 1
        var right: Float = 1
        var limiterEnabled = false
        /// Linear boost ahead of the limiter when `limiterEnabled`.
        var limiterBoost: Float = 1

        init(master: Float = 1, left: Float = 1, right: Float = 1,
             limiterEnabled: Bool = false, limiterBoost: Float = 1) {
            self.master = master; self.left = left; self.right = right
            self.limiterEnabled = limiterEnabled; self.limiterBoost = limiterBoost
        }

        init(item: PlaylistItem) {
            self.init(master: item.masterVolume, left: item.leftVolume, right: item.rightVolume,
                      limiterEnabled: item.limiterEnabled, limiterBoost: item.limiterBoostGain)
        }

        /// True when nothing would change the signal.
        var isUnity: Bool {
            master == 1 && left == 1 && right == 1 && !limiterEnabled
        }
    }

    /// Writes `[start, end]` of `source` to `destination` as a 320 kbps MP3.
    /// `end` nil means the end of the file. `completion` runs on the main
    /// queue.
    func export(source: URL, start: Double, end: Double?, title: String,
                mix: Mix = Mix(), to destination: URL,
                completion: @escaping (Result<Void, Error>) -> Void) {
        guard !isRunning else { return }
        isRunning = true

        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<Void, Error>
            let fm = FileManager.default
            let temp = fm.temporaryDirectory
                .appendingPathComponent("BandMember-clip-\(UUID().uuidString).wav")
            do {
                guard let encoder = Self.encoderPath() else { throw Failure.noEncoder }
                try Self.writeTrimmedWAV(from: source, start: start, end: end, mix: mix, to: temp)
                try Self.encode(wav: temp, to: destination, title: title, with: encoder)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            try? fm.removeItem(at: temp)
            DispatchQueue.main.async {
                self.isRunning = false
                completion(result)
            }
        }
    }

    // MARK: - Trim

    private static func writeTrimmedWAV(from source: URL, start: Double, end: Double?,
                                        mix: Mix, to wavURL: URL) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = input.length

        let startFrame = min(max(AVAudioFramePosition((start * sampleRate).rounded()), 0), totalFrames)
        let endFrame = end.map { min(max(AVAudioFramePosition(($0 * sampleRate).rounded()), 0), totalFrames) }
            ?? totalFrames
        guard endFrame > startFrame else { throw Failure.emptyRange }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        // Read as non-interleaved float so the gain stage can work on each
        // channel in place, whatever the file's own layout.
        guard let workFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: sampleRate,
                                             channels: format.channelCount,
                                             interleaved: false) else {
            throw Failure.encoderFailed("Unsupported audio format.")
        }
        let output = try AVAudioFile(forWriting: wavURL, settings: settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: false)

        let chunk: AVAudioFrameCount = 16_384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: workFormat, frameCapacity: chunk) else {
            throw Failure.encoderFailed("Could not allocate an audio buffer.")
        }
        let stage = mix.isUnity ? nil : GainStage(mix: mix, sampleRate: sampleRate,
                                                   channels: Int(format.channelCount))

        input.framePosition = startFrame
        var remaining = endFrame - startFrame
        while remaining > 0 {
            let want = AVAudioFrameCount(min(AVAudioFramePosition(chunk), remaining))
            try input.read(into: buffer, frameCount: want)
            guard buffer.frameLength > 0 else { break }
            stage?.process(buffer)
            try output.write(from: buffer)
            remaining -= AVAudioFramePosition(buffer.frameLength)
        }

        // The limiter's look-ahead delays the signal by a few milliseconds.
        // Push that much silence through so the clip's tail is not cut off.
        if let stage = stage, stage.delaySamples > 0 {
            buffer.frameLength = AVAudioFrameCount(stage.delaySamples)
            for c in 0..<Int(workFormat.channelCount) {
                vDSP_vclr(buffer.floatChannelData![c], 1, vDSP_Length(buffer.frameLength))
            }
            stage.process(buffer)
            try output.write(from: buffer)
        }
    }

    // MARK: - Gain stage

    /// Offline copy of `ChannelGainAU`'s signal path for one stereo (or
    /// mono) cue: balance → boost → limiter → fader. Mono-sum routing is
    /// not applied; the export is always the cue's own channel layout.
    private final class GainStage {
        private let channels: Int
        private let balance: [Float]
        private let boost: Float
        private let fader: Float
        private let levelScale: Float
        private let limiter = LookaheadLimiter()
        private let delays: [LimiterDelayLine]
        private var levels: [Float] = []
        let delaySamples: Int

        init(mix: Mix, sampleRate: Double, channels: Int) {
            self.channels = channels
            // Split L/R into a balance (louder side at unity) and one fader
            // on top, as the live path does, so the limiter's boost works on
            // the balanced signal ahead of the fader.
            let widest = max(mix.left, mix.right)
            if channels >= 2 {
                balance = [widest > 0 ? mix.left / widest : 0,
                           widest > 0 ? mix.right / widest : 0]
                    + Array(repeating: 1, count: max(0, channels - 2))
            } else {
                balance = [1]
            }
            fader = widest * mix.master
            boost = mix.limiterEnabled ? mix.limiterBoost : 1
            // With the boost on, never scale the level below 1 so the
            // pre-fader signal also stays at the file's own full scale.
            levelScale = mix.limiterEnabled ? max(1, fader) : fader
            limiter.configure(sampleRate: sampleRate)
            let delaySamples = limiter.delaySamples
            self.delaySamples = delaySamples
            delays = (0..<channels).map { _ in
                let d = LimiterDelayLine()
                d.configure(delaySamples: delaySamples)
                return d
            }
        }

        func process(_ buffer: AVAudioPCMBuffer) {
            let frames = Int(buffer.frameLength)
            guard frames > 0, let data = buffer.floatChannelData else { return }
            let n = vDSP_Length(frames)
            if levels.count < frames { levels = Array(repeating: 0, count: frames) }

            for c in 0..<channels {
                var scale = boost * balance[c]
                if scale != 1 { vDSP_vsmul(data[c], 1, &scale, data[c], 1, n) }
            }

            levels.withUnsafeMutableBufferPointer { lv in
                let lp = lv.baseAddress!
                vDSP_vabs(data[0], 1, lp, 1, n)
                for c in 1..<channels {
                    vDSP_vmaxmg(lp, 1, data[c], 1, lp, 1, n)
                }
                var ls = levelScale
                if ls != 1 { vDSP_vsmul(lp, 1, &ls, lp, 1, n) }
                let unity = limiter.process(levels: lp, gains: lp, count: frames, ceiling: 1)

                var f = fader
                for c in 0..<channels {
                    delays[c].process(data[c], count: frames)
                    if !unity { vDSP_vmul(data[c], 1, lp, 1, data[c], 1, n) }
                    if f != 1 { vDSP_vsmul(data[c], 1, &f, data[c], 1, n) }
                }
            }
        }
    }

    // MARK: - Encode

    private static func encode(wav: URL, to mp3: URL, title: String,
                               with encoder: (tool: String, url: URL)) throws {
        let process = Process()
        process.executableURL = encoder.url
        switch encoder.tool {
        case "lame":
            process.arguments = ["--quiet", "-b", "320", "--tt", title, wav.path, mp3.path]
        default:
            process.arguments = ["-y", "-loglevel", "error", "-i", wav.path,
                                 "-codec:a", "libmp3lame", "-b:a", "320k",
                                 "-metadata", "title=\(title)", mp3.path]
        }
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            debugLog("[CLIP-EXPORT] \(encoder.tool) failed (\(process.terminationStatus)): \(message)")
            throw Failure.encoderFailed(message)
        }
    }
}
