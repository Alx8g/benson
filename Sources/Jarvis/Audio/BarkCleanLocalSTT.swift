import Accelerate
import FluidAudio
import Foundation
import os

/// Serialized actor owning the CoreML / Apple Neural Engine `AsrManager` lifecycle for
/// Underdog Bark 3.0 Clean (the same on-device dictation model Buddadawg uses by default).
private actor BarkCleanModelWorker {
    private var manager: AsrManager?
    private var activeLoadTask: Task<AsrManager, Error>?
    private var activeTranscriptions: Int = 0
    private var pendingUnload: Bool = false

    func isLoaded() -> Bool { manager != nil && !pendingUnload }

    func warmLoadIfInstalled(directory: URL) async throws -> Bool {
        pendingUnload = false
        if manager != nil { return true }
        _ = try await load(from: directory)
        return true
    }

    func transcribe(_ samples: [Float], directory: URL) async throws -> String {
        pendingUnload = false
        let mgr: AsrManager
        if let existing = manager {
            mgr = existing
        } else {
            mgr = try await load(from: directory)
        }
        activeTranscriptions += 1
        do {
            var state = try TdtDecoderState(decoderLayers: AsrModelVersion.bark3Clean.decoderLayers)
            let result = try await mgr.transcribe(samples, decoderState: &state)
            activeTranscriptions = max(0, activeTranscriptions - 1)
            if pendingUnload && activeTranscriptions == 0 { await performUnloadNow() }
            return result.text
        } catch {
            activeTranscriptions = max(0, activeTranscriptions - 1)
            if pendingUnload && activeTranscriptions == 0 { await performUnloadNow() }
            throw error
        }
    }

    func unload() async {
        activeLoadTask?.cancel()
        activeLoadTask = nil
        if activeTranscriptions > 0 {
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

    private func load(from directory: URL) async throws -> AsrManager {
        if let existing = manager { return existing }
        if let inFlight = activeLoadTask { return try await inFlight.value }
        let task = Task<AsrManager, Error> {
            let models = try AsrModels.loadLocal(from: directory, version: .bark3Clean)
            return AsrManager(config: .default, models: models)
        }
        activeLoadTask = task
        do {
            let loaded = try await task.value
            activeLoadTask = nil
            manager = loaded
            return loaded
        } catch {
            activeLoadTask = nil
            throw error
        }
    }
}

/// 100% offline CoreML Apple Neural Engine transcription using Underdog Bark 3.0 Clean
/// (Conway Research, derived from NVIDIA Parakeet TDT 0.6B v3 / Parakeet Ultra).
///
/// Buddadawg ships and uses this exact model for its default "Clean" dictation: it drops
/// filler words, false starts and repeated words. Benson reuses the installed Buddadawg
/// model bundle when present (read-only); otherwise a copy in Benson's Application
/// Support or FluidAudio's bark-3.0-clean cache is used.
@MainActor
public final class BarkCleanLocalSTT {
    public static let shared = BarkCleanLocalSTT()

    public nonisolated static let modelVersion: AsrModelVersion = .bark3Clean
    public nonisolated static let requiredComponents = [
        "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
        "Preprocessor.mlmodelc", "parakeet_vocab.json",
    ]

    private let worker = BarkCleanModelWorker()
    private var warmLoadTask: Task<Void, Never>?

    private init() {}

    private nonisolated static func isCompleteModelDirectory(_ url: URL) -> Bool {
        requiredComponents.allSatisfy { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
    }

    /// Where the Bark 3.0 Clean CoreML bundle lives: an explicit override, Benson's own
    /// Application Support copy, the installed Buddadawg app's bundled Clean model, or
    /// FluidAudio's downloaded cache.
    public nonisolated static func modelDirectory() -> URL? {
        let env = ProcessInfo.processInfo.environment
        var candidates: [URL] = []
        if let override = env["BENSON_BARK_CLEAN_DIR"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: (override as NSString).expandingTildeInPath))
        }
        candidates.append(
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("Benson/Models/bark-3.0-clean")
        )
        candidates.append(URL(fileURLWithPath: "/Applications/Buddadawg.app/Contents/Resources/ModelsClean"))
        candidates.append(AsrModels.defaultCacheDirectory(for: modelVersion))
        return candidates.first(where: isCompleteModelDirectory)
    }

    public nonisolated static func isModelDownloaded() -> Bool { modelDirectory() != nil }

    /// Warm-load the CoreML models onto the Neural Engine when the session wakes or speech starts.
    public func warmLoadIfInstalled() {
        guard let dir = Self.modelDirectory() else { return }
        warmLoadTask?.cancel()
        warmLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await self.worker.warmLoadIfInstalled(directory: dir)
                guard !Task.isCancelled, loaded else { return }
                AppState.shared.appendLog("Bark Clean 3.0 ready on Neural Engine (same dictation model as Buddadawg)")
            } catch is CancellationError {
                return
            } catch {
                AppState.shared.appendLog("Bark Clean warm-load notice: \(error.localizedDescription)")
            }
        }
    }

    public func unloadFromMemory() {
        warmLoadTask?.cancel()
        warmLoadTask = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.worker.unload()
        }
    }

    /// Transcribe a 16 kHz mono Int16 speech clip on-device with Bark 3.0 Clean.
    /// Returns nil when unavailable or on failure so callers fall back to Apple Speech.
    public func transcribe(
        pcm16k: [Int16],
        wakeWord: String,
        capturedViaWakeWord: Bool
    ) async -> (text: String, latencyMs: Int)? {
        guard let dir = Self.modelDirectory(), pcm16k.count >= 3_200 else { return nil }
        let clock = ContinuousClock()
        let start = clock.now
        let samples = ParakeetLocalSTT.pcm16ToFloat(pcm16k)
        do {
            let raw = try await worker.transcribe(samples, directory: dir)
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
            AppState.shared.appendLog("Bark Clean transcribe fallback: \(error.localizedDescription)")
            return nil
        }
    }
}
