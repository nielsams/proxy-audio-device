import AVFoundation
import Foundation
import Speech

// Streams recorded audio into Apple's on-device SpeechAnalyzer. The language model is managed by the system and
// downloaded the first time a language is used.
@objc(LiveTranscriber)
final class LiveTranscriber: NSObject, LiveTranscribing, @unchecked Sendable {
    private static let errorDomain = "LiveTranscriber"
    // About three minutes of 4096-frame buffers at 48 kHz, kept while a language model downloads.
    private static let maximumQueuedBuffers = 2000

    @objc var segmentHandler: ((String, TimeInterval) -> Void)?
    @objc var volatileHandler: ((String) -> Void)?
    @objc var statusHandler: ((String) -> Void)?
    @objc var failureHandler: ((Error) -> Void)?

    private let locale: Locale
    private let audio: AsyncStream<AVAudioPCMBuffer>
    private let audioContinuation: AsyncStream<AVAudioPCMBuffer>.Continuation
    private var task: Task<Void, Never>?

    @objc static func isAvailable() -> Bool {
        SpeechTranscriber.isAvailable
    }

    @objc static func fetchSupportedLocales(completion: @escaping ([String], String?) -> Void) {
        Task {
            let identifiers = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
            let preferred = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current)?.identifier(.bcp47)
            DispatchQueue.main.async { completion(identifiers, preferred) }
        }
    }

    @objc(initWithLocaleIdentifier:)
    init(localeIdentifier: String) {
        locale = Locale(identifier: localeIdentifier)
        (audio, audioContinuation) = AsyncStream.makeStream(
            of: AVAudioPCMBuffer.self, bufferingPolicy: .bufferingNewest(Self.maximumQueuedBuffers))
        super.init()
    }

    @objc func start() {
        guard task == nil else { return }
        task = Task { await self.run() }
    }

    @objc(appendBuffer:)
    func append(_ buffer: AVAudioPCMBuffer) {
        audioContinuation.yield(buffer)
    }

    @objc(finishWithCompletion:)
    func finish(completion: (() -> Void)?) {
        audioContinuation.finish()
        let running = task
        Task {
            await running?.value
            DispatchQueue.main.async { completion?() }
        }
    }

    private func run() async {
        do {
            guard SpeechTranscriber.isAvailable else {
                throw error(NSLocalizedString("Speech transcription isn't available on this Mac.", comment: ""))
            }
            guard let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
                throw error(NSLocalizedString("This language can't be transcribed on this Mac.", comment: ""))
            }
            let transcriber = SpeechTranscriber(
                locale: supportedLocale, transcriptionOptions: [], reportingOptions: [.volatileResults],
                attributeOptions: [.audioTimeRange])
            try await installAssets(for: transcriber)
            guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            else {
                throw error(NSLocalizedString("No audio format is available for transcription.", comment: ""))
            }

            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let (inputs, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
            let results = Task {
                for try await result in transcriber.results {
                    self.handle(text: String(result.text.characters), range: result.range, isFinal: result.isFinal)
                }
            }
            try await analyzer.start(inputSequence: inputs)
            report(status: "")

            var converter: AVAudioConverter?
            for await buffer in audio {
                if converter == nil || converter?.inputFormat != buffer.format {
                    converter = AVAudioConverter(from: buffer.format, to: analyzerFormat)
                    converter?.downmix = true
                }
                guard let converter else {
                    throw error(NSLocalizedString("The audio can't be converted for transcription.", comment: ""))
                }
                if let converted = try convert(buffer, with: converter, to: analyzerFormat) {
                    inputContinuation.yield(AnalyzerInput(buffer: converted))
                }
            }
            inputContinuation.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            try await results.value
        } catch {
            DispatchQueue.main.async { self.failureHandler?(error) }
        }
    }

    private func installAssets(for transcriber: SpeechTranscriber) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else {
            return
        }
        let format = NSLocalizedString("Downloading language model… %d%%", comment: "")
        report(status: String(format: format, 0))
        let observation = request.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            self?.report(status: String(format: format, Int(progress.fractionCompleted * 100)))
        }
        defer { observation.invalidate() }
        try await request.downloadAndInstall()
    }

    private func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat)
        throws -> AVAudioPCMBuffer?
    {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var conversionError: NSError?
        // Returning .noDataNow (not .endOfStream) keeps the sample rate converter's state between buffers.
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            throw conversionError ?? error(NSLocalizedString("The audio can't be converted for transcription.", comment: ""))
        }
        return output.frameLength > 0 ? output : nil
    }

    private func handle(text: String, range: CMTimeRange, isFinal: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = range.start.isNumeric ? range.start.seconds : 0
        DispatchQueue.main.async {
            if isFinal {
                if !trimmed.isEmpty { self.segmentHandler?(trimmed, start) }
                self.volatileHandler?("")
            } else {
                self.volatileHandler?(trimmed)
            }
        }
    }

    private func report(status: String) {
        DispatchQueue.main.async { self.statusHandler?(status) }
    }

    private func error(_ description: String) -> NSError {
        NSError(domain: Self.errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}
