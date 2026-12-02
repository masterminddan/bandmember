import AVFoundation
import Foundation

/// Exports the audio of one playlist item between its start and end markers
/// as an MP3.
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

    /// Writes `[start, end]` of `source` to `destination` as a 320 kbps MP3.
    /// `end` nil means the end of the file. `completion` runs on the main
    /// queue.
    func export(source: URL, start: Double, end: Double?, title: String,
                to destination: URL,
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
                try Self.writeTrimmedWAV(from: source, start: start, end: end, to: temp)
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
                                        to wavURL: URL) throws {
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
        let output = try AVAudioFile(forWriting: wavURL, settings: settings,
                                     commonFormat: format.commonFormat,
                                     interleaved: format.isInterleaved)

        let chunk: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw Failure.encoderFailed("Could not allocate an audio buffer.")
        }
        input.framePosition = startFrame
        var remaining = endFrame - startFrame
        while remaining > 0 {
            let want = AVAudioFrameCount(min(AVAudioFramePosition(chunk), remaining))
            try input.read(into: buffer, frameCount: want)
            guard buffer.frameLength > 0 else { break }
            try output.write(from: buffer)
            remaining -= AVAudioFramePosition(buffer.frameLength)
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
