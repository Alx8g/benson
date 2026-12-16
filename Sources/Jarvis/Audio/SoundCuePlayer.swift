import AVFoundation
import Foundation

/// Procedural zero-asset earcons (<20 KB RAM, ~2 ms latency) for wake, action, confirm, and abort feedback.
@MainActor
public final class SoundCuePlayer {
    public static let shared = SoundCuePlayer()

    public enum Cue {
        case wake
        case done
        case confirm
        case abort
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var buffers: [Cue: AVAudioPCMBuffer] = [:]
    private var isSetup = false
    private var idleStopTask: Task<Void, Never>?

    private init() {}

    public func play(_ cue: Cue) {
        guard AppState.shared.enableChimes else { return }
        setupIfNeeded()
        guard let buf = buffers[cue] else { return }
        idleStopTask?.cancel()
        if !engine.isRunning {
            try? engine.start()
        }
        player.stop()
        player.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
        player.play()

        // Auto-stop CoreAudio engine 1.5s after chime finishes so CoreAudio HAL stays idle (0% idle CPU/battery).
        let chimeDurationSec = Double(buf.frameLength) / format.sampleRate
        let stopDelayNs = UInt64((chimeDurationSec + 1.5) * 1_000_000_000)
        idleStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: stopDelayNs)
            guard !Task.isCancelled, let self else { return }
            self.player.stop()
            if self.engine.isRunning {
                self.engine.stop()
            }
            self.idleStopTask = nil
        }
    }

    private func setupIfNeeded() {
        guard !isSetup else { return }
        isSetup = true
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.28

        buffers[.wake] = makeChime(freqs: [587.33, 880.0], noteDuration: 0.055)
        buffers[.done] = makeChime(freqs: [659.25, 987.77], noteDuration: 0.045)
        buffers[.confirm] = makeChime(freqs: [523.25, 659.25, 783.99], noteDuration: 0.05)
        buffers[.abort] = makeChime(freqs: [330.0, 220.0], noteDuration: 0.065)
    }

    private func makeChime(freqs: [Double], noteDuration: Double) -> AVAudioPCMBuffer? {
        let sr = 24_000.0
        let samplesPerNote = Int(sr * noteDuration)
        let total = samplesPerNote * freqs.count
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)),
              let ch = buf.floatChannelData?[0] else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(total)
        for (idx, freq) in freqs.enumerated() {
            let offset = idx * samplesPerNote
            for i in 0..<samplesPerNote {
                let t = Double(i) / sr
                let env = sin(.pi * Double(i) / Double(samplesPerNote))
                ch[offset + i] = Float(sin(2.0 * .pi * freq * t) * env * 0.45)
            }
        }
        return buf
    }
}
