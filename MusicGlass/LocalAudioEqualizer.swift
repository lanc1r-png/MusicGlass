import Foundation
import AVFoundation
import AudioToolbox
import MediaToolbox

/// Opt-in local PCM filter. No tap is installed for the default/off settings,
/// Apple Music, radio, or unsupported PCM layouts. The source file is untouched.
enum LocalAudioEqualizer {
    static func install(on item: AVPlayerItem) {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: PlaybackSettings.eqEnabledKey) else { return }
        let low = defaults.double(forKey: PlaybackSettings.eqLowKey)
        let mid = defaults.double(forKey: PlaybackSettings.eqMidKey)
        let high = defaults.double(forKey: PlaybackSettings.eqHighKey)
        guard low.isFinite, mid.isFinite, high.isFinite,
              abs(low) + abs(mid) + abs(high) > 0.01 else { return }
        let state = TapState(low: low, mid: mid, high: high)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(state).toOpaque(),
            init: { _, info, storage in
                guard let info else { storage.pointee = nil; return }
                _ = Unmanaged<TapState>.fromOpaque(info).retain()
                storage.pointee = info
            },
            finalize: { tap in
                Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let state = Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                state.prepare(format.pointee)
            },
            unprepare: { tap in
                let state = Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                state.clear()
            },
            process: { tap, frameCount, _, buffers, frameCountOut, flagsOut in
                let result = MTAudioProcessingTapGetSourceAudio(tap, frameCount, buffers, flagsOut, nil, frameCountOut)
                guard result == noErr else {
                    frameCountOut.pointee = 0
                    flagsOut.pointee = 0
                    return
                }
                let state = Unmanaged<TapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                if flagsOut.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0 { state.reset() }
                state.process(buffers, frames: frameCountOut.pointee)
            }
        )
        var tap: MTAudioProcessingTap?
        let status = withExtendedLifetime(state) {
            MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                       kMTAudioProcessingTapCreationFlag_PreEffects, &tap)
        }
        guard status == noErr, let tap else { return }

        // iOS 27 can tap the track mix synchronously before inserting the item into AVPlayer.
        // Never mutate an audio mix already in use.
        let parameters = AVMutableAudioMixInputParameters(track: nil)
        parameters.trackID = AVAudioMixInputParametersTrackID.mixID.rawValue
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        item.audioMix = mix
    }

    private final class TapState {
        let low: Double
        let mid: Double
        let high: Double
        private var eq: LocalThreeBandEQ?
        private var states: UnsafeMutablePointer<LocalThreeBandEQ.FilterState>?
        private var channelCount = 0

        init(low: Double, mid: Double, high: Double) {
            self.low = low
            self.mid = mid
            self.high = high
        }

        deinit { clear() }

        /// All allocation occurs in prepare; none in the real-time render callback.
        func prepare(_ format: AudioStreamBasicDescription) {
            clear()
            let channels = Int(format.mChannelsPerFrame)
            let flags = format.mFormatFlags
            let planar = flags & kAudioFormatFlagIsNonInterleaved != 0
            guard (1...8).contains(channels),
                  format.mFormatID == kAudioFormatLinearPCM,
                  flags & kAudioFormatFlagIsFloat != 0,
                  flags & kAudioFormatFlagIsBigEndian == 0,
                  format.mBitsPerChannel == 32,
                  Int(format.mBytesPerFrame) == (planar ? 4 : channels * 4),
                  let filter = LocalThreeBandEQ(sampleRate: format.mSampleRate,
                                               lowDB: low, midDB: mid, highDB: high) else { return }
            let pointer = UnsafeMutablePointer<LocalThreeBandEQ.FilterState>.allocate(capacity: channels)
            pointer.initialize(repeating: .init(), count: channels)
            states = pointer
            channelCount = channels
            eq = filter
        }

        func clear() {
            if let states {
                states.deinitialize(count: channelCount)
                states.deallocate()
            }
            states = nil
            channelCount = 0
            eq = nil
        }

        func reset() {
            guard let states else { return }
            for channel in 0..<channelCount { states[channel] = .init() }
        }

        /// In-place validated Float32 PCM only. Unsupported buffers pass through unchanged.
        func process(_ list: UnsafeMutablePointer<AudioBufferList>, frames: CMItemCount) {
            guard let eq, let states, frames > 0, frames <= 262_144 else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard !buffers.isEmpty, buffers.count <= channelCount else { return }
            var channels = 0
            for buffer in buffers {
                let count = Int(buffer.mNumberChannels)
                guard count > 0, count <= channelCount - channels,
                      let pointer = buffer.mData,
                      Int(bitPattern: pointer) % MemoryLayout<Float>.alignment == 0,
                      Int(buffer.mDataByteSize) >= Int(frames) * count * MemoryLayout<Float>.stride else { return }
                channels += count
            }
            guard channels == channelCount else { return }
            var offset = 0
            for buffer in buffers {
                guard let pointer = buffer.mData else { return }
                let count = Int(buffer.mNumberChannels)
                let samples = pointer.assumingMemoryBound(to: Float.self)
                for frame in 0..<Int(frames) {
                    for channel in 0..<count {
                        let index = frame * count + channel
                        samples[index] = eq.sample(samples[index], state: &states[offset + channel])
                    }
                }
                offset += count
            }
        }
    }
}
