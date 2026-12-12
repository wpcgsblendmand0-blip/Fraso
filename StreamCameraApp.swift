//
//  StreamCameraApp.swift
//  Fraso
//
//  Production-ready, zero-storage optical wireless camera node for iOS 26.0+
//  Swift 6 strict concurrency compliant | Pure Apple SDKs (Zero external dependencies)
//
//  ============================================================================
//  REQUIRED Info.plist KEYS (Do NOT set UIDesignRequiresCompatibility!)
//  ============================================================================
//  <key>NSCameraUsageDescription</key>
//  <string>Fraso needs camera access to capture and stream live 4K HEVC video to your studio receiver.</string>
//  <key>NSMicrophoneUsageDescription</key>
//  <string>Fraso needs microphone access to capture uncompressed 48kHz audio for your live stream.</string>
//  <key>NSLocalNetworkUsageDescription</key>
//  <string>Fraso uses the local network and Tailscale to stream low-latency video to your PC receiver and run the fallback web stream.</string>
//  <key>UIApplicationSupportsIndirectInputEvents</key>
//  <true/>
//  <key>UISupportedInterfaceOrientations</key>
//  <array>
//      <string>UIInterfaceOrientationLandscapeRight</string>
//      <string>UIInterfaceOrientationLandscapeLeft</string>
//      <string>UIInterfaceOrientationPortrait</string>
//  </array>
//  ============================================================================

import AudioToolbox
import AVFoundation
import CoreImage
import CoreMedia
import Metal
import MetalKit
import Network
import Observation
import os
import SwiftUI
import UIKit
import VideoToolbox
import WebKit

// MARK: - App Entry Point

@main
struct FrasoApp: App {
    @State private var engine = FrasoStreamEngine()

    var body: some Scene {
        WindowGroup {
            FrasoRootView(engine: engine)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true
                }
                .onDisappear {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
        }
    }
}

// MARK: - Core Configuration & Telemetry Models

enum StreamResolution: String, CaseIterable, Identifiable, Sendable {
    case uhd4K = "4K"
    case fhd1080p = "1080p"

    var id: String { rawValue }

    var dimensions: CMVideoDimensions {
        switch self {
        case .uhd4K: CMVideoDimensions(width: 3840, height: 2160)
        case .fhd1080p: CMVideoDimensions(width: 1920, height: 1080)
        }
    }

    var preset: AVCaptureSession.Preset {
        switch self {
        case .uhd4K: .hd4K3840x2160
        case .fhd1080p: .hd1920x1080
        }
    }

    var subtitle: String {
        switch self {
        case .uhd4K: "3840×2160"
        case .fhd1080p: "1920×1080"
        }
    }

    func targetBitrate(fps: StreamFrameRate, thermalState: ProcessInfo.ThermalState) -> Int {
        let base: Int = switch (self, fps) {
        case (.uhd4K, .fps60): 22_000_000
        case (.uhd4K, .fps30): 16_000_000
        case (.fhd1080p, .fps60): 12_000_000
        case (.fhd1080p, .fps30): 8_000_000
        }
        // Adapt bitrate only if thermalState reaches .critical
        if thermalState == .critical {
            return Int(Double(base) * 0.6)
        }
        return base
    }
}

enum StreamFrameRate: Int, CaseIterable, Identifiable, Sendable {
    case fps60 = 60
    case fps30 = 30

    var id: Int { rawValue }
    var label: String { "\(rawValue) FPS" }
}

enum TelemetryConnectionState: Equatable, Sendable {
    case disconnected   // RED (#FF3B30): Idle / Disconnected / No network path
    case handshaking    // YELLOW (#FFCC00): Path reachable, handshake active, awaiting PC studio ACK
    case streaming      // GREEN (#34C759): Live frame & audio delivery confirmed

    var color: Color {
        switch self {
        case .disconnected: Color(red: 1.0, green: 0.231, blue: 0.188) // #FF3B30
        case .handshaking: Color(red: 1.0, green: 0.800, blue: 0.0)    // #FFCC00
        case .streaming: Color(red: 0.204, green: 0.780, blue: 0.349)  // #34C759
        }
    }

    var label: String {
        switch self {
        case .disconnected: "OFFLINE"
        case .handshaking: "HANDSHAKE"
        case .streaming: "LIVE"
        }
    }
}

enum TransportScheme: String, Sendable {
    case udp
    case tcp
    case srt
    case rtmp

    var usesTCP: Bool {
        switch self {
        case .tcp, .rtmp: true
        case .udp, .srt: false
        }
    }
}

struct ParsedEndpoint: Sendable, Equatable {
    let rawInput: String
    let scheme: TransportScheme
    let host: String
    let port: UInt16

    static func parse(_ input: String) -> ParsedEndpoint? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var scheme: TransportScheme = .udp
        var remainder = trimmed

        if let range = trimmed.range(of: "://") {
            let prefix = String(trimmed[..<range.lowerBound]).lowercased()
            remainder = String(trimmed[range.upperBound...])
            switch prefix {
            case "tcp": scheme = .tcp
            case "srt": scheme = .srt
            case "rtmp": scheme = .rtmp
            default: scheme = .udp
            }
        }

        // Strip any trailing path
        if let slashIdx = remainder.firstIndex(of: "/") {
            remainder = String(remainder[..<slashIdx])
        }

        // Split host:port (supporting IPv6 bracketed or standard host:port)
        var host = remainder
        var port: UInt16 = 9000

        if remainder.hasPrefix("["), let closeBracket = remainder.firstIndex(of: "]") {
            host = String(remainder[remainder.index(after: remainder.startIndex)..<closeBracket])
            let afterBracket = remainder[remainder.index(after: closeBracket)...]
            if afterBracket.hasPrefix(":"), let parsedPort = UInt16(afterBracket.dropFirst()) {
                port = parsedPort
            }
        } else if let colonIdx = remainder.lastIndex(of: ":") {
            let potentialPort = String(remainder[remainder.index(after: colonIdx)...])
            if let parsedPort = UInt16(potentialPort) {
                host = String(remainder[..<colonIdx])
                port = parsedPort
            }
        }

        guard !host.isEmpty else { return nil }
        return ParsedEndpoint(rawInput: trimmed, scheme: scheme, host: host, port: port)
    }
}

struct DiagnosticReport: Sendable {
    let timestamp: Date
    let endpointSummary: String
    let pathAvailable: Bool
    let interfaceType: String
    let rttMilliseconds: Double?
    let receiverAcked: Bool
    let statusMessage: String
}

struct TrackedFace: Identifiable, Sendable {
    let id: Int
    /// Normalized rect in preview view coordinates (0...1, origin top-left)
    let normalizedRect: CGRect
    let rollAngle: CGFloat?
    let yawAngle: CGFloat?
}

// MARK: - Fraso Binary Wire Protocol

/// Lightweight deterministic framing header for zero-copy HEVC + AAC-LC delivery over UDP/TCP.
/// Header (24 bytes, big-endian):
/// [0..3]   Magic: "FRSO" (0x46 0x52 0x53 0x4F)
/// [4]      PacketType: 0x01 = Video HEVC Annex-B, 0x02 = Audio AAC-LC ADTS, 0x03 = Handshake/Ping, 0x04 = Studio ACK
/// [5]      Flags: bit 0 = Keyframe (IDR)
/// [6..7]   Reserved (0)
/// [8..11]  SequenceNumber (UInt32)
/// [12..19] PresentationTimestampUs (UInt64)
/// [20..23] PayloadLength (UInt32)
enum FrasoWirePacket {
    static let magic: UInt32 = 0x4652534F // "FRSO"
    static let headerSize = 24

    enum PacketType: UInt8 {
        case videoHEVC = 0x01
        case audioAAC = 0x02
        case handshake = 0x03
        case studioAck = 0x04
    }

    static func encode(
        type: PacketType,
        isKeyframe: Bool,
        sequence: UInt32,
        ptsMicroseconds: UInt64,
        payload: Data
    ) -> Data {
        var packet = Data(capacity: headerSize + payload.count)
        var magicBE = magic.bigEndian
        packet.append(Data(bytes: &magicBE, count: 4))
        packet.append(type.rawValue)
        packet.append(isKeyframe ? 0x01 : 0x00)
        packet.append(0x00)
        packet.append(0x00)

        var seqBE = sequence.bigEndian
        packet.append(Data(bytes: &seqBE, count: 4))

        var ptsBE = ptsMicroseconds.bigEndian
        packet.append(Data(bytes: &ptsBE, count: 8))

        var lenBE = UInt32(payload.count).bigEndian
        packet.append(Data(bytes: &lenBE, count: 4))

        packet.append(payload)
        return packet
    }

