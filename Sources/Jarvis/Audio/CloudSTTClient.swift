import Foundation

/// Selectable speech-to-text mode:
/// - `appleLocal`: macOS 26+ on-device `SpeechAnalyzer` (with automatic macOS 14–15 fallback), $0
/// - `earlybird`: Bundled native Swift + Accelerate `Earlybird-29M` (−90 ms predictive streaming + confidence-gated Parakeet fallback), $0
/// - `parakeet`: Optional 100% offline CoreML ANE `Parakeet Ultra` (~80–110ms, auto-unloads on 60s sleep), $0
/// - `barkClean`: 100% offline CoreML ANE Underdog Bark 3.0 Clean (the same dictation model Buddadawg uses), $0
/// - `openAI`: Hybrid cloud refine via OpenAI `gpt-4o-mini-transcribe` (reuses saved OpenAI key)
public enum STTProviderMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleLocal = "apple"
    case earlybird = "earlybird"
    case parakeet = "parakeet"
    case barkClean = "barkClean"
    case openAI = "openai"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .appleLocal: return "Apple"
        case .earlybird: return "Earlybird"
        case .parakeet: return "Parakeet"
        case .barkClean: return "Bark Clean"
        case .openAI: return "OpenAI"
        }
    }

    public var modelID: String? {
        switch self {
        case .appleLocal, .earlybird, .parakeet, .barkClean: return nil
        case .openAI: return "gpt-4o-mini-transcribe"
        }
    }

    public var endpointURL: URL? {
        switch self {
        case .appleLocal, .earlybird, .parakeet, .barkClean: return nil
        case .openAI: return URL(string: "https://api.openai.com/v1/audio/transcriptions")
        }
    }
}

/// Hardened, zero-RAM hybrid cloud transcription client for OpenAI (`gpt-4o-mini-transcribe`):
/// - Local Apple Speech + VAD handles wake-word detection and endpointing; ONLY the short 2–6s command
///   clip is uploaded for ultra-accurate proper-noun transcription (e.g. names, brands, accents).
/// - Uses ephemeral no-redirect TLS 1.2+ session + zero-cost TLS pre-warming on speech onset.
/// - Tight 4.5s timeout guarantees automatic seamless fallback to the local Apple Speech transcript on offline/timeout.
public final class CloudSTTClient: @unchecked Sendable {
    public static let shared = CloudSTTClient()

    private let session: URLSession = LLMNetworking.makeHardenedSession(requestTimeout: 4.5, resourceTimeout: 6.0)

    private init() {}

    public func prewarm(mode: STTProviderMode) {
        guard let url = mode.endpointURL else { return }
        LLMNetworking.prewarm(url: url, session: session)
    }

    /// Transcribe a 16 kHz mono 16-bit PCM speech clip via Groq or OpenAI. Returns `nil` on error/timeout
    /// so the caller seamlessly falls back to the local Apple Speech transcript.
    public func transcribe(
        pcm16k: [Int16],
        mode: STTProviderMode,
        apiKey: String,
        wakeWord: String = "jarvis"
    ) async -> (text: String, latencyMs: Int)? {
        guard let url = mode.endpointURL,
              let model = mode.modelID,
              !apiKey.isEmpty,
              pcm16k.count >= 3_200 else { // at least 200 ms of audio
            return nil
        }

        let clock = ContinuousClock()
        let start = clock.now

        let normalizedPCM = Self.normalizePCM16kForSTT(pcm16k)
        let wavData = Self.wrapPCM16kMonoInWAV(normalizedPCM)
        let boundary = "JarvisBoundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let promptHint = "Voice command for \(wakeWord) macOS assistant."
        let body = Self.buildMultipartBody(
            wavData: wavData,
            model: model,
            language: "en",
            prompt: promptHint,
            boundary: boundary
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = true
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        do {
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status),
                  let text = Self.parseTranscriptionResponse(data),
                  !text.isEmpty else {
                return nil
            }
            let elapsed = start.duration(to: clock.now)
            let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
            return (text, ms)
        } catch {
            return nil
        }
    }

    // MARK: - Pure Helpers (Tested)

