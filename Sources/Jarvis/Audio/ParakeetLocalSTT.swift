import Accelerate
import FluidAudio
import Foundation
import os

/// Serialized actor owning the CoreML / Apple Neural Engine `AsrManager` lifecycle so:
/// - Concurrent warm-loads and transcriptions share a single load task (never double-allocating ~600 MB).
/// - Calling `unload()` immediately frees all CoreML models & ANE buffers via `cleanup()`, dropping idle RAM back to ~45 MB.
private actor ParakeetModelWorker {
    private var manager: AsrManager?
    private var activeLoadTask: Task<AsrManager, Error>?
    private var loadGeneration: UInt64 = 0
    private var activeTranscriptions: Int = 0
    private var pendingUnload: Bool = false

    func isLoaded() -> Bool {
        manager != nil && !pendingUnload
    }

    func adopt(_ newManager: AsrManager) async {
        loadGeneration &+= 1
        pendingUnload = false
        activeLoadTask?.cancel()
        activeLoadTask = nil
        if let old = manager {
            manager = nil
            await old.cleanup()
        }
        manager = newManager
    }

    func warmLoadIfInstalled(version: AsrModelVersion) async throws -> Bool {
        pendingUnload = false
        if manager != nil { return true }
        let cacheDir = AsrModels.defaultCacheDirectory(for: version)
        guard AsrModels.modelsExist(at: cacheDir, version: version) else {
            return false
        }
        _ = try await loadFromLocalCache(version: version)
        return true
    }

    func transcribePCM16(_ pcm16k: [Int16], version: AsrModelVersion) async throws -> String {
        let samples = ParakeetLocalSTT.pcm16ToFloat(pcm16k)
        return try await transcribe(samples, version: version)
    }

    func transcribe(_ samples: [Float], version: AsrModelVersion) async throws -> String {
        pendingUnload = false
        let mgr: AsrManager
        if let existing = manager {
            mgr = existing
        } else {
            let cacheDir = AsrModels.defaultCacheDirectory(for: version)
            guard AsrModels.modelsExist(at: cacheDir, version: version) else {
                return ""
            }
            mgr = try await loadFromLocalCache(version: version)
        }

        activeTranscriptions += 1
        do {
            var decoderState = try TdtDecoderState(decoderLayers: version.decoderLayers)
            let result = try await mgr.transcribe(samples, decoderState: &decoderState)
            activeTranscriptions = max(0, activeTranscriptions - 1)
            if pendingUnload && activeTranscriptions == 0 {
                await performUnloadNow()
            }
            return result.text
        } catch {
            activeTranscriptions = max(0, activeTranscriptions - 1)
            if pendingUnload && activeTranscriptions == 0 {
                await performUnloadNow()
            }
            throw error
        }
    }

    func unload() async {
        loadGeneration &+= 1
        activeLoadTask?.cancel()
        activeLoadTask = nil
        if activeTranscriptions > 0 {
            // Defer CoreML `cleanup()` until the active inference finishes so we never tear down mid-prediction!
            pendingUnload = true
            return
        }
        await performUnloadNow()
    }

    private func performUnloadNow() async {
        pendingUnload = false
        if let existing = manager {
            manager = nil
            await existing.cleanup()
        }
    }

    private func loadFromLocalCache(version: AsrModelVersion) async throws -> AsrManager {
        if let existing = manager { return existing }
        if let inFlight = activeLoadTask {
            return try await inFlight.value
        }

        let gen = loadGeneration
        let task = Task<AsrManager, Error> {
            let models = try await AsrModels.loadFromCache(version: version)
            return AsrManager(config: .default, models: models)
        }
        activeLoadTask = task

        do {
            let loaded = try await task.value
            // If `unload()` ran while the model was loading, release immediately instead of leaking RAM.
            guard loadGeneration == gen else {
                await loaded.cleanup()
                throw CancellationError()
            }
            activeLoadTask = nil
            manager = loaded
            return loaded
        } catch {
            if loadGeneration == gen {
                activeLoadTask = nil
            }
            throw error
        }
    }
}

/// Optional 100% offline CoreML Apple Neural Engine transcription engine powered by FluidAudio (`Parakeet Ultra`):
/// - Runs purely post-VAD on the 16 kHz PCM ring buffer (~80–110 ms on M-series ANE, 2.13% WER, 25 languages).
/// - User-initiated one-click download in Settings (never downloads ~600 MB silently on launch).
/// - Automatically warms from disk cache on wake (`isSessionAwake`) and unloads completely on 60s sleep (`~45 MB` idle RAM).
@MainActor
public final class ParakeetLocalSTT {
    public static let shared = ParakeetLocalSTT()

    /// `Parakeet Ultra` (moondream post-trained v3): macOS 14+, int8 ANE encoder, top English + 25-language accuracy.
    public nonisolated static let modelVersion: AsrModelVersion = .ultra

