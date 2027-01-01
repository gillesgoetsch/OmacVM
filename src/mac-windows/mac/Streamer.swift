// Turns the newest picture of the simulator into HEVC frames as fast as the VM takes
// them. It never queues: while frames are on their way, newer pictures replace each
// other, so a slow network lowers the frame rate and not the response.
import CoreVideo
import Foundation
import VideoToolbox

final class Streamer {
    /// Frames that may be on their way to the VM. It takes three for 60 fps, as the VM
    /// acknowledges a frame only once it was shown.
    private static let mostInFlight: UInt32 = 3
    /// A still picture is sent again this often, and each time sharper.
    private static let refinements = 3
    private static let refineAfter: UInt64 = 90_000_000 // ns
    private static let fps = 60
    private static let bitsPerPixel = 0.12
    /// A little under one frame, so a source at exactly this rate loses none.
    private static let interval = UInt64(0.7 * Double(NSEC_PER_SEC) / Double(fps))

    private let simulator: Simulator
    private let wire: Wire
    private let queue = DispatchQueue(label: "mac-windows.stream", qos: .userInteractive)
    private let timer: DispatchSourceTimer

    private var size = (width: 0, height: 0) // as the person sees it, and 0 until the VM asks
    private var turn = 0
    private var encoder: VTCompressionSession?
    private var scaler: VTPixelTransferSession?
    private var turner: VTPixelRotationSession?
    private var pool: CVPixelBufferPool?
    private var turnedPool: CVPixelBufferPool?

    private var dirty = false
    private var wantsKey = true
    private var refine = 0
    private var sequence: UInt32 = 0
    private var acknowledged: UInt32 = 0
    private var lastSent: UInt64 = 0

    init(_ simulator: Simulator, _ wire: Wire) {
        (self.simulator, self.wire) = (simulator, wire)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [self] in pump() }
        timer.resume()
    }

    /// The simulator has a new picture.
    func changed() {
        queue.async { [self] in
            dirty = true
            refine = Self.refinements
            pump()
        }
    }

    func acknowledge(_ sequence: UInt32) {
        queue.async { [self] in
            // Only a frame that was sent, so the VM can't open the window wider.
            guard sequence > acknowledged, sequence <= self.sequence else { return }
            acknowledged = sequence
            pump()
        }
    }

    /// The VM asks for its picture anew when it hears of that. It may have thrown away the
    /// frames before, so they no longer count as on their way.
    func turn(to quarters: Int) { queue.async { (self.turn, self.size, self.acknowledged) = (quarters, (0, 0), self.sequence) } }

    func resize(width: Int, height: Int) {
        queue.async { [self] in
            size = (width & ~1, height & ~1)
            do { try open() } catch { end("\(error)") }
            wantsKey = true
            dirty = true
            pump()
        }
    }

    private func pump() {
        guard size.width > 0, dirty || refine > 0, sequence - acknowledged < Self.mostInFlight else { return }
        let time = now()
        let due = lastSent + (dirty ? Self.interval : Self.refineAfter)
        if time < due { return pump(after: due - time) }
        guard let encoder, let picture = simulator.picture(), let scaled = scale(picture) else { return }

        sequence += 1
        let number = sequence
        if !dirty { refine -= 1 }
        dirty = false
        lastSent = time
        let options = wantsKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        wantsKey = false
        let status = VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: scaled, presentationTimeStamp: CMTime(value: CMTimeValue(time), timescale: CMTimeScale(NSEC_PER_SEC)),
            duration: .invalid, frameProperties: options, infoFlagsOut: nil
        ) { [self] status, flags, sample in
            guard status == noErr, !flags.contains(.frameDropped), let sample, let unit = accessUnit(sample) else {
                // The VM never acknowledges a frame that it does not get.
                queue.async { self.acknowledged = max(self.acknowledged, number); self.dirty = true; self.pump() }
                return
            }
            wire.send(.frame, Data(of: number), unit)
        }
        if status != noErr {
            note("the encoder refused a frame: \(status)")
            acknowledged = number
        }
        if refine > 0 { pump(after: Self.refineAfter) }
    }

    /// Replaces the time that was set before, so a new picture never waits for the
    /// refinement of the last one.
    private func pump(after ns: UInt64) { timer.schedule(deadline: .now() + .nanoseconds(Int(ns))) }

    private func scale(_ picture: CVPixelBuffer) -> CVPixelBuffer? {
        func buffer(_ pool: CVPixelBufferPool?) -> CVPixelBuffer? {
            var made: CVPixelBuffer?
            if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) }
            return made
        }
        guard let scaler, let scaled = buffer(pool), VTPixelTransferSessionTransferImage(scaler, from: picture, to: scaled) == noErr else { return nil }
        if turn == 0 { return scaled }
        guard let turner, let turned = buffer(turnedPool), VTPixelRotationSessionRotateImage(turner, scaled, turned) == noErr else { return nil }
        return turned
    }

    private func open() throws {
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
        let spec = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ] as CFDictionary
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(size.width), height: Int32(size.height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &encoder)
        guard status == noErr, let encoder else { throw WireError("The Mac could not start its video encoder (error \(status)).") }

        let rate = max(4_000_000, Int(Double(size.width * size.height * Self.fps) * Self.bitsPerPixel))
        for (key, value) in [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_ExpectedFrameRate, Self.fps as CFNumber),
            (kVTCompressionPropertyKey_AverageBitRate, rate as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000 as CFNumber),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] as [(CFString, CFTypeRef)] { VTSessionSetProperty(encoder, key: key, value: value) }
        VTCompressionSessionPrepareToEncodeFrames(encoder)

        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler)
        guard let scaler else { throw WireError("The Mac could not start its video scaler.") }
        for (key, value) in [
            (kVTPixelTransferPropertyKey_DownsamplingMode, kVTDownsamplingMode_Average),
            (kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            // The window shows sRGB, so the picture keeps that curve.
            (kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_sRGB),
            (kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] as [(CFString, CFTypeRef)] { VTSessionSetProperty(scaler, key: key, value: value) }

        VTPixelRotationSessionCreate(nil, &turner)
        if let turner {
            VTSessionSetProperty(turner, key: kVTPixelRotationPropertyKey_Rotation, value: [kVTRotation_0, kVTRotation_CW90, kVTRotation_180, kVTRotation_CCW90][turn])
        }
        func makePool(_ width: Int, _ height: Int, _ pool: inout CVPixelBufferPool?) {
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary, &pool)
        }
        makePool(turn % 2 == 0 ? size.width : size.height, turn % 2 == 0 ? size.height : size.width, &pool)
        makePool(size.width, size.height, &turnedPool)
    }

    /// The frame as Annex B, with the parameter sets in front of a key frame.
    private func accessUnit(_ sample: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let start = Data([0, 0, 0, 1])
        var out = Data()
        if attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
            var count = 0, size = 0
            var bytes: UnsafePointer<UInt8>?
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                               parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                                                                   parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let bytes { out += start; out.append(bytes, count: size) }
            }
        }
        var body = Data(count: CMBlockBufferGetDataLength(block))
        let copied = body.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        guard copied == noErr else { return nil }
        // Each NAL unit starts with its length in 4 bytes, as long as a start code.
        var at = 0
        while at + 4 <= body.count {
            let length = body.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
            body.replaceSubrange(at..<at + 4, with: start)
            at += 4 + length
        }
        return out + body
    }
}
