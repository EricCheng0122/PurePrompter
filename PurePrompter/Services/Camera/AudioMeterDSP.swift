import Foundation
import AVFoundation
import Accelerate

struct AudioMeterDSPResult: Equatable {
    let levels: AudioMeterLevels
    let combinedAvgDB: Float
    let combinedPeakDB: Float
}

/// Pure, zero-allocation-in-hot-path stereo/mono PCM audio metering & peak-hold DSP engine.
/// Designed to be owned exclusively by `audioDataQueue` and unit-tested directly without AVFoundation hardware.
final class AudioMeterDSP {
    private var pcmFloatScratch: [Float] = []
    private var ablStorage: UnsafeMutableRawPointer?
    private var ablCapacity: Int = 0

    private var leftPeakHoldValue: Float = 0.0
    private var rightPeakHoldValue: Float = 0.0
    private var leftPeakHoldTime: CFAbsoluteTime = 0
    private var rightPeakHoldTime: CFAbsoluteTime = 0

    let holdDuration: CFAbsoluteTime
    let decayPerSec: Float
    let clipThresholdDB: Float
    let floorDB: Float

    init(
        holdDuration: CFAbsoluteTime = 0.7,
        decayPerSec: Float = 0.65,
        clipThresholdDB: Float = -1.5,
        floorDB: Float = -55.0
    ) {
        self.holdDuration = holdDuration
        self.decayPerSec = decayPerSec
        self.clipThresholdDB = clipThresholdDB
        self.floorDB = floorDB
    }

    deinit {
        ablStorage?.deallocate()
        ablStorage = nil
    }

    func resetPeakHold() {
        leftPeakHoldValue = 0.0
        rightPeakHoldValue = 0.0
        leftPeakHoldTime = 0
        rightPeakHoldTime = 0
    }

    /// Reusable AudioBufferList storage to eliminate per-tick heap allocate/deallocate on `audioDataQueue`.
    private func reusableABLPointer(byteCount: Int) -> UnsafeMutableRawPointer {
        if let existing = ablStorage, ablCapacity >= byteCount {
            return existing
        }
        ablStorage?.deallocate()
        let allocated = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        ablStorage = allocated
        ablCapacity = byteCount
        return allocated
    }

    static func computeChannelRMSAndPeak(
        floatSamples: UnsafePointer<Float>,
        totalSamples: Int,
        stride: Int,
        channelOffset: Int
    ) -> (rms: Float, peak: Float)? {
        let safeStride = max(1, stride)
        let frameCount = totalSamples / safeStride
        guard frameCount > 0, channelOffset >= 0, channelOffset < totalSamples else { return nil }
        let basePtr = floatSamples.advanced(by: channelOffset)
        var rms: Float = 0
        var peak: Float = 0
        vDSP_rmsqv(basePtr, vDSP_Stride(safeStride), &rms, vDSP_Length(frameCount))
        vDSP_maxmgv(basePtr, vDSP_Stride(safeStride), &peak, vDSP_Length(frameCount))
        return (rms, peak)
    }

    static func computeChannelRMSAndPeak(
        int16Samples: UnsafePointer<Int16>,
        totalSamples: Int,
        stride: Int,
        channelOffset: Int,
        scratch: inout [Float]
    ) -> (rms: Float, peak: Float)? {
        let safeStride = max(1, stride)
        let frameCount = totalSamples / safeStride
        guard frameCount > 0, channelOffset >= 0, channelOffset < totalSamples else { return nil }
        if scratch.count < frameCount {
            scratch = [Float](repeating: 0, count: frameCount)
        }
        let basePtr = int16Samples.advanced(by: channelOffset)
        var rms: Float = 0
        var peak: Float = 0
        scratch.withUnsafeMutableBufferPointer { buf in
            guard let dst = buf.baseAddress else { return }
            vDSP_vflt16(basePtr, vDSP_Stride(safeStride), dst, 1, vDSP_Length(frameCount))
            vDSP_rmsqv(dst, 1, &rms, vDSP_Length(frameCount))
            vDSP_maxmgv(dst, 1, &peak, vDSP_Length(frameCount))
        }
        let invMax: Float = 1.0 / 32768.0
        return (rms * invMax, peak * invMax)
    }

    private func computeChannelRMSAndPeak(
        dataPtr: UnsafeMutableRawPointer,
        byteSize: Int,
        isFloat: Bool,
        bitsPerChannel: UInt32,
        stride: Int,
        channelOffset: Int
    ) -> (rms: Float, peak: Float)? {
        if isFloat && bitsPerChannel == 32 {
            let totalSamples = byteSize / MemoryLayout<Float>.size
            return Self.computeChannelRMSAndPeak(
                floatSamples: dataPtr.assumingMemoryBound(to: Float.self),
                totalSamples: totalSamples,
                stride: stride,
                channelOffset: channelOffset
            )
        } else if bitsPerChannel == 16 {
            let totalSamples = byteSize / MemoryLayout<Int16>.size
            return Self.computeChannelRMSAndPeak(
                int16Samples: dataPtr.assumingMemoryBound(to: Int16.self),
                totalSamples: totalSamples,
                stride: stride,
                channelOffset: channelOffset,
                scratch: &pcmFloatScratch
            )
        }
        return nil
    }