    private let worker = ParakeetModelWorker()
    private var downloadTask: Task<Void, Never>?
    private var warmLoadTask: Task<Void, Never>?
    private nonisolated static let downloadedCache = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    private init() {}

    public nonisolated static func cacheDirectory() -> URL {
        AsrModels.defaultCacheDirectory(for: modelVersion)
    }

    public nonisolated static func isModelDownloaded() -> Bool {
        if let cached = downloadedCache.withLock({ $0 }) {
            return cached
        }
        let exists = AsrModels.modelsExist(at: cacheDirectory(), version: modelVersion)
        downloadedCache.withLock { $0 = exists }
        return exists
    }

    private nonisolated static func refreshDownloadedCache() -> Bool {
        let exists = AsrModels.modelsExist(at: cacheDirectory(), version: modelVersion)
        downloadedCache.withLock { $0 = exists }
        return exists
    }

    private nonisolated static func setDownloadedCache(_ value: Bool) {
        downloadedCache.withLock { $0 = value }
    }

    public func refreshInstallState() {
        let installed = Self.refreshDownloadedCache()
        AppState.shared.isParakeetInstalled = installed
        Task { @MainActor [weak self] in
            guard let self else { return }
            let loaded = await self.worker.isLoaded()
            AppState.shared.isParakeetLoadedInRAM = loaded
        }
    }