    static func isValidAck(_ data: Data) -> Bool {
        guard data.count >= headerSize else { return false }
        let magicVal = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian }
        let typeByte = data[4]
        return magicVal == magic && typeByte == PacketType.studioAck.rawValue
    }
}

// MARK: - Zero-Copy Metal Camera Preview

final class MetalPreviewRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let bufferLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private weak var mtkView: MTKView?

    private static let metalShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct Uniforms {
        float2 scale;
    };

    vertex VertexOut frasoVertex(uint vid [[vertex_id]], constant Uniforms &uniforms [[buffer(0)]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 texCoords[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vid] * uniforms.scale, 0.0, 1.0);
        out.texCoord = texCoords[vid];
        return out;
    }

    fragment float4 frasoFragmentYCbCr(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> yTex [[texture(0)]],
        texture2d<float, access::sample> cbcrTex [[texture(1)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float y = yTex.sample(s, in.texCoord).r;
        float2 cbcr = cbcrTex.sample(s, in.texCoord).rg - float2(0.5, 0.5);

        // BT.709 Video Range -> RGB
        float yScaled = (y - 0.062745) * 1.164384;
        float r = yScaled + 1.792741 * cbcr.y;
        float g = yScaled - 0.213249 * cbcr.x - 0.532909 * cbcr.y;
        float b = yScaled + 2.112402 * cbcr.x;

        return float4(saturate(float3(r, g, b)), 1.0);
    }
    """

    init?(mtkView: MTKView) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let textureCache = cache else {
            return nil
        }

        do {
            let library = try device.makeLibrary(source: Self.metalShaderSource, options: nil)
            guard let vertexFn = library.makeFunction(name: "frasoVertex"),
                  let fragmentFn = library.makeFunction(name: "frasoFragmentYCbCr") else {
                return nil
            }

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
            let pipeline = try device.makeRenderPipelineState(descriptor: desc)

            self.device = device
            self.commandQueue = queue
            self.pipelineState = pipeline
            self.textureCache = textureCache
            self.mtkView = mtkView
        } catch {
            return nil
        }

        super.init()
        mtkView.device = device
        mtkView.framebufferOnly = true
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = true
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.delegate = self
    }

    func enqueueFrame(_ pixelBuffer: CVPixelBuffer) {
        bufferLock.lock()
        latestPixelBuffer = pixelBuffer
        bufferLock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.mtkView?.setNeedsDisplay()
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard view.drawableSize.width > 0, view.drawableSize.height > 0 else { return }

        bufferLock.lock()
        let pixelBuffer = latestPixelBuffer
        bufferLock.unlock()

        guard let pixelBuffer,
              CVPixelBufferGetPlaneCount(pixelBuffer) >= 2,
              let drawable = view.currentDrawable,
              let renderPass = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else {
            encoder.endEncoding()
            return
        }

        var yTexRef: CVMetalTexture?
        var cbcrTexRef: CVMetalTexture?

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .r8Unorm, width, height, 0, &yTexRef
        )
        let cbcrStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .rg8Unorm, width / 2, height / 2, 1, &cbcrTexRef
        )

        guard yStatus == kCVReturnSuccess,
              cbcrStatus == kCVReturnSuccess,
              let yRef = yTexRef,
              let cbcrRef = cbcrTexRef,
              let yTexture = CVMetalTextureGetTexture(yRef),
              let cbcrTexture = CVMetalTextureGetTexture(cbcrRef) else {
            encoder.endEncoding()
            return
        }

        // Aspect-fill scaling to match edge-to-edge full screen without distortion
        let drawableSize = view.drawableSize
        let viewAspect = Float(drawableSize.width / max(drawableSize.height, 1))
        let texAspect = Float(width) / Float(height)
        var scale = SIMD2<Float>(1.0, 1.0)
        if texAspect > viewAspect {
            scale.x = texAspect / max(viewAspect, 0.001)
        } else {
            scale.y = viewAspect / max(texAspect, 0.001)
        }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        encoder.setFragmentTexture(yTexture, index: 0)
        encoder.setFragmentTexture(cbcrTexture, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
        CVMetalTextureCacheFlush(textureCache, 0)
    }
}

struct MetalCameraPreviewView: UIViewRepresentable {
    let onRendererReady: (MetalPreviewRenderer) -> Void

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.contentMode = .scaleAspectFill
        view.backgroundColor = .black
        if let renderer = MetalPreviewRenderer(mtkView: view) {
            context.coordinator.renderer = renderer
            onRendererReady(renderer)
        }
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var renderer: MetalPreviewRenderer?
    }
}

// MARK: - Hardware VideoToolbox HEVC Encoder

final class HEVCEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var currentWidth: Int32 = 0
    private var currentHeight: Int32 = 0
    private var currentBitrate: Int = 22_000_000
    private var forceNextKeyframe = false
    private let onEncodedFrame: @Sendable (Data, Bool, UInt64) -> Void

    init(onEncodedFrame: @escaping @Sendable (Data, Bool, UInt64) -> Void) {
        self.onEncodedFrame = onEncodedFrame
    }

    deinit {
        invalidate()
    }

    func configure(width: Int32, height: Int32, fps: Int, bitrate: Int) {
        lock.lock()
        defer { lock.unlock() }
        if session != nil && currentWidth == width && currentHeight == height {
            if currentBitrate != bitrate, let session {
                currentBitrate = bitrate
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
                let dataRateLimits = [bitrate * 2 / 8, 1] as CFArray
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits)
            }
            return
        }

        if let existing = session {
            VTCompressionSessionInvalidate(existing)
            session = nil
        }

        var newSession: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let imageBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true
        ]

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: imageBufferAttrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: Self.compressionOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &newSession
        )

        guard status == noErr, let created = newSession else { return }

        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 2) as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2.0 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        let dataRateLimits = [bitrate * 2 / 8, 1] as CFArray
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits)

        VTCompressionSessionPrepareToEncodeFrames(created)

        session = created
        currentWidth = width
        currentHeight = height
        currentBitrate = bitrate
    }

    func requestKeyframe() {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer, pts: CMTime, duration: CMTime) {
        lock.lock()
        let activeSession = session
        let shouldForceKeyframe = forceNextKeyframe
        forceNextKeyframe = false
        lock.unlock()

        guard let activeSession else { return }

        var frameProps: CFDictionary?
        if shouldForceKeyframe {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }

        VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
    }

    func invalidate() {
        lock.lock()
        if let active = session {
            VTCompressionSessionCompleteFrames(active, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(active)
            session = nil
        }
        lock.unlock()
    }

    private static let compressionOutputCallback: VTCompressionOutputCallback = { refcon, _, status, infoFlags, sampleBuffer in
        guard status == noErr,
              !infoFlags.contains(.frameDropped),
              let refcon,
              let sampleBuffer else {
            return
        }
        let encoder = Unmanaged<HEVCEncoder>.fromOpaque(refcon).takeUnretainedValue()
        encoder.handleEncodedSampleBuffer(sampleBuffer)
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isNotSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !isNotSync

        var annexBData = Data()
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

        // Prepend VPS, SPS, PPS on keyframes for instant decoder recovery
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var parameterSetCount = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<parameterSetCount {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let ptr, size > 0 {
                    annexBData.append(contentsOf: startCode)
                    annexBData.append(ptr, count: size)
                }
            }
        }

        // Convert HVCC length-prefixed NALUs to Annex-B byte stream
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLength, dataPointerOut: &dataPointer) == noErr,
              let rawPtr = dataPointer else {
            return
        }

        var offset = 0
        let naluHeaderLength = 4
        while offset + naluHeaderLength <= totalLength {
            var naluLengthBE: UInt32 = 0
            memcpy(&naluLengthBE, rawPtr.advanced(by: offset), naluHeaderLength)
            let naluLength = Int(CFSwapInt32BigToHost(naluLengthBE))
            offset += naluHeaderLength

            guard naluLength > 0, offset + naluLength <= totalLength else { break }
            annexBData.append(contentsOf: startCode)
            rawPtr.advanced(by: offset).withMemoryRebound(to: UInt8.self, capacity: naluLength) { u8Ptr in
                annexBData.append(u8Ptr, count: naluLength)
            }
            offset += naluLength
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000.0))
        onEncodedFrame(annexBData, isKeyframe, ptsUs)
    }
}

// MARK: - Hardware AudioToolbox AAC-LC Encoder (48kHz PCM -> 256kbps AAC-LC ADTS)

final class AACEncoder: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: AudioConverterRef?
    private var outputBufferSize: Int = 2048
    private var sampleRate: Float64 = 48_000
    private var channels: UInt32 = 1
    private let bitrate: UInt32 = 192_000
    private let onEncodedAudio: @Sendable (Data, UInt64) -> Void

    private struct ConverterInputContext {
        var dataPointer: UnsafeMutableRawPointer
        var byteSize: UInt32
        var consumed: Bool
    }

    init(onEncodedAudio: @escaping @Sendable (Data, UInt64) -> Void) {
        self.onEncodedAudio = onEncodedAudio
    }

    deinit {
        invalidate()
    }

    func encode(sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }

        var inASBD = asbdPtr.pointee
        ensureConverter(for: &inASBD)

        var blockBuffer: CMBlockBuffer?
        var audioBufferList = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )

        guard status == noErr,
              let dataPtr = audioBufferList.mBuffers.mData,
              audioBufferList.mBuffers.mDataByteSize > 0 else {
            return
        }

        lock.lock()
        let activeConverter = converter
        lock.unlock()
        guard let activeConverter else { return }

        var inputCtx = ConverterInputContext(
            dataPointer: dataPtr,
            byteSize: audioBufferList.mBuffers.mDataByteSize,
            consumed: false
        )

        var outData = Data(count: outputBufferSize)
        var outPacketCount: UInt32 = 1
        var outPacketDesc = AudioStreamPacketDescription()

        let convStatus = outData.withUnsafeMutableBytes { rawOut in
            var outBufferList = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: channels,
                    mDataByteSize: UInt32(outputBufferSize),
                    mData: rawOut.baseAddress
                )
            )
            return withUnsafeMutablePointer(to: &inputCtx) { ctxPtr in
                AudioConverterFillComplexBuffer(
                    activeConverter,
                    Self.inputDataProc,
                    ctxPtr,
                    &outPacketCount,
                    &outBufferList,
                    &outPacketDesc
                )
            }
        }

        guard convStatus == noErr, outPacketCount > 0, outPacketDesc.mDataByteSize > 0 else { return }

        let aacLength = Int(outPacketDesc.mDataByteSize)
        let adtsHeader = Self.makeADTSHeader(
            aacLength: aacLength,
            sampleRate: Int(sampleRate),
            channels: Int(channels)
        )
        var packet = Data(capacity: adtsHeader.count + aacLength)
        packet.append(adtsHeader)
        packet.append(outData.prefix(aacLength))

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000.0))
        onEncodedAudio(packet, ptsUs)
    }

    func invalidate() {
        lock.lock()
        if let active = converter {
            AudioConverterDispose(active)
            converter = nil
        }
        lock.unlock()
    }

    private func ensureConverter(for inASBD: inout AudioStreamBasicDescription) {
        lock.lock()
        defer { lock.unlock() }
        if converter != nil && sampleRate == inASBD.mSampleRate && channels == inASBD.mChannelsPerFrame {
            return
        }
        if let existing = converter {
            AudioConverterDispose(existing)
            converter = nil
        }

        sampleRate = inASBD.mSampleRate > 0 ? inASBD.mSampleRate : 48_000
        channels = max(1, min(2, inASBD.mChannelsPerFrame))

        var outASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )

        var newConverter: AudioConverterRef?
        let status = AudioConverterNew(&inASBD, &outASBD, &newConverter)
        guard status == noErr, let created = newConverter else { return }

        var targetBitrate = bitrate
        AudioConverterSetProperty(created, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &targetBitrate)

        var maxPacketSize: UInt32 = 0
        var propSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioConverterGetProperty(created, kAudioConverterPropertyMaximumOutputPacketSize, &propSize, &maxPacketSize) == noErr,
           maxPacketSize > 0 {
            outputBufferSize = Int(maxPacketSize)
        }
        converter = created
    }

    private static let inputDataProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, _, inUserData in
        guard let inUserData else { return noErr }
        let ctx = inUserData.assumingMemoryBound(to: ConverterInputContext.self)
        if ctx.pointee.consumed {
            ioNumberDataPackets.pointee = 0
            return noErr
        }
        ctx.pointee.consumed = true
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = 1
        ioData.pointee.mBuffers.mDataByteSize = ctx.pointee.byteSize
        ioData.pointee.mBuffers.mData = ctx.pointee.dataPointer
        return noErr
    }

    private static func makeADTSHeader(aacLength: Int, sampleRate: Int, channels: Int) -> Data {
        let packetLen = aacLength + 7
        let freqIdx: Int = switch sampleRate {
        case 96_000: 0
        case 88_200: 1
        case 64_000: 2
        case 48_000: 3
        case 44_100: 4
        case 32_000: 5
        case 24_000: 6
        case 22_050: 7
        case 16_000: 8
        default: 3
        }
        let profile = 2 // AAC-LC
        var bytes = [UInt8](repeating: 0, count: 7)
        bytes[0] = 0xFF
        bytes[1] = 0xF1 // MPEG-4, Layer 0, no CRC
        bytes[2] = UInt8(((profile - 1) << 6) + (freqIdx << 2) + (channels >> 2))
        bytes[3] = UInt8(((channels & 3) << 6) + (packetLen >> 11))
        bytes[4] = UInt8((packetLen & 0x7FF) >> 3)
        bytes[5] = UInt8(((packetLen & 7) << 5) + 0x1F)
        bytes[6] = 0xFC
        return Data(bytes)
    }
}

// MARK: - Resilient Network Transport (NWConnection + NWPathMonitor + Backoff + Pacing)

final class StreamTransportClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.fraso.network.transport", qos: .userInteractive)
    private let pathMonitor = NWPathMonitor()
    private let stateLock = OSAllocatedUnfairLock(initialState: TransportInternalState())

    private struct TransportInternalState {
        var isActive = false
        var endpoint: ParsedEndpoint?
        var connection: NWConnection?
        var pathSatisfied = false
        var interfaceDescription = "Unknown"
        var reconnectAttempt = 0
        var inFlightSends = 0
        var sequenceNumber: UInt32 = 0
        var lastAckTime: Date?
        var bytesSentInWindow: Int = 0
        var windowStart: Date = Date()
    }

    private var heartbeatTimer: DispatchSourceTimer?
    private let onTelemetryStateChanged: @Sendable (TelemetryConnectionState) -> Void
    private let onBitrateSample: @Sendable (Double) -> Void
    private let onCongestionRecoveryNeeded: @Sendable () -> Void

    init(
        onTelemetryStateChanged: @escaping @Sendable (TelemetryConnectionState) -> Void,
        onBitrateSample: @escaping @Sendable (Double) -> Void,
        onCongestionRecoveryNeeded: @escaping @Sendable () -> Void
    ) {
        self.onTelemetryStateChanged = onTelemetryStateChanged
        self.onBitrateSample = onBitrateSample
        self.onCongestionRecoveryNeeded = onCongestionRecoveryNeeded

        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }
        pathMonitor.start(queue: queue)
    }

    deinit {
        pathMonitor.cancel()
        stop()
    }

    var currentPathInfo: (satisfied: Bool, interface: String) {
        stateLock.withLock { ($0.pathSatisfied, $0.interfaceDescription) }
    }

    func start(endpoint: ParsedEndpoint) {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownConnection()
            self.stateLock.withLock {
                $0.isActive = true
                $0.endpoint = endpoint
                $0.reconnectAttempt = 0
                $0.lastAckTime = nil
                $0.inFlightSends = 0
                $0.bytesSentInWindow = 0
                $0.windowStart = Date()
            }
            self.openConnection(endpoint: endpoint)
            self.startHeartbeat()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.withLock {
                $0.isActive = false
                $0.endpoint = nil
                $0.lastAckTime = nil
                $0.inFlightSends = 0
            }
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
            self.teardownConnection()
            self.onTelemetryStateChanged(.disconnected)
            self.onBitrateSample(0)
        }
    }

    func sendMediaFrame(
        type: FrasoWirePacket.PacketType,
        isKeyframe: Bool,
        ptsMicroseconds: UInt64,
        payload: Data
    ) {
        let snapshot = stateLock.withLock { state -> (NWConnection?, Bool, UInt32)? in
            guard state.isActive, let conn = state.connection else { return nil }
            // Adaptive send-buffer pacing: drop non-IDR frames if network is congested (> 12 in-flight)
            if state.inFlightSends >= 12 && !isKeyframe && type == .videoHEVC {
                return (nil, true, 0)
            }
            state.sequenceNumber &+= 1
            state.inFlightSends += 1
            return (conn, false, state.sequenceNumber)
        }

        guard let (maybeConn, droppedForCongestion, seq) = snapshot else { return }
        if droppedForCongestion {
            onCongestionRecoveryNeeded()
            return
        }
        guard let conn = maybeConn else { return }

        let packet = FrasoWirePacket.encode(
            type: type,
            isKeyframe: isKeyframe,
            sequence: seq,
            ptsMicroseconds: ptsMicroseconds,
            payload: payload
        )

        let packetBytes = packet.count
        conn.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            let bitrateMbps: Double? = self.stateLock.withLock { state in
                state.inFlightSends = max(0, state.inFlightSends - 1)
                state.bytesSentInWindow += packetBytes
                let elapsed = Date().timeIntervalSince(state.windowStart)
                if elapsed >= 1.0 {
                    let mbps = (Double(state.bytesSentInWindow) * 8.0) / (elapsed * 1_000_000.0)
                    state.bytesSentInWindow = 0
                    state.windowStart = Date()
                    return mbps
                }
                return nil
            }
            if let mbps = bitrateMbps {
                self.onBitrateSample(mbps)
            }
            if error != nil {
                self.scheduleReconnect()
            }
        })
    }

    func runDiagnostics(endpoint: ParsedEndpoint) async -> DiagnosticReport {
        let (pathOk, iface) = currentPathInfo
        let start = ContinuousClock.now
        let params: NWParameters = endpoint.scheme.usesTCP ? .tcp : .udp
        params.serviceClass = .interactiveVideo

        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            return DiagnosticReport(
                timestamp: Date(),
                endpointSummary: "\(endpoint.host):\(endpoint.port)",
                pathAvailable: pathOk,
                interfaceType: iface,
                rttMilliseconds: nil,
                receiverAcked: false,
                statusMessage: "Invalid port number."
            )
        }

        let probeConn = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: params)

        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (DiagnosticReport) -> Void = { report in
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    probeConn.cancel()
                    continuation.resume(returning: report)
                }
            }

            // 2.5s diagnostic timeout
            self.queue.asyncAfter(deadline: .now() + 2.5) {
                finish(DiagnosticReport(
                    timestamp: Date(),
                    endpointSummary: "\(endpoint.host):\(endpoint.port)",
                    pathAvailable: pathOk,
                    interfaceType: iface,
                    rttMilliseconds: nil,
                    receiverAcked: false,
                    statusMessage: pathOk
                        ? "Tunnel reachable, but no studio receiver ACK within 2.5s."
                        : "No active network path available."
                ))
            }

            probeConn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let handshake = FrasoWirePacket.encode(
                        type: .handshake,
                        isKeyframe: false,
                        sequence: 0,
                        ptsMicroseconds: 0,
                        payload: Data("FRASO_PING".utf8)
                    )
                    probeConn.send(content: handshake, completion: .contentProcessed { _ in
                        let elapsed = ContinuousClock.now - start
                        let ms = Double(elapsed.components.seconds) * 1000.0
                            + Double(elapsed.components.attoseconds) / 1e15

                        probeConn.receive(minimumIncompleteLength: 1, maximumLength: 256) { data, _, _, _ in
                            let acked = data.map(FrasoWirePacket.isValidAck) ?? false
                            finish(DiagnosticReport(
                                timestamp: Date(),
                                endpointSummary: "\(endpoint.host):\(endpoint.port)",
                                pathAvailable: pathOk,
                                interfaceType: iface,
                                rttMilliseconds: ms,
                                receiverAcked: acked,
                                statusMessage: acked
                                    ? "Studio receiver acknowledged handshake."
                                    : "Endpoint reachable (UDP/TCP open); awaiting studio software."
                            ))
                        }
                    })
                case .failed(let err):
                    finish(DiagnosticReport(
                        timestamp: Date(),
                        endpointSummary: "\(endpoint.host):\(endpoint.port)",
                        pathAvailable: pathOk,
                        interfaceType: iface,
                        rttMilliseconds: nil,
                        receiverAcked: false,
                        statusMessage: "Connection failed: \(err.localizedDescription)"
                    ))
                default:
                    break
                }
            }
            probeConn.start(queue: self.queue)
        }
    }

    private func handlePathUpdate(_ path: NWPath) {
        let satisfied = path.status == .satisfied
        let iface: String = if path.usesInterfaceType(.wifi) {
            "Wi-Fi"
        } else if path.usesInterfaceType(.cellular) {
            "Cellular"
        } else if path.usesInterfaceType(.wiredEthernet) {
            "Ethernet"
        } else if path.usesInterfaceType(.other) {
            "VPN / Tailscale"
        } else {
            "None"
        }

        let active = stateLock.withLock { state -> Bool in
            state.pathSatisfied = satisfied
            state.interfaceDescription = iface
            return state.isActive
        }

        if active && !satisfied {
            onTelemetryStateChanged(.disconnected)
        } else if active && satisfied {
            scheduleReconnect()
        }
    }

    private func openConnection(endpoint: ParsedEndpoint) {
        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            onTelemetryStateChanged(.disconnected)
            return
        }

        let params: NWParameters = endpoint.scheme.usesTCP ? .tcp : .udp
        params.serviceClass = .interactiveVideo
        params.allowLocalEndpointReuse = true

        let conn = NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: params)
        stateLock.withLock { $0.connection = conn }

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.stateLock.withLock { $0.reconnectAttempt = 0 }
                self.onTelemetryStateChanged(.handshaking)
                self.sendHandshake(on: conn)
                self.listenForAck(on: conn)
            case .waiting:
                self.onTelemetryStateChanged(.handshaking)
            case .failed:
                self.onTelemetryStateChanged(.disconnected)
                self.scheduleReconnect()
            case .cancelled:
                break
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func sendHandshake(on conn: NWConnection) {
        let payload = Data("FRASO_HELLO_4K60".utf8)
        let packet = FrasoWirePacket.encode(
            type: .handshake,
            isKeyframe: false,
            sequence: 0,
            ptsMicroseconds: 0,
            payload: payload
        )
        conn.send(content: packet, completion: .contentProcessed { _ in })
    }

    private func listenForAck(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 512) { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, FrasoWirePacket.isValidAck(data) {
                self.stateLock.withLock { $0.lastAckTime = Date() }
                self.onTelemetryStateChanged(.streaming)
            }
            if error == nil {
                let isActive = self.stateLock.withLock { $0.isActive }
                if isActive {
                    self.listenForAck(on: conn)
                }
            }
        }
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let snapshot = self.stateLock.withLock { state -> (Bool, NWConnection?, Date?) in
                (state.isActive, state.connection, state.lastAckTime)
            }
            guard snapshot.0, let conn = snapshot.1 else { return }
            self.sendHandshake(on: conn)

            // If we haven't received a studio ACK in > 4 seconds, transition to YELLOW handshaking
            if let lastAck = snapshot.2, Date().timeIntervalSince(lastAck) < 4.0 {
                self.onTelemetryStateChanged(.streaming)
            } else if conn.state == .ready {
                self.onTelemetryStateChanged(.handshaking)
            }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func scheduleReconnect() {
        let delayInfo = stateLock.withLock { state -> (Bool, ParsedEndpoint?, TimeInterval) in
            guard state.isActive, let ep = state.endpoint else { return (false, nil, 0) }
            state.reconnectAttempt = min(state.reconnectAttempt + 1, 5)
            let backoff = min(pow(2.0, Double(state.reconnectAttempt - 1)) * 0.5, 8.0)
            return (true, ep, backoff)
        }
        guard delayInfo.0, let endpoint = delayInfo.1 else { return }

        queue.asyncAfter(deadline: .now() + delayInfo.2) { [weak self] in
            guard let self else { return }
            let stillActive = self.stateLock.withLock { $0.isActive }
            guard stillActive else { return }
            self.teardownConnection()
            self.openConnection(endpoint: endpoint)
        }
    }

    private func teardownConnection() {
        let conn = stateLock.withLock { state -> NWConnection? in
            let c = state.connection
            state.connection = nil
            return c
        }
        conn?.cancel()
    }
}

// MARK: - Fallback Local HTTP / MJPEG Web Stream Server (NWListener)

final class FallbackWebStreamServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.fraso.fallback.http", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = OSAllocatedUnfairLock(initialState: ServerState())

    private struct ServerState {
        var listener: NWListener?
        var streamClients: [ObjectIdentifier: NWConnection] = [:]
        var isEnabled = false
        var lastFrameTime: TimeInterval = 0
    }

    let port: UInt16 = 8080

    var isRunning: Bool {
        lock.withLock { $0.isEnabled }
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let alreadyRunning = self.lock.withLock { $0.listener != nil }
            guard !alreadyRunning else { return }

            guard let nwPort = NWEndpoint.Port(rawValue: self.port),
                  let listener = try? NWListener(using: .tcp, on: nwPort) else {
                return
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleNewClient(conn)
            }
            listener.start(queue: self.queue)
            self.lock.withLock {
                $0.listener = listener
                $0.isEnabled = true
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            let (listener, clients) = self.lock.withLock { state -> (NWListener?, [NWConnection]) in
                let l = state.listener
                let c = Array(state.streamClients.values)
                state.listener = nil
                state.streamClients.removeAll()
                state.isEnabled = false
                return (l, c)
            }
            listener?.cancel()
            clients.forEach { $0.cancel() }
        }
    }

    /// Only compresses a JPEG frame if fallback mode is active AND at least one browser client is connected.
    func submitPreviewBufferIfNeeded(_ pixelBuffer: CVPixelBuffer) {
        let shouldProcess = lock.withLock { state -> Bool in
            guard state.isEnabled, !state.streamClients.isEmpty else { return false }
            let now = CACurrentMediaTime()
            // Cap fallback browser stream at 24fps to preserve zero-heat budget
            guard now - state.lastFrameTime >= (1.0 / 24.0) else { return false }
            state.lastFrameTime = now
            return true
        }
        guard shouldProcess else { return }

        queue.async { [weak self] in
            guard let self else { return }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let jpeg = self.ciContext.jpegRepresentation(
                of: ciImage,
                colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.72]
            ) else { return }

            let header = "--frasoframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n"
            var framePacket = Data(header.utf8)
            framePacket.append(jpeg)
            framePacket.append(Data("\r\n".utf8))

            let clients = self.lock.withLock { Array($0.streamClients.values) }
            for client in clients {
                client.send(content: framePacket, completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        self?.removeClient(client)
                    }
                })
            }
        }
    }

    private func handleNewClient(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, let request = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }

            if request.contains("GET /stream") {
                let responseHeader = """
                HTTP/1.1 200 OK\r
                Content-Type: multipart/x-mixed-replace; boundary=frasoframe\r
                Cache-Control: no-cache, private\r
                Connection: close\r\n\r\n
                """
                conn.send(content: Data(responseHeader.utf8), completion: .contentProcessed { [weak self] err in
                    if err == nil {
                        self?.lock.withLock {
                            $0.streamClients[ObjectIdentifier(conn)] = conn
                        }
                    } else {
                        conn.cancel()
                    }
                })
            } else {
                let html = """
                <!DOCTYPE html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
                <title>Fraso Fallback Stream</title>
                <style>body{margin:0;background:#000;color:#fff;font-family:-apple-system,sans-serif;display:flex;flex-direction:column;align-items:center;justify-content:center;height:100vh}
                img{width:100%;max-height:85vh;object-fit:contain;border-radius:12px}
                .badge{position:fixed;top:14px;left:14px;background:rgba(30,30,30,0.72);padding:6px 12px;border-radius:999px;font-size:12px;backdrop-filter:blur(12px)}</style>
                </head><body><div class="badge">FRASO FALLBACK BRIDGE • LIVE</div><img src="/stream" /></body></html>
                """
                let httpResponse = """
                HTTP/1.1 200 OK\r
                Content-Type: text/html; charset=utf-8\r
                Content-Length: \(html.utf8.count)\r
                Connection: close\r\n\r\n\(html)
                """
                conn.send(content: Data(httpResponse.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
    }

    private func removeClient(_ conn: NWConnection) {
        lock.withLock {
            _ = $0.streamClients.removeValue(forKey: ObjectIdentifier(conn))
        }
        conn.cancel()
    }
}

// MARK: - Main Stream Engine (AVFoundation + Smart Focus Lock + Face Tracking + Pipeline)

@Observable
@MainActor
final class FrasoStreamEngine: NSObject {
    // UI State
    var selectedResolution: StreamResolution = .uhd4K
    var selectedFrameRate: StreamFrameRate = .fps60
    var destinationURLString: String = "udp://100.64.0.1:9000"
    var telemetryState: TelemetryConnectionState = .disconnected
    var isStreaming: Bool = false
    var elapsedSeconds: Int = 0
    var currentBitrateMbps: Double = 0.0
    var currentMeasuredFPS: Double = 0.0
    var trackedFaces: [TrackedFace] = []
    var isFocusLocked: Bool = false
    var isStealthMode: Bool = false
    var isFallbackServerEnabled: Bool = false
    var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    var diagnosticReport: DiagnosticReport?
    var isRunningDiagnostics: Bool = false
    var cameraPermissionDenied: Bool = false

    // Internal Pipeline
    @ObservationIgnored private let captureSession = AVCaptureSession()
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "com.fraso.capture.session", qos: .userInteractive)
    @ObservationIgnored private let videoDataQueue = DispatchQueue(label: "com.fraso.capture.video", qos: .userInteractive)
    @ObservationIgnored private let audioDataQueue = DispatchQueue(label: "com.fraso.capture.audio", qos: .userInteractive)
    @ObservationIgnored private let metadataQueue = DispatchQueue(label: "com.fraso.capture.metadata", qos: .utility)

    @ObservationIgnored private var videoDevice: AVCaptureDevice?
    @ObservationIgnored private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private let videoOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored nonisolated(unsafe) private let audioOutput = AVCaptureAudioDataOutput()
    @ObservationIgnored private let metadataOutput = AVCaptureMetadataOutput()

    @ObservationIgnored nonisolated(unsafe) private var metalRenderer: MetalPreviewRenderer?
    @ObservationIgnored nonisolated(unsafe) private var hevcEncoder: HEVCEncoder?
    @ObservationIgnored nonisolated(unsafe) private var aacEncoder: AACEncoder?
    @ObservationIgnored nonisolated(unsafe) private var transportClient: StreamTransportClient?
    @ObservationIgnored let fallbackServer = FallbackWebStreamServer()

    @ObservationIgnored private var streamTimer: Timer?
    @ObservationIgnored nonisolated private let fpsCounterLock = OSAllocatedUnfairLock(initialState: (frames: 0, lastTime: CACurrentMediaTime()))
    @ObservationIgnored nonisolated private let streamingFlagLock = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored nonisolated(unsafe) private var thermalObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var orientationObserver: NSObjectProtocol?
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored nonisolated private let rotationAngleLock = OSAllocatedUnfairLock(initialState: CGFloat(90))

    override init() {
        super.init()
        setupPipelineCallbacks()
        observeThermalState()
        observeOrientationChanges()
        requestPermissionsAndStartCapture()
    }

    deinit {
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
    }

    func attachMetalRenderer(_ renderer: MetalPreviewRenderer) {
        self.metalRenderer = renderer
    }

    func toggleStreaming() {
        if isStreaming {
            stopStreaming()
        } else {
            startStreaming()
        }
    }

    func startStreaming() {
        guard let endpoint = ParsedEndpoint.parse(destinationURLString) else {
            telemetryState = .disconnected
            return
        }

        let bitrate = selectedResolution.targetBitrate(fps: selectedFrameRate, thermalState: thermalState)
        let dims = selectedResolution.dimensions
        hevcEncoder?.configure(width: dims.width, height: dims.height, fps: selectedFrameRate.rawValue, bitrate: bitrate)

        streamingFlagLock.withLock { $0 = true }
        isStreaming = true
        elapsedSeconds = 0
        telemetryState = .handshaking

        transportClient?.start(endpoint: endpoint)

        streamTimer?.invalidate()
        streamTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStreaming else { return }
                self.elapsedSeconds += 1
            }
        }
    }

    func stopStreaming() {
        streamingFlagLock.withLock { $0 = false }
        isStreaming = false
        streamTimer?.invalidate()
        streamTimer = nil
        elapsedSeconds = 0
        currentBitrateMbps = 0.0
        transportClient?.stop()
        telemetryState = .disconnected
    }

    func setResolution(_ resolution: StreamResolution) {
        guard selectedResolution != resolution else { return }
        selectedResolution = resolution
        reconfigureCaptureFormat()
    }

    func setFrameRate(_ fps: StreamFrameRate) {
        guard selectedFrameRate != fps else { return }
        selectedFrameRate = fps
        reconfigureCaptureFormat()
    }

    func toggleFallbackWebServer(_ enabled: Bool) {
        isFallbackServerEnabled = enabled
        if enabled {
            fallbackServer.start()
        } else {
            fallbackServer.stop()
        }
    }

    func refocusAndLock() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.acquireAndLockFocus(on: device)
        }
    }

    func runAutoTestDiagnostics() {
        guard let endpoint = ParsedEndpoint.parse(destinationURLString) else {
            diagnosticReport = DiagnosticReport(
                timestamp: Date(),
                endpointSummary: destinationURLString,
                pathAvailable: false,
                interfaceType: "None",
                rttMilliseconds: nil,
                receiverAcked: false,
                statusMessage: "Malformed destination URL."
            )
            return
        }
        isRunningDiagnostics = true
        Task { [weak self] in
            guard let self, let client = self.transportClient else { return }
            let report = await client.runDiagnostics(endpoint: endpoint)
            await MainActor.run {
                self.diagnosticReport = report
                self.isRunningDiagnostics = false
            }
        }
    }

    var formattedTimer: String {
        let hrs = elapsedSeconds / 3600
        let mins = (elapsedSeconds % 3600) / 60
        let secs = elapsedSeconds % 60
        return String(format: "%02d:%02d:%02d", hrs, mins, secs)
    }

    // MARK: - Private Setup

    private func setupPipelineCallbacks() {
        let transport = StreamTransportClient(
            onTelemetryStateChanged: { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isStreaming {
                        self.telemetryState = newState
                    } else {
                        self.telemetryState = .disconnected
                    }
                }
            },
            onBitrateSample: { [weak self] mbps in
                Task { @MainActor [weak self] in
                    self?.currentBitrateMbps = mbps
                }
            },
            onCongestionRecoveryNeeded: { [weak self] in
                self?.hevcEncoder?.requestKeyframe()
            }
        )
        self.transportClient = transport

        self.hevcEncoder = HEVCEncoder { [weak self] annexB, isKeyframe, ptsUs in
            guard let self else { return }
            let active = self.streamingFlagLock.withLock { $0 }
            guard active else { return }
            self.transportClient?.sendMediaFrame(
                type: .videoHEVC,
                isKeyframe: isKeyframe,
                ptsMicroseconds: ptsUs,
                payload: annexB
            )
        }

        self.aacEncoder = AACEncoder { [weak self] adtsPacket, ptsUs in
            guard let self else { return }
            let active = self.streamingFlagLock.withLock { $0 }
            guard active else { return }
            self.transportClient?.sendMediaFrame(
                type: .audioAAC,
                isKeyframe: false,
                ptsMicroseconds: ptsUs,
                payload: adtsPacket
            )
        }
    }

    private func observeThermalState() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let newState = ProcessInfo.processInfo.thermalState
                self.thermalState = newState
                if self.isStreaming {
                    let bitrate = self.selectedResolution.targetBitrate(fps: self.selectedFrameRate, thermalState: newState)
                    let dims = self.selectedResolution.dimensions
                    self.hevcEncoder?.configure(width: dims.width, height: dims.height, fps: self.selectedFrameRate.rawValue, bitrate: bitrate)
                }
            }
        }
    }

    private func requestPermissionsAndStartCapture() {
        Task {
            let camGranted = await AVCaptureDevice.requestAccess(for: .video)
            let micGranted = await AVCaptureDevice.requestAccess(for: .audio)
            guard camGranted else {
                await MainActor.run { self.cameraPermissionDenied = true }
                return
            }
            if micGranted {
                configureAudioSession()
            }
            configureCaptureSession()
        }
    }

    private func observeOrientationChanges() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncVideoRotationToCurrentOrientation()
            }
        }
    }

    func syncVideoRotationToCurrentOrientation() {
        let angle: CGFloat
        if let coordinator = rotationCoordinator {
            angle = coordinator.videoRotationAngleForHorizonLevelCapture
        } else {
            let interfaceOrientation = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.effectiveGeometry.interfaceOrientation ?? .portrait
            angle = switch interfaceOrientation {
            case .portrait: 90
            case .landscapeRight: 0
            case .landscapeLeft: 180
            case .portraitUpsideDown: 270
            default: 90
            }
        }

        rotationAngleLock.withLock { $0 = angle }
        sessionQueue.async { [weak self] in
            guard let self, let connection = self.videoOutput.connection(with: .video) else { return }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try session.setPreferredSampleRate(48_000)
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
        } catch {
            // Non-fatal: continue video pipeline even if audio session fails
        }
    }

    private func configureCaptureSession() {
        let resolution = selectedResolution
        let fps = selectedFrameRate

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureSession.beginConfiguration()
            self.captureSession.automaticallyConfiguresApplicationAudioSession = false
            self.captureSession.sessionPreset = .inputPriority

            // Video input (Back wide-angle optical camera)
            if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
               let input = try? AVCaptureDeviceInput(device: device),
               self.captureSession.canAddInput(input) {
                self.captureSession.addInput(input)
                self.videoDevice = device
                self.videoInput = input
            }

            // Audio input (48kHz uncompressed PCM)
            if let mic = AVCaptureDevice.default(for: .audio),
               let micInput = try? AVCaptureDeviceInput(device: mic),
               self.captureSession.canAddInput(micInput) {
                self.captureSession.addInput(micInput)
                self.audioInput = micInput
            }

            // Video output (8-bit 420YpCbCr8BiPlanarVideoRange for zero-copy Metal + VideoToolbox)
            self.videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            self.videoOutput.setSampleBufferDelegate(self, queue: self.videoDataQueue)
            if self.captureSession.canAddOutput(self.videoOutput) {
                self.captureSession.addOutput(self.videoOutput)
            }

            // Audio output
            self.audioOutput.setSampleBufferDelegate(self, queue: self.audioDataQueue)
            if self.captureSession.canAddOutput(self.audioOutput) {
                self.captureSession.addOutput(self.audioOutput)
            }

            // Unlimited multi-face metadata output on dedicated serial queue
            if self.captureSession.canAddOutput(self.metadataOutput) {
                self.captureSession.addOutput(self.metadataOutput)
                self.metadataOutput.setMetadataObjectsDelegate(self, queue: self.metadataQueue)
                if self.metadataOutput.availableMetadataObjectTypes.contains(.face) {
                    self.metadataOutput.metadataObjectTypes = [.face]
                }
            }

            // Disable on-device video stabilization so Windows PC handles stabilization cleanly
            if let connection = self.videoOutput.connection(with: .video) {
                if connection.isVideoStabilizationSupported {
                    connection.preferredVideoStabilizationMode = .off
                }
            }

            self.captureSession.commitConfiguration()

            if let device = self.videoDevice {
                self.applyDeviceFormat(device: device, resolution: resolution, fps: fps)
                self.acquireAndLockFocus(on: device)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
                    self.syncVideoRotationToCurrentOrientation()
                }
            }

            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    private func reconfigureCaptureFormat() {
        let resolution = selectedResolution
        let fps = selectedFrameRate
        let currentThermal = thermalState

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.applyDeviceFormat(device: device, resolution: resolution, fps: fps)
            Task { @MainActor [weak self] in
                self?.syncVideoRotationToCurrentOrientation()
            }

            let dims = resolution.dimensions
            let bitrate = resolution.targetBitrate(fps: fps, thermalState: currentThermal)
            self.hevcEncoder?.configure(width: dims.width, height: dims.height, fps: fps.rawValue, bitrate: bitrate)
        }
    }

    private func applyDeviceFormat(device: AVCaptureDevice, resolution: StreamResolution, fps: StreamFrameRate) {
        let targetWidth = resolution.dimensions.width
        let targetHeight = resolution.dimensions.height
        let targetFPS = Float64(fps.rawValue)

        // Filter strictly to 8-bit 420v / 420f formats compatible with CVMetalTextureCache r8Unorm + rg8Unorm
        let eightBitFormats = device.formats.filter { format in
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }

        let exactMatch = eightBitFormats.first { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let supportsFPS = format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= targetFPS && $0.maxFrameRate >= targetFPS
            }
            return dims.width == targetWidth && dims.height == targetHeight && supportsFPS
        }

        let resolutionFallback = exactMatch ?? eightBitFormats.first { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dims.width == targetWidth && dims.height == targetHeight
        }

        do {
            try device.lockForConfiguration()
            if let chosen = resolutionFallback {
                device.activeFormat = chosen
            }

            // Only apply frame duration if supported by the activeFormat's frame rate ranges (prevents NSInvalidArgumentException)
            let supportedRanges = device.activeFormat.videoSupportedFrameRateRanges
            if let matchingRange = supportedRanges.first(where: { $0.minFrameRate <= targetFPS && $0.maxFrameRate >= targetFPS }) {
                let clampedFPS = min(max(targetFPS, matchingRange.minFrameRate), matchingRange.maxFrameRate)
                let frameDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFPS.rounded()))
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
            } else if let bestRange = supportedRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                let frameDuration = bestRange.minFrameDuration
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
            }

            // Smooth automatic exposure & white balance (anti-flicker)
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            device.unlockForConfiguration()
        } catch {
            // Ignore transient lock failures
        }
    }

    /// Smart Focus Lock: acquires initial subject focus, then locks lens focus to prevent focus hunting/breathing.
    private func acquireAndLockFocus(on device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            if device.isFocusModeSupported(.autoFocus) {
                device.focusMode = .autoFocus
            }
            device.unlockForConfiguration()
            Task { @MainActor [weak self] in self?.isFocusLocked = false }

            // Allow 650ms for initial optical acquisition, then lock focus permanently
            sessionQueue.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                guard let self else { return }
                do {
                    try device.lockForConfiguration()
                    if device.isFocusModeSupported(.locked) {
                        device.focusMode = .locked
                    }
                    device.unlockForConfiguration()
                    Task { @MainActor [weak self] in self?.isFocusLocked = true }
                } catch {}
            }
        } catch {}
    }
}

// MARK: - AVFoundation Sample Buffer & Metadata Delegates

extension FrasoStreamEngine: AVCaptureVideoDataOutputSampleBufferDelegate,
                             AVCaptureAudioDataOutputSampleBufferDelegate,
                             AVCaptureMetadataOutputObjectsDelegate {

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output === videoOutput {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            // 1. Zero-copy Metal preview
            metalRenderer?.enqueueFrame(pixelBuffer)

            // 2. Optional fallback web browser stream (no-op unless enabled & client connected)
            fallbackServer.submitPreviewBufferIfNeeded(pixelBuffer)

            // 3. Hardware VideoToolbox HEVC encode if streaming
            let active = streamingFlagLock.withLock { $0 }
            if active {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let dur = CMSampleBufferGetDuration(sampleBuffer)
                hevcEncoder?.encode(pixelBuffer: pixelBuffer, pts: pts, duration: dur)
            }

            // 4. Lightweight FPS telemetry
            let measuredFPS: Double? = fpsCounterLock.withLock { state in
                state.frames += 1
                let now = CACurrentMediaTime()
                let dt = now - state.lastTime
                if dt >= 1.0 {
                    let fps = Double(state.frames) / dt
                    state.frames = 0
                    state.lastTime = now
                    return fps
                }
                return nil
            }
            if let fps = measuredFPS {
                Task { @MainActor [weak self] in
                    self?.currentMeasuredFPS = fps
                }
            }
        } else if output === audioOutput {
            let active = streamingFlagLock.withLock { $0 }
            if active {
                aacEncoder?.encode(sampleBuffer: sampleBuffer)
            }
        }
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        var faces: [TrackedFace] = []
        faces.reserveCapacity(metadataObjects.count)

        let angle = rotationAngleLock.withLock { $0 }
        for obj in metadataObjects {
            guard let face = obj as? AVMetadataFaceObject else { continue }
            let raw = face.bounds
            // Map sensor-space normalized coordinates (origin top-left landscapeRight) to current UI orientation
            let mapped: CGRect = switch Int(angle.rounded()) {
            case 0: // LandscapeRight
                raw
            case 180: // LandscapeLeft
                CGRect(x: 1.0 - raw.origin.x - raw.width, y: 1.0 - raw.origin.y - raw.height, width: raw.width, height: raw.height)
            case 270: // PortraitUpsideDown
                CGRect(x: raw.origin.y, y: 1.0 - raw.origin.x - raw.width, width: raw.height, height: raw.width)
            default: // 90 Portrait
                CGRect(x: 1.0 - raw.origin.y - raw.height, y: raw.origin.x, width: raw.height, height: raw.width)
            }
            faces.append(TrackedFace(
                id: face.faceID,
                normalizedRect: mapped,
                rollAngle: face.hasRollAngle ? face.rollAngle : nil,
                yawAngle: face.hasYawAngle ? face.yawAngle : nil
            ))
        }

        Task { @MainActor [weak self] in
            self?.trackedFaces = faces
        }
    }
}

// MARK: - iOS 26 Liquid Glass UI

struct FrasoRootView: View {
    @Bindable var engine: FrasoStreamEngine
    @Namespace private var glassNamespace
    @State private var showConnectionSheet = false
    @State private var showFallbackWebView = false

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                // Edge-to-Edge Zero-Copy Metal Camera Preview
                MetalCameraPreviewView { renderer in
                    engine.attachMetalRenderer(renderer)
                }
                .ignoresSafeArea()

                // Preview-only Unlimited Multi-Face Tracking HUD
                FaceTrackingOverlayView(faces: engine.trackedFaces)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                // Minimalist Floating Liquid Glass Controls (Adaptive Portrait / Landscape, Zero Overlap)
                VStack(spacing: 0) {
                    topTelemetryBar(isLandscape: isLandscape)
                    Spacer(minLength: 8)
                    bottomControlBar(isLandscape: isLandscape)
                }
                .padding(.horizontal, isLandscape ? 20 : 14)
                .padding(.vertical, isLandscape ? 10 : 12)

                // Optional OLED Stealth Power-Save Overlay
                if engine.isStealthMode {
                    StealthPowerSaveOverlay(
                        telemetryState: engine.telemetryState,
                        timerText: engine.formattedTimer
                    ) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            engine.isStealthMode = false
                        }
                    }
                }

                if engine.cameraPermissionDenied {
                    permissionDeniedBanner
                }
            }
            .onChange(of: geo.size) { _, _ in
                engine.syncVideoRotationToCurrentOrientation()
            }
        }
        .sheet(isPresented: $showConnectionSheet) {
            ConnectionSettingsSheet(
                engine: engine,
                showFallbackWebView: $showFallbackWebView
            )
            .presentationDetents([.medium, .large])
            .presentationBackground(.ultraThinMaterial)
        }
        .sheet(isPresented: $showFallbackWebView) {
            FallbackWebBridgeSheet(port: engine.fallbackServer.port)
        }
    }

    // MARK: Top-Corner 3-State Telemetry Pill & Utility Pills

    @ViewBuilder
    private func topTelemetryBar(isLandscape: Bool) -> some View {
        if isLandscape {
            HStack(spacing: 12) {
                telemetryStatusPill(compact: false)
                Spacer()
                utilityPills
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    telemetryStatusPill(compact: true)
                    Spacer()
                    utilityPills
                }
                if engine.isStreaming || engine.currentMeasuredFPS > 0 {
                    liveMetricsBadge
                }
            }
        }
    }

    private func telemetryStatusPill(compact: Bool) -> some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(engine.telemetryState.color)
                    .frame(width: 10, height: 10)
                    .shadow(color: engine.telemetryState.color.opacity(0.85), radius: 6)

                Text(engine.telemetryState.label)
                    .font(.system(.caption, design: .monospaced, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                if engine.isStreaming {
                    Divider()
                        .frame(height: 12)
                        .overlay(.white.opacity(0.25))

                    Text(engine.formattedTimer)
                        .font(.system(.caption, design: .monospaced, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                }

                if !compact && engine.isStreaming {
                    Text(String(format: "%.1f Mbps", engine.currentBitrateMbps))
                        .font(.system(.caption2, design: .monospaced, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }

                if !compact && engine.currentMeasuredFPS > 0 {
                    Text(String(format: "%.0f FPS", engine.currentMeasuredFPS))
                        .font(.system(.caption2, design: .monospaced, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: .capsule)
            .glassEffectID("telemetryPill", in: glassNamespace)
        }
    }

    private var liveMetricsBadge: some View {
        HStack(spacing: 8) {
            if engine.isStreaming {
                Text(String(format: "%.1f Mbps", engine.currentBitrateMbps))
            }
            if engine.currentMeasuredFPS > 0 {
                Text(String(format: "%.0f FPS", engine.currentMeasuredFPS))
            }
        }
        .font(.system(.caption2, design: .monospaced, weight: .semibold))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.clear, in: .capsule)
    }

    private var utilityPills: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    engine.refocusAndLock()
                } label: {
                    Label(engine.isFocusLocked ? "AF LOCK" : "FOCUS", systemImage: engine.isFocusLocked ? "lock.fill" : "viewfinder")
                        .font(.system(.caption2, design: .monospaced, weight: .semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.glass)
                .glassEffectID("focusLock", in: glassNamespace)

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        engine.isStealthMode = true
                    }
                } label: {
                    Image(systemName: "moon.zzz.fill")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.glass)
                .glassEffectID("stealthToggle", in: glassNamespace)
            }
        }
    }

    // MARK: Bottom Morphing GlassEffectContainer Controls

    @ViewBuilder
    private func bottomControlBar(isLandscape: Bool) -> some View {
        GlassEffectContainer(spacing: 10) {
            if isLandscape {
                HStack(spacing: 10) {
                    resolutionSelectorPill
                    frameRateSelectorPill
                    Spacer()
                    networkSettingsButton
                    streamActionButton
                }
            } else {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        resolutionSelectorPill
                        Spacer()
                        frameRateSelectorPill
                    }
                    HStack(spacing: 10) {
                        networkSettingsButton
                        Spacer()
                        streamActionButton
                    }
                }
            }
        }
    }

    private var resolutionSelectorPill: some View {
        HStack(spacing: 4) {
            ForEach(StreamResolution.allCases) { res in
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                        engine.setResolution(res)
                    }
                } label: {
                    Text(res.rawValue)
                        .font(.system(.caption, design: .rounded, weight: .bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .background {
                    if engine.selectedResolution == res {
                        Capsule()
                            .fill(.white.opacity(0.22))
                            .glassEffect(.clear, in: .capsule)
                            .glassEffectID("activeResolution", in: glassNamespace)
                    }
                }
            }
        }
        .padding(4)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var frameRateSelectorPill: some View {
        HStack(spacing: 4) {
            ForEach(StreamFrameRate.allCases) { fps in
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                        engine.setFrameRate(fps)
                    }
                } label: {
                    Text("\(fps.rawValue)")
                        .font(.system(.caption, design: .rounded, weight: .bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .background {
                    if engine.selectedFrameRate == fps {
                        Capsule()
                            .fill(.white.opacity(0.22))
                            .glassEffect(.clear, in: .capsule)
                            .glassEffectID("activeFPS", in: glassNamespace)
                    }
                }
            }
        }
        .padding(4)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var networkSettingsButton: some View {
        Button {
            showConnectionSheet = true
        } label: {
            Image(systemName: "network")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 38, height: 38)
        }
        .buttonStyle(.glass)
        .glassEffectID("networkConfig", in: glassNamespace)
    }

    private var streamActionButton: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                engine.toggleStreaming()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: engine.isStreaming ? "stop.fill" : "dot.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .bold))
                Text(engine.isStreaming ? "STOP" : "STREAM")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(.glassProminent)
        .tint(engine.isStreaming ? Color(red: 1.0, green: 0.231, blue: 0.188) : Color(red: 0.204, green: 0.780, blue: 0.349))
        .glassEffectID("streamButton", in: glassNamespace)
    }

    private var permissionDeniedBanner: some View {
        VStack(spacing: 12) {
            Image(systemName: "video.slash.fill")
                .font(.largeTitle)
                .foregroundStyle(.red)
            Text("Camera Access Required")
                .font(.headline)
            Text("Enable Camera & Microphone permissions in Settings to use Fraso.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(32)
    }
}

// MARK: - Unlimited Multi-Face Tracking Reticle Overlay

struct FaceTrackingOverlayView: View {
    let faces: [TrackedFace]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(faces) { face in
                    let rect = CGRect(
                        x: face.normalizedRect.origin.x * geo.size.width,
                        y: face.normalizedRect.origin.y * geo.size.height,
                        width: face.normalizedRect.width * geo.size.width,
                        height: face.normalizedRect.height * geo.size.height
                    )

                    FaceCornerReticle(faceID: face.id)
                        .frame(width: max(rect.width, 32), height: max(rect.height, 32))
                        .position(x: rect.midX, y: rect.midY)
                        .animation(.interpolatingSpring(stiffness: 220, damping: 24), value: rect)
                }
            }
        }
    }
}

private struct FaceCornerReticle: View {
    let faceID: Int

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.white.opacity(0.55), lineWidth: 1.25)
                .glassEffect(.clear, in: .rect(cornerRadius: 12))

            Text("#\(faceID)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(.black.opacity(0.35), in: Capsule())
                .offset(x: 6, y: -10)
        }
    }
}

// MARK: - OLED Black-Screen Stealth Power-Save Overlay

struct StealthPowerSaveOverlay: View {
    let telemetryState: TelemetryConnectionState
    let timerText: String
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 14) {
                Circle()
                    .fill(telemetryState.color.opacity(0.55))
                    .frame(width: 8, height: 8)
                Text(timerText)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.22))
                Text("Double-tap to wake display")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.16))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onUnlock()
        }
    }
}

// MARK: - Connection URL, Auto-Test Diagnostics & Fallback Web Sheet

struct ConnectionSettingsSheet: View {
    @Bindable var engine: FrasoStreamEngine
    @Binding var showFallbackWebView: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Destination Receiver (Tailscale / LAN / Custom)") {
                    TextField("udp://100.x.y.z:9000 or srt://...", text: $engine.destinationURLString)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    Text("Supports udp://, tcp://, srt://, rtmp://, Tailscale .ts.net hostnames, or 100.x.y.z:port.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Live Network & Handshake Diagnostics") {
                    Button {
                        engine.runAutoTestDiagnostics()
                    } label: {
                        HStack {
                            Label("Auto-Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            if engine.isRunningDiagnostics {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(engine.isRunningDiagnostics)

                    if let report = engine.diagnosticReport {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Circle()
                                    .fill(report.receiverAcked ? .green : (report.pathAvailable ? .yellow : .red))
                                    .frame(width: 8, height: 8)
                                Text(report.endpointSummary)
                                    .font(.system(.subheadline, design: .monospaced, weight: .semibold))
                            }
                            Text("Path: \(report.interfaceType) • \(report.pathAvailable ? "Reachable" : "Unavailable")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let rtt = report.rttMilliseconds {
                                Text(String(format: "Probe RTT: %.2f ms", rtt))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(report.statusMessage)
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("Fallback Web / Browser Stream Mode") {
                    Toggle("Enable Local HTTP/MJPEG Bridge (:\(engine.fallbackServer.port))", isOn: Binding(
                        get: { engine.isFallbackServerEnabled },
                        set: { engine.toggleFallbackWebServer($0) }
                    ))

                    if engine.isFallbackServerEnabled {
                        Button {
                            dismiss()
                            showFallbackWebView = true
                        } label: {
                            Label("Open Embedded Stream Bridge (WKWebView)", systemImage: "safari")
                        }
                    }
                }

                Section("Hardware Pipeline Telemetry") {
                    LabeledContent("Video Codec", value: "HEVC (H.265) 0-BFrame")
                    LabeledContent("Target Bitrate", value: "\(engine.selectedResolution.targetBitrate(fps: engine.selectedFrameRate, thermalState: engine.thermalState) / 1_000_000) Mbps")
                    LabeledContent("Audio", value: "48 kHz PCM → 192 kbps AAC-LC")
                    LabeledContent("Thermal State", value: thermalLabel(engine.thermalState))
                }
            }
            .navigationTitle("Fraso Link & Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical (Adaptive)"
        @unknown default: "Unknown"
        }
    }
}

// MARK: - Embedded WKWebView Fallback Bridge

struct FallbackWebBridgeSheet: View {
    let port: UInt16
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FallbackWebView(url: URL(string: "http://127.0.0.1:\(port)/")!)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Fallback Web Bridge (:\(port))")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Close") { dismiss() }
                    }
                }
        }
    }
}

struct FallbackWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.backgroundColor = .black
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
