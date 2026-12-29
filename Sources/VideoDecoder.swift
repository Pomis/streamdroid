import CoreMedia
import Foundation
import VideoToolbox

/// Turns the phone's H.264 packets into pictures, one in and one out, so no
/// frame waits for the next one. Used from the stream's reader thread only.
final class VideoDecoder {
    var onFrame: @Sendable (CVPixelBuffer) -> Void = { _ in }
    /// Compressed samples, for recording without a second encode.
    var onSample: (CMSampleBuffer, Bool) -> Void = { _, _ in }
    /// Called when the hardware session resets (e.g. after Mac sleep) and needs
    /// a fresh keyframe from the phone.
    var onNeedsKeyframe: () -> Void = {}

    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?

    deinit { invalidate() }

    func configure(_ packet: Data) {
        let ranges = Self.unitRanges(in: packet)
        let sets: [[UInt8]] = packet.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return ranges.compactMap { range in
                guard [7, 8].contains(bytes[range.lowerBound] & 0x1f) else { return nil }
                return Array(bytes[range])
            }
        }
        guard sets.count >= 2 else { return }
        var format: CMVideoFormatDescription?
        let buffers = sets.map { set -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: set.count)
            _ = buffer.initialize(from: set)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: nil, parameterSetCount: buffers.count,
            parameterSetPointers: buffers.map { UnsafePointer($0.baseAddress!) },
            parameterSetSizes: buffers.map(\.count),
            nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        guard status == noErr, let format else { return }
        self.format = format
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) {
            return
        }
        startSession(format)
    }

    func decode(_ packet: Data, pts: Int64, isKey: Bool) {
        guard let format, let sample = Self.sample(packet, pts: pts, isKey: isKey, format: format) else { return }
        onSample(sample, isKey)
        guard let session else { return }
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._1xRealTimePlayback], infoFlagsOut: nil
        ) { [onFrame] status, _, image, _, _ in
            if status == noErr, let image { onFrame(image) }
        }
        // The system takes the hardware decoder away on sleep.
        if status == kVTInvalidSessionErr {
            startSession(format)
            if isKey, let fresh = self.session {
                _ = VTDecompressionSessionDecodeFrame(
                    fresh, sampleBuffer: sample, flags: [._1xRealTimePlayback], infoFlagsOut: nil
                ) { [onFrame] status, _, image, _, _ in
                    if status == noErr, let image { onFrame(image) }
                }
            } else {
                onNeedsKeyframe()
            }
        }
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
    }

    private func startSession(_ format: CMVideoFormatDescription) {
        invalidate()
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        _ = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, decompressionSessionOut: &session)
        if let session {
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
    }

    private static func sample(
        _ packet: Data, pts: Int64, isKey: Bool, format: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        // The phone separates units with start codes, the Mac wants lengths.
        // Write length-prefixed NAL units straight into one CMBlockBuffer.
        let ranges = unitRanges(in: packet)
        let totalSize = ranges.reduce(0) { $0 + 4 + $1.count }
        guard totalSize > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: totalSize, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: totalSize,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block
        else { return nil }
        var destination: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
            dataPointerOut: &destination) == noErr,
              let destination
        else { return nil }
        packet.withUnsafeBytes { raw in
            guard let source = raw.baseAddress else { return }
            var offset = 0
            for range in ranges {
                var length = UInt32(range.count).bigEndian
                withUnsafeBytes(of: &length) { lenBytes in
                    _ = memcpy(destination.advanced(by: offset), lenBytes.baseAddress!, 4)
                }
                offset += 4
                memcpy(destination.advanced(by: offset), source.advanced(by: range.lowerBound), range.count)
                offset += range.count
            }
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: pts, timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var size = totalSize
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample)
        if let sample, !isKey { sample.setAttachment(kCMSampleAttachmentKey_NotSync) }
        return sample
    }

    /// Returns NAL body byte ranges separated by 00 00 01 or 00 00 00 01.
    private static func unitRanges(in packet: Data) -> [Range<Int>] {
        var starts: [(code: Int, body: Int)] = []
        let valid = packet.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 2 < bytes.count {
                if bytes[i + 2] > 1 {
                    i += 3
                } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                    // Bound the range table as well as the compressed packet.
                    guard starts.count < 4096 else { return false }
                    starts.append((i > 0 && bytes[i - 1] == 0 ? i - 1 : i, i + 3))
                    i += 3
                } else {
                    i += 1
                }
            }
            return true
        }
        guard valid else { return [] }
        return starts.indices.compactMap { index in
            let end = index + 1 < starts.count ? starts[index + 1].code : packet.count
            let begin = starts[index].body
            guard end > begin else { return nil }
            return begin..<end
        }
    }
}

extension CMSampleBuffer {
    func setAttachment(_ key: CFString) {
        guard let array = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: true),
              CFArrayGetCount(array) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
            dictionary, Unmanaged.passUnretained(key).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}