    /// Peak-safe Automatic Gain Normalization for quiet/relaxed voice clips before cloud STT upload
    /// (targets ~-18 dBFS RMS, max +21.6 dB boost, zero clipping, never amplifies silence).
    public static func normalizePCM16kForSTT(_ samples: [Int16]) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        let scale: Float = 1.0 / 32768.0
        var activeSqSum: Double = 0
        var activeCount = 0
        var maxAbs: Float = 0
        for s in samples {
            let v = Float(s) * scale
            let a = abs(v)
            if a > maxAbs { maxAbs = a }
            if a > 0.0015 {
                activeSqSum += Double(v) * Double(v)
                activeCount += 1
            }
        }
        guard activeCount > 0 && maxAbs > 0.0015 else { return samples }
        let activeRMS = Float(sqrt(activeSqSum / Double(activeCount)))
        let targetRMS: Float = 0.12
        guard activeRMS > 0.0012 && activeRMS < targetRMS else { return samples }
        let gain = max(1.0, min(12.0, min(targetRMS / activeRMS, 0.88 / maxAbs)))
        guard gain > 1.02 else { return samples }
        return samples.map { s in
            let boosted = max(-32768.0, min(32767.0, (Float(s) * gain).rounded()))
            return Int16(boosted)
        }
    }

    /// Wrap 16 kHz mono Int16 PCM samples into a compact RIFF/WAVE buffer (~32 KB/s).
    public static func wrapPCM16kMonoInWAV(_ samples: [Int16]) -> Data {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let pcmByteCount = samples.count * MemoryLayout<Int16>.size
        let dataSize = UInt32(min(pcmByteCount, Int(UInt32.max - 44)))
        let riffSize = dataSize + 36

        var out = Data(capacity: 44 + pcmByteCount)
        out.append(contentsOf: "RIFF".utf8)
        out.appendLittleEndian(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        out.appendLittleEndian(UInt32(16))
        out.appendLittleEndian(UInt16(1))
        out.appendLittleEndian(channels)
        out.appendLittleEndian(sampleRate)
        out.appendLittleEndian(byteRate)
        out.appendLittleEndian(blockAlign)
        out.appendLittleEndian(bitsPerSample)
        out.append(contentsOf: "data".utf8)
        out.appendLittleEndian(dataSize)
        samples.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                out.append(base.assumingMemoryBound(to: UInt8.self), count: Int(dataSize))
            }
        }
        return out
    }

    public static func buildMultipartBody(
        wavData: Data,
        model: String,
        language: String,
        prompt: String,
        boundary: String
    ) -> Data {
        var body = Data(capacity: wavData.count + 512)
        let crlf = "\r\n"

        func appendField(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\(crlf)".utf8)
            body.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)".utf8)
            body.append(contentsOf: "\(value)\(crlf)".utf8)
        }

        appendField("model", model)
        appendField("language", language)
        appendField("response_format", "json")
        appendField("temperature", "0")
        if !prompt.isEmpty {
            appendField("prompt", prompt)
        }

        body.append(contentsOf: "--\(boundary)\(crlf)".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"command.wav\"\(crlf)".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\(crlf)\(crlf)".utf8)
        body.append(wavData)
        body.append(contentsOf: "\(crlf)--\(boundary)--\(crlf)".utf8)
        return body
    }

    public static func parseTranscriptionResponse(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["text"] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Filter classic Whisper silence hallucinations ("Thank you.", "Thanks for watching.", ".")
        let low = trimmed.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        let hallucinations: Set<String> = ["", "you", "thank you", "thanks for watching", "bye", "mbc"]
        if hallucinations.contains(low) { return nil }
        return trimmed
    }

    /// Cleanly strip wake word & leading/trailing punctuation from a refined (OpenAI / Parakeet) transcript.
    public static func cleanCloudTranscript(
        _ cloudText: String,
        wakeWord: String,
        capturedViaWakeWord: Bool
    ) -> String {
        var out = cloudText.trimmingCharacters(in: .whitespacesAndNewlines)
        if capturedViaWakeWord {
            if let afterWake = WakeAndSTTManager.extractAfterWakeWord(in: out, wakeWord: wakeWord) {
                out = afterWake
            } else {
                // When Apple Speech / Earlybird already confirmed the wake word, strip common fast-speech phonetic near-misses at start
                for nearMiss in WakeAndSTTManager.phoneticWakeNearMisses(for: wakeWord) {
                    if let range = out.range(of: nearMiss, options: [.caseInsensitive, .anchored]) {
                        let rightOK = range.upperBound == out.endIndex || !out[range.upperBound].isLetter
                        if rightOK {
                            out = String(out[range.upperBound...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                            break
                        }
                    }
                }
            }
        } else if !WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(out),
                  let afterWake = WakeAndSTTManager.extractAfterWakeWord(in: out, wakeWord: wakeWord, requireDirectAddress: true),
                  !afterWake.isEmpty {
            // Open-session phone-call / room chatter trim: strip leading chatter right before a direct "Jarvis, ..." address!
            out = afterWake
        } else if let afterLeading = WakeAndSTTManager.stripLeadingWakeWord(in: out, wakeWord: wakeWord) {
            // Even in open-session (or if Apple misheard "Jarvis" as "Java's"), strip a leading wake word cleanly!
            out = afterLeading
        }
        return out.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ",")))
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