    /// One-click download + CoreML ANE compilation triggered explicitly from Settings.
    public func downloadModel() {
        let state = AppState.shared
        guard !state.isParakeetDownloading else { return }

        state.isParakeetDownloading = true
        state.parakeetStatusNote = "Downloading & compiling Parakeet Ultra (~600 MB)…"
        state.appendLog("Parakeet Ultra: starting one-time CoreML download & ANE compile")

        let version = Self.modelVersion
        downloadTask?.cancel()
        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let models = try await Task.detached(priority: .userInitiated) {
                    try await AsrModels.downloadAndLoad(version: version)
                }.value

                if Task.isCancelled { return }

                let mgr = AsrManager(config: .default, models: models)
                if AppState.shared.isSessionAwake && (AppState.shared.sttMode == .parakeet || AppState.shared.sttMode == .earlybird) {
                    await self.worker.adopt(mgr)
                    AppState.shared.isParakeetLoadedInRAM = true
                } else {
                    // Compiled & cached on disk; release RAM right away so idle stays ~45 MB until next wake!
                    await mgr.cleanup()
                    AppState.shared.isParakeetLoadedInRAM = false
                }

                Self.setDownloadedCache(true)
                AppState.shared.isParakeetInstalled = true
                AppState.shared.isParakeetDownloading = false
                AppState.shared.parakeetStatusNote = ""
                AppState.shared.appendLog("Parakeet Ultra ready (auto-loads on wake, auto-unloads on sleep)")
                AppState.shared.refreshMemoryUsage()
            } catch is CancellationError {
                AppState.shared.isParakeetDownloading = false
                AppState.shared.parakeetStatusNote = ""
            } catch {
                AppState.shared.isParakeetDownloading = false
                AppState.shared.isParakeetInstalled = Self.refreshDownloadedCache()
                AppState.shared.parakeetStatusNote = "Download failed: \(error.localizedDescription)"
                AppState.shared.appendLog("Parakeet download error: \(error.localizedDescription)")
            }
        }
    }

    /// Warm-load cached CoreML bundles onto the Neural Engine while the user starts speaking (~200–350 ms).
    public func warmLoadIfInstalled() {
        guard Self.isModelDownloaded(), !AppState.shared.isParakeetDownloading else { return }
        warmLoadTask?.cancel()
        let version = Self.modelVersion
        warmLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await self.worker.warmLoadIfInstalled(version: version)
                guard !Task.isCancelled else { return }
                AppState.shared.isParakeetLoadedInRAM = loaded
                AppState.shared.refreshMemoryUsage()
            } catch is CancellationError {
                return
            } catch {
                AppState.shared.appendLog("Parakeet warm-load notice: \(error.localizedDescription)")
            }
        }
    }

    /// Release all CoreML models & ANE arrays on 60s sleep, mode switch, or app quit (~45 MB idle RAM).
    public func unloadFromMemory() {
        warmLoadTask?.cancel()
        warmLoadTask = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.worker.unload()
            AppState.shared.isParakeetLoadedInRAM = false
            AppState.shared.refreshMemoryUsage()
        }
    }

    /// Unload from RAM and delete the cached ~600 MB Parakeet Ultra model directory from disk.
    public func removeDownloadedModel() {
        downloadTask?.cancel()
        downloadTask = nil
        warmLoadTask?.cancel()
        warmLoadTask = nil
        let cacheDir = Self.cacheDirectory()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.worker.unload()
            try? FileManager.default.removeItem(at: cacheDir)
            AppState.shared.isParakeetDownloading = false
            AppState.shared.isParakeetInstalled = Self.refreshDownloadedCache()
            AppState.shared.isParakeetLoadedInRAM = false
            AppState.shared.parakeetStatusNote = ""
            AppState.shared.appendLog("Parakeet Ultra model removed from disk")
            AppState.shared.refreshMemoryUsage()
        }
    }

    /// Transcribe a 16 kHz mono Int16 speech clip on-device via Parakeet Ultra CoreML ANE.
    /// Returns `nil` if the model is not installed or fails so caller falls back seamlessly to Apple Speech.
    public func transcribe(
        pcm16k: [Int16],
        wakeWord: String,
        capturedViaWakeWord: Bool
    ) async -> (text: String, latencyMs: Int)? {
        guard Self.isModelDownloaded(), pcm16k.count >= 3_200 else {
            return nil
        }

        let clock = ContinuousClock()
        let start = clock.now
        let version = Self.modelVersion

        do {
            // Convert PCM16 -> Float32 + AGC off @MainActor inside ParakeetModelWorker
            let raw = try await worker.transcribePCM16(pcm16k, version: version)
            AppState.shared.isParakeetLoadedInRAM = await worker.isLoaded()
            let cleaned = CloudSTTClient.cleanCloudTranscript(
                raw,
                wakeWord: wakeWord,
                capturedViaWakeWord: capturedViaWakeWord
            )
            let low = cleaned.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
            guard !low.isEmpty else { return nil }

            let elapsed = start.duration(to: clock.now)
            let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
            return (cleaned, ms)
        } catch is CancellationError {
            return nil
        } catch {
            AppState.shared.appendLog("Parakeet transcribe fallback: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Pure Audio Prep Helper (Tested)

    /// Convert 16 kHz mono Int16 PCM into normalized `[-1, 1]` Float32 samples ready for Parakeet TDT:
    /// - Applies peak-safe Automatic Gain Normalization (target `-18 dBFS` RMS, max `+21.6 dB`, zero clipping)
    ///   so quiet / relaxed desk-distance speech reaches Parakeet at studio microphone levels!
    /// - Caps at 15.0s (`240_000` samples) so inference always runs in a single fast ANE pass.
    /// - Appends 100 ms trailing silence so the TDT decoder flushes final syllables cleanly.
    /// - Pads short utterances (< 1.15s) to `minSampleCount` so crisp commands ("open X") never hit `invalidAudioData`.
    public nonisolated static func pcm16ToFloat(
        _ samples: [Int16],
        minSampleCount: Int = 18_400,
        trailingSilenceSamples: Int = 1_600,
        maxSampleCount: Int = 240_000
    ) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let usableMax = max(1, maxSampleCount - max(0, trailingSilenceSamples))
        let slice: ArraySlice<Int16> = samples.count > usableMax
            ? samples[(samples.count - usableMax)...]
            : samples[...]

        let targetCount = min(maxSampleCount, max(minSampleCount, slice.count + max(0, trailingSilenceSamples)))
        var out = [Float](repeating: 0.0, count: targetCount)
        let count = slice.count
        var scale: Float = 1.0 / 32768.0
        var lo: Float = -1.0
        var hi: Float = 1.0
        var maxAbs: Float = 0

        out.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstPtr = dstBuf.baseAddress else { return }
            slice.withUnsafeBufferPointer { srcBuf in
                guard let srcPtr = srcBuf.baseAddress else { return }
                let n = vDSP_Length(count)
                vDSP_vflt16(srcPtr, 1, dstPtr, 1, n)
                vDSP_vsmul(dstPtr, 1, &scale, dstPtr, 1, n)
                vDSP_vclip(dstPtr, 1, &lo, &hi, dstPtr, 1, n)
                vDSP_maxmgv(dstPtr, 1, &maxAbs, n)
            }

            // Boost quiet speech cleanly to ~-18 dBFS (never attenuating loud audio and never amplifying dead silence)
            if maxAbs > 0.0015 {
                var activeSqSum: Double = 0
                var activeCount = 0
                for k in 0..<count {
                    let v = dstPtr[k]
                    if abs(v) > 0.0015 {
                        activeSqSum += Double(v) * Double(v)
                        activeCount += 1
                    }
                }
                if activeCount > 0 {
                    let activeRMS = Float(sqrt(activeSqSum / Double(activeCount)))
                    let targetRMS: Float = 0.12
                    if activeRMS > 0.0012 && activeRMS < targetRMS {
                        let desiredGain = targetRMS / activeRMS
                        let peakSafeGain = 0.88 / maxAbs
                        var gain = max(1.0, min(12.0, min(desiredGain, peakSafeGain)))
                        if gain > 1.02 {
                            let n = vDSP_Length(count)
                            vDSP_vsmul(dstPtr, 1, &gain, dstPtr, 1, n)
                            vDSP_vclip(dstPtr, 1, &lo, &hi, dstPtr, 1, n)
                        }
                    }
                }
            }
        }

        return out
    }
}