    /// Pure DSP level/peak-hold calculation from linear RMS & Peak amplitudes (0.0 ... 1.0+).
    func updateLevels(
        leftRMS: Float,
        leftPeak: Float,
        rightRMS: Float,
        rightPeak: Float,
        isStereo: Bool,
        now: CFAbsoluteTime,
        dt: CFAbsoluteTime
    ) -> AudioMeterDSPResult {
        let leftAvgDB: Float = leftRMS > 1e-8 ? (20.0 * log10(leftRMS)) : -160.0
        let leftPeakDB: Float = leftPeak > 1e-8 ? (20.0 * log10(leftPeak)) : -160.0
        let rightAvgDB: Float = rightRMS > 1e-8 ? (20.0 * log10(rightRMS)) : -160.0
        let rightPeakDB: Float = rightPeak > 1e-8 ? (20.0 * log10(rightPeak)) : -160.0

        let span = max(1.0, abs(floorDB))
        let leftNorm = min(max((leftAvgDB - floorDB) / span, 0.0), 1.0)
        let rightNorm = min(max((rightAvgDB - floorDB) / span, 0.0), 1.0)
        let leftClip = leftPeakDB > clipThresholdDB
        let rightClip = rightPeakDB > clipThresholdDB

        let safeDt = Float(min(max(dt, 0.01), 0.5))

        if leftNorm >= leftPeakHoldValue {
            leftPeakHoldValue = leftNorm
            leftPeakHoldTime = now
        } else if now - leftPeakHoldTime > holdDuration {
            leftPeakHoldValue = max(leftNorm, leftPeakHoldValue - decayPerSec * safeDt)
        }

        if rightNorm >= rightPeakHoldValue {
            rightPeakHoldValue = rightNorm
            rightPeakHoldTime = now
        } else if now - rightPeakHoldTime > holdDuration {
            rightPeakHoldValue = max(rightNorm, rightPeakHoldValue - decayPerSec * safeDt)
        }

        let combinedAvgDB = max(leftAvgDB, rightAvgDB)
        let combinedPeakDB = max(leftPeakDB, rightPeakDB)
        let combinedNorm = max(leftNorm, rightNorm)
        let segments = Int((combinedNorm * 10.0).rounded())
        let clipping = leftClip || rightClip

        let levels = AudioMeterLevels(
            leftLevel: leftNorm,
            rightLevel: rightNorm,
            leftPeak: leftPeakHoldValue,
            rightPeak: rightPeakHoldValue,
            isStereo: isStereo,
            leftClipping: leftClip,
            rightClipping: rightClip,
            activeSegments: segments,
            isClipping: clipping
        )

        return AudioMeterDSPResult(
            levels: levels,
            combinedAvgDB: combinedAvgDB,
            combinedPeakDB: combinedPeakDB
        )
    }

    /// Parses a live CMSampleBuffer (supporting non-interleaved dual-TX USB stereo, interleaved stereo, and mono)
    /// using reusable AudioBufferList storage (Iron Rule #8).
    func process(sampleBuffer: CMSampleBuffer, now: CFAbsoluteTime, dt: CFAbsoluteTime) -> AudioMeterDSPResult? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee

        var neededSize: Int = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, neededSize >= MemoryLayout<AudioBufferList>.size else { return nil }

        let rawABL = reusableABLPointer(byteCount: neededSize)
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !abl.isEmpty else { return nil }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = asbd.mBitsPerChannel

        var leftStats: (rms: Float, peak: Float)?
        var rightStats: (rms: Float, peak: Float)?
        var isStereo = false

        if abl.count >= 2 {
            isStereo = true
            if let d0 = abl[0].mData, abl[0].mDataByteSize > 0 {
                leftStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: 1, channelOffset: 0)
            }
            if let d1 = abl[1].mData, abl[1].mDataByteSize > 0 {
                rightStats = computeChannelRMSAndPeak(dataPtr: d1, byteSize: Int(abl[1].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: 1, channelOffset: 0)
            }
        } else if let d0 = abl[0].mData, abl[0].mDataByteSize > 0 {
            let channels = max(1, Int(asbd.mChannelsPerFrame))
            if channels >= 2 {
                isStereo = true
                leftStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: channels, channelOffset: 0)
                rightStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: channels, channelOffset: 1)
            } else {
                isStereo = false
                leftStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: 1, channelOffset: 0)
                rightStats = leftStats
            }
        }

        // Keep retained blockBuffer alive until all raw pointer reads above have completed
        _ = blockBuffer

        guard let lStats = leftStats else { return nil }
        let rStats = rightStats ?? lStats

        return updateLevels(
            leftRMS: lStats.rms,
            leftPeak: lStats.peak,
            rightRMS: rStats.rms,
            rightPeak: rStats.peak,
            isStereo: isStereo,
            now: now,
            dt: dt
        )
    }
}
