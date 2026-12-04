import AVFoundation
import CoreMedia
import CoreVideo
@preconcurrency import Metal
import QuartzCore
import MysticCore

/// YCbCr to the source's own nonlinear RGB. Transfer and primaries stay as tagged: the layer's
/// color space says what they are, and macOS owns any mapping to the screen, as with the display layer.
struct VideoColorConversion: Equatable {
    var yOffset: Float,yScale: Float,cOffset: Float,cScale: Float
    /// A normalized sample times this is its code value.
    var codeScale: Float
    var kr: Float,kb: Float
    init?(pixelFormat: OSType,matrix: CFString?) {
        let tenBit,fullRange: Bool
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange: (tenBit,fullRange)=(false,false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,kCVPixelFormatType_444YpCbCr8BiPlanarFullRange: (tenBit,fullRange)=(false,true)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange: (tenBit,fullRange)=(true,false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: (tenBit,fullRange)=(true,true)
        default: return nil
        }
        // 10-bit codes sit in the top bits of 16.
        codeScale=tenBit ? 65535/64 : 255
        let unit: Float=tenBit ? 4 : 1
        cOffset=128*unit
        if fullRange { yOffset=0;yScale=255*unit+(tenBit ? 3 : 0);cScale=yScale }
        else { yOffset=16*unit;yScale=219*unit;cScale=224*unit }
        if let matrix,CFEqual(matrix,kCVImageBufferYCbCrMatrix_ITU_R_2020) { (kr,kb)=(0.2627,0.0593) }
        else if let matrix,CFEqual(matrix,kCVImageBufferYCbCrMatrix_ITU_R_601_4) { (kr,kb)=(0.299,0.114) }
        else { (kr,kb)=(0.2126,0.0722) }
    }
}

/// What a frame's tags ask of its layer.
struct VideoLayerFormat: Equatable, @unchecked Sendable {
    enum Transfer: Equatable { case sdr,pq,hlg }
    let transfer: Transfer
    let colorSpaceName: CFString
    let tenBit: Bool
    init(image: CVPixelBuffer) {
        switch CVPixelBufferGetPixelFormatType(image) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: tenBit=true
        default: tenBit=false
        }
        let tag=CVBufferCopyAttachment(image,kCVImageBufferTransferFunctionKey,nil)
        let primaries=CVBufferCopyAttachment(image,kCVImageBufferColorPrimariesKey,nil)
        if let tag,CFEqual(tag,kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
            transfer = .pq;colorSpaceName=CGColorSpace.itur_2100_PQ
        } else if let tag,CFEqual(tag,kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
            transfer = .hlg;colorSpaceName=CGColorSpace.itur_2100_HLG
        } else {
            transfer = .sdr
            if let primaries,CFEqual(primaries,kCVImageBufferColorPrimaries_P3_D65) { colorSpaceName=CGColorSpace.displayP3 }
            else if let primaries,CFEqual(primaries,kCVImageBufferColorPrimaries_ITU_R_2020) { colorSpaceName=CGColorSpace.itur_2020 }
            else { colorSpaceName=CGColorSpace.itur_709 }
        }
    }
    /// 10-bit SDR keeps its depth, or its banding comes back at the last step.
    var pixelFormat: MTLPixelFormat { transfer == .sdr && !tenBit ? .bgra8Unorm : .bgr10a2Unorm }
}

/// The video shaders and their pipelines, built once per process so no stream, reconnect or
/// SDR/HDR switch compiles in front of a frame. `prewarm` builds the layer's two formats in the
/// background as a stream starts, well before its first frame decodes; a frame that still beats
/// it builds its own.
final class MetalVideoPipelines: @unchecked Sendable {
    /// Nil without a Metal device.
    static let shared: MetalVideoPipelines?=MTLCreateSystemDefaultDevice().map { MetalVideoPipelines(device:$0) }
    /// The formats `VideoLayerFormat` can give the layer, SDR first since most streams start there.
    static let layerFormats: [MTLPixelFormat]=[.bgra8Unorm,.bgr10a2Unorm]
    let device: any MTLDevice
    private let lock=NSLock()
    private var library: Result<any MTLLibrary,any Error>?
    private var states: [MTLPixelFormat:any MTLRenderPipelineState]=[:]
    private var warming=false
    init(device: any MTLDevice) { self.device=device }
    /// Builds the layer formats off the caller's thread; later calls do nothing.
    func prewarm() {
        lock.lock();defer { lock.unlock() }
        guard !warming else { return };warming=true
        DispatchQueue.global(qos:.userInitiated).async {
            for format in Self.layerFormats { _=try? self.pipeline(format) }
        }
    }
    /// Whether `format` is ready without a compile.
    func isBuilt(_ format: MTLPixelFormat) -> Bool { lock.lock();defer { lock.unlock() };return states[format] != nil }
    func pipeline(_ format: MTLPixelFormat) throws -> any MTLRenderPipelineState {
        lock.lock()
        if let existing=states[format] { lock.unlock();return existing }
        lock.unlock()
        let library=try lockedLibrary()
        // Built outside the lock, so a frame never waits on the other format's build; when both
        // ask for one format at once, Metal's cache makes the second build short.
        let description=MTLRenderPipelineDescriptor()
        description.vertexFunction=library.makeFunction(name:"videoVertex")
        description.fragmentFunction=library.makeFunction(name:"videoFragment")
        description.colorAttachments[0].pixelFormat=format
        let state=try device.makeRenderPipelineState(descriptor:description)
        lock.lock();defer { lock.unlock() }
        if let first=states[format] { return first }
        states[format]=state
        return state
    }
    /// Compiled once under the lock: every pipeline needs it, so waiting for it is never wasted.
    private func lockedLibrary() throws -> any MTLLibrary {
        lock.lock();defer { lock.unlock() }
        if let library { return try library.get() }
        let built=Result { try Self.library(device:device) }
        library=built
        return try built.get()
    }
    /// The source, shipped in the stream's resource bundle.
    static var sourceURL: URL? { Bundle.module.url(forResource:"VideoShaders",withExtension:"metal") }
    /// The app ships `VideoShaders.metallib`, which `build-macos-app.sh` compiles from
    /// `VideoShaders.metal` with the Metal Toolchain, so a shader mistake fails the build and the
    /// app parses no shader source. `swift test` and `swift run` have no app bundle, so they, or an
    /// app whose metallib will not load, compile the same source here. SwiftPM is not left to
    /// compile the file itself: its debug builds then warn about the resource bundle.
    static func library(device: any MTLDevice,precompiled: URL? = Bundle.main.url(forResource:"VideoShaders",withExtension:"metallib")) throws -> any MTLLibrary {
        if let precompiled,let library=try? device.makeLibrary(URL:precompiled) { return library }
        guard let source=sourceURL else {
            throw VideoDecoderError.unsupported("Metal video shaders are missing")
        }
        return try device.makeLibrary(source:String(contentsOf:source,encoding:.utf8),options:nil)
    }
}

/// Draws decoded IOSurfaces without a CPU copy. Used on one queue at a time.
final class MetalFrameDrawer: @unchecked Sendable {
    var device: any MTLDevice { pipelines.device }
    let queue: any MTLCommandQueue
    private let pipelines: MetalVideoPipelines
    private let cache: CVMetalTextureCache
    init() throws {
        guard let pipelines=MetalVideoPipelines.shared,let queue=pipelines.device.makeCommandQueue() else { throw VideoDecoderError.unsupported("Metal is unavailable") }
        var cache: CVMetalTextureCache?
        try checked(CVMetalTextureCacheCreate(kCFAllocatorDefault,nil,pipelines.device,nil,&cache),"Metal texture cache")
        guard let cache else { throw VideoDecoderError.unsupported("Metal texture cache is unavailable") }
        self.pipelines=pipelines;self.queue=queue;self.cache=cache
        pipelines.prewarm()
    }
    private func pipeline(_ format: MTLPixelFormat) throws -> any MTLRenderPipelineState { try pipelines.pipeline(format) }
    private func plane(_ image: CVPixelBuffer,_ index: Int,_ format: MTLPixelFormat) throws -> (CVMetalTexture,any MTLTexture) {
        var texture: CVMetalTexture?
        try checked(CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,cache,image,nil,format,
            CVPixelBufferGetWidthOfPlane(image,index),CVPixelBufferGetHeightOfPlane(image,index),index,&texture),"video plane")
        guard let texture,let metal=CVMetalTextureGetTexture(texture) else { throw VideoDecoderError.invalidSample("video plane has no texture") }
        return (texture,metal)
    }
    /// Encodes one frame filling `target`; the planes stay alive until the buffer completes.
    /// `toneMap` rolls a PQ frame's highlights off for the screen (`HDRToneMap`).
    func encode(_ image: CVPixelBuffer,to target: any MTLTexture,commands: any MTLCommandBuffer,toneMap: HDRToneMap? = nil) throws {
        let format=CVPixelBufferGetPixelFormatType(image)
        let matrix=CVBufferCopyAttachment(image,kCVImageBufferYCbCrMatrixKey,nil) as! CFString?
        guard let conversion=VideoColorConversion(pixelFormat:format,matrix:matrix) else {
            throw VideoDecoderError.unsupported("Metal cannot draw pixel format \(format)")
        }
        let sixteen=conversion.codeScale > 255
        let luma=try plane(image,0,sixteen ? .r16Unorm : .r8Unorm),chroma=try plane(image,1,sixteen ? .rg16Unorm : .rg8Unorm)
        let pass=MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture=target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder=commands.makeRenderCommandEncoder(descriptor:pass) else { throw VideoDecoderError.invalidSample("no render encoder") }
        encoder.setRenderPipelineState(try pipeline(target.pixelFormat))
        encoder.setFragmentTexture(luma.1,index:0);encoder.setFragmentTexture(chroma.1,index:1)
        let curve=toneMap.flatMap { $0.active ? $0 : nil }
        var values=[conversion.yOffset,conversion.yScale,conversion.cOffset,conversion.cScale,conversion.codeScale,conversion.kr,conversion.kb,
                    curve == nil ? 0 : 1,curve?.sourcePeak ?? 1,curve?.displayPeak ?? 1]
        encoder.setFragmentBytes(&values,length:MemoryLayout<Float>.stride*values.count,index:0)
        encoder.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        encoder.endEncoding()
        // Metal reads the planes until the GPU is done; nothing else touches them meanwhile.
        let inUse=KeptAlive(value:(luma.0,chroma.0,image))
        commands.addCompletedHandler { _ in withExtendedLifetime(inUse) {} }
    }
}

/// Holds objects until a GPU completion handler runs.
private struct KeptAlive<Value>: @unchecked Sendable { let value: Value }

/// Stands where the display layer's receiver does, so the presenter's pacing, resets and failures
/// are the same on either path. It lives with the presenter's loop, off the main actor, and
/// drawing and waits for a drawable are on a queue of their own. The layer belongs to the main
/// actor: it is made and sized there, and a change of format is sent there.
@PresentationActor
final class MetalPresentationReceiver: PresentationReceiver {
    nonisolated(unsafe) let layer=CAMetalLayer()
    private let drawer: MetalFrameDrawer
    private let renderQueue=DispatchQueue(label:"mystic.video.metal",qos:.userInteractive)
    /// The presenter's timeline, to turn a frame's timestamp into a moment.
    private let clock: @Sendable () -> CMTime
    private nonisolated let slot=MetalFrameSlot<RenderFrame>()
    /// As a V-Sync present blocks: the pacer's next picture waits for a drawable for this one.
    private let waitsForRefresh: Bool
    private var lastFormat: VideoLayerFormat?
    nonisolated func setPhaseReport(_ report: (@Sendable (UInt64,UInt64,Int64,Int64) -> Void)?) { slot.setPhaseReport(report) }
    var nextFrameTiming: VideoFrameTiming?
    var nextFrameShown: (@Sendable (CFTimeInterval) -> Void)?
    nonisolated func setClockOffset(_ offset: Int64,engineNow: UInt64) {
        slot.setClock(hostToEngine:offset,engineToMedia:Int64(CACurrentMediaTime()*1_000_000)-Int64(engineNow))
    }
    nonisolated func setRefresh(hertz: Double) { slot.setRefresh(hertz:hertz) }
    /// Seconds since the decoder finished the frame about to be enqueued.
    var nextFrameAge: CFTimeInterval?
    /// The screen's current EDR headroom, which a PQ frame is tone mapped to (`HDRToneMap`).
    nonisolated func setHeadroom(_ headroom: Double) { slot.setHeadroom(headroom) }
    /// On the main actor, where the layer is made.
    nonisolated init(clock: @escaping @Sendable () -> CMTime,waitsForRefresh: Bool = true) throws {
        drawer=try MetalFrameDrawer();self.clock=clock;self.waitsForRefresh=waitsForRefresh
        layer.device=drawer.device
        layer.framebufferOnly=true;layer.isOpaque=true
        // Three drawables, chosen for even frames over delay. V-Sync had two, as SDL's double
        // buffering on Windows, for a shorter queue. On macOS 27.2.1 two lost a fifth to a third of
        // frames at 120 fps: frames reached the Mac about 4 ms after the refresh phase lock aimed
        // for, so the next one waited out a refresh for a drawable and was skipped. With three, a
        // late frame waits a refresh instead: on TestUFO at home, 0.6% lost and every gap 8.3 ms,
        // but PC to screen about 32 ms against 22 ms, a refresh more. Back to two once phase lock
        // lands frames before the refresh. The skip after `drawableWaitLimit` still keeps the queue
        // from filling. Without V-Sync a frame goes at once, and on two it could wait out a refresh.
        layer.maximumDrawableCount=3
        // Off presents at once, as Nightjar's immediate mode. iOS has no such switch: its layer
        // always waits for the refresh.
        #if os(macOS)
        layer.displaySyncEnabled=waitsForRefresh
        #endif
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace=CGColorSpace(name:CGColorSpace.itur_709)
        layer.backgroundColor=CGColor(gray:0,alpha:1)
        // The drawable is the picture's size and the frame already has its shape; Core Animation
        // stretches one onto the other (see `DisplayLayerPresenter.drawableSize`).
        layer.contentsGravity = .resize
    }
    @MainActor func setDrawableSize(_ size: CGSize) {
        guard size.width >= 1,size.height >= 1 else { return }
        CATransaction.begin();CATransaction.setDisableActions(true)
        layer.drawableSize=size
        CATransaction.commit()
    }
    /// Hands the frame over at once; the render queue draws the slot's next frame when a drawable is free.
    func enqueue(_ sample: sending CMSampleBuffer) async throws -> AVSampleBufferVideoRenderer.Receiver.EnqueueResult {
        if let failure=slot.takeFailure() { throw failure }
        guard let image=CMSampleBufferGetImageBuffer(sample) else { throw VideoDecoderError.invalidSample("sample has no image") }
        let format=VideoLayerFormat(image:image)
        if format != lastFormat { await configure(format);lastFormat=format }
        let toneMap=format.transfer == .pq ? HDRToneMap(sourceNits:HDRToneMap.sourceNits(
            masteringDisplay:CVBufferCopyAttachment(image,kCVImageBufferMasteringDisplayColorVolumeKey,nil) as? Data,
            contentLightLevel:CVBufferCopyAttachment(image,kCVImageBufferContentLightLevelInfoKey,nil) as? Data),headroom:slot.headroom) : nil
        if waitsForRefresh {
            let frame=RenderFrame(image:image,time:CMSampleBufferGetPresentationTimeStamp(sample),
                                  readySeconds:nextFrameAge.map { CACurrentMediaTime()-$0 },enqueuedSeconds:CACurrentMediaTime(),timing:nextFrameTiming,shown:nextFrameShown,toneMap:toneMap)
            let target=UnsafeLayer(layer:layer),drawer=drawer,clock=clock,slot=slot,phaseReport=slot.phaseReport
            await withCheckedContinuation { (done: CheckedContinuation<Void,Never>) in
                renderQueue.async {
                    defer { done.resume() }
                    let asked=CACurrentMediaTime()
                    guard let drawable=target.layer.nextDrawable() else { slot.countMissed(.noDrawable);return }
                    // Waiting means every drawable is queued, and left alone they stay queued: about
                    // 20 ms more delay and one frame in four lost. Skipping this one lets them drain.
                    if CACurrentMediaTime()-asked > Self.drawableWaitLimit { slot.countMissed(.waited);return }
                    if let phaseReport,let ready=frame.readySeconds,let latch=slot.lastShownSeconds,let period=slot.refreshNanos {
                        func micros(_ seconds: CFTimeInterval) -> Int64 { Int64(seconds*1_000_000) }
                        phaseReport(UInt64(micros(ready)),UInt64(micros(CACurrentMediaTime())),micros(latch),period)
                    }
                    Self.draw(frame,on:drawable,drawer,clock,slot)
                }
            }
            return .enqueued
        }
        if slot.offer(RenderFrame(image:image,time:CMSampleBufferGetPresentationTimeStamp(sample),
                                  readySeconds:nextFrameAge.map { CACurrentMediaTime()-$0 },enqueuedSeconds:CACurrentMediaTime(),timing:nextFrameTiming,shown:nextFrameShown,toneMap:toneMap)) {
            let target=UnsafeLayer(layer:layer),drawer=drawer,clock=clock,slot=slot
            renderQueue.async { Self.drain(target,drawer,clock,slot) }
        }
        return .enqueued
    }
    /// Waits for the drawable first, so the wait never leaves an older frame to be drawn.
    private nonisolated static func drain(_ target: UnsafeLayer,_ drawer: MetalFrameDrawer,_ clock: @Sendable () -> CMTime,_ slot: MetalFrameSlot<RenderFrame>) {
        while slot.isWaiting {
            // A timeout is a frame missed, not a failed stream.
            guard let drawable=target.layer.nextDrawable() else { slot.discardWaiting();continue }
            guard let frame=slot.take() else { continue }
            draw(frame,on:drawable,drawer,clock,slot)
        }
    }
    private nonisolated static let drawableWaitLimit: CFTimeInterval=0.004
    private nonisolated static func draw(_ frame: RenderFrame,on drawable: any CAMetalDrawable,_ drawer: MetalFrameDrawer,_ clock: @Sendable () -> CMTime,_ slot: MetalFrameSlot<RenderFrame>) {
        let picked=CACurrentMediaTime()
        guard let commands=drawer.queue.makeCommandBuffer() else { slot.countMissed(.failed);return }
        do {
            try drawer.encode(frame.image,to:drawable.texture,commands:commands,toneMap:frame.toneMap)
            let times=FrameTimes()
            commands.addCompletedHandler { _ in times.set(CACurrentMediaTime()) }
            drawable.addPresentedHandler { [committed=CACurrentMediaTime()] in
                if $0.presentedTime == 0 { slot.countMissed(.notShown);return }
                slot.recordShown(seconds:$0.presentedTime,ready:frame.readySeconds)
                frame.shown?($0.presentedTime)
                if let host=frame.timing?.hostMicros,let received=frame.timing?.receiveMicros { slot.recordFromPC(host:host,received:received,shownSeconds:$0.presentedTime) }
                guard let ready=frame.readySeconds,let completed=times.get() else { return }
                func micros(_ from: CFTimeInterval,_ to: CFTimeInterval) -> Int64 { Int64((to-from)*1_000_000) }
                slot.recordStages(PresentationStages(toEnqueue:micros(ready,frame.enqueuedSeconds),forDrawable:micros(frame.enqueuedSeconds,picked),
                    encode:micros(picked,committed),gpu:micros(committed,completed),toScreen:micros(completed,$0.presentedTime)))
            }
            commands.present(drawable)
            commands.commit()
        } catch { slot.fail(error) }
    }
    /// Frames replaced, timed out or never shown, like the display layer's own drop count, by cause.
    nonisolated var dropCauses: RendererDropCauses { slot.causes }
    nonisolated var cadence: ShownCadence { slot.cadence }
    /// PQ goes without `edrMetadata`: with it macOS tone maps in the compositor and full screen is
    /// no longer direct to the display, so the shader tone maps instead (`HDRToneMap`). HLG keeps
    /// macOS's tone map, and the compositor with it; GameStream hosts send PQ.
    /// Only when the format changes, at the first frame and on a switch between SDR and HDR, and
    /// waited for, so the frame that brought the change is drawn into the layer it asked for.
    private func configure(_ format: VideoLayerFormat) async {
        let target=UnsafeLayer(layer:layer)
        await MainActor.run {
            let layer=target.layer
            CATransaction.begin();CATransaction.setDisableActions(true)
            layer.pixelFormat=format.pixelFormat
            layer.colorspace=CGColorSpace(name:format.colorSpaceName)
            // tvOS has no EDR on the layer: an Apple TV puts the TV itself into HDR, through the
            // display criteria the app asks for.
            #if !os(tvOS)
            switch format.transfer {
            case .sdr: layer.edrMetadata=nil;layer.wantsExtendedDynamicRangeContent=false
            case .hlg: layer.edrMetadata = .hlg;layer.wantsExtendedDynamicRangeContent=true
            case .pq: layer.edrMetadata=nil;layer.wantsExtendedDynamicRangeContent=true
            }
            #endif
            CATransaction.commit()
        }
    }
    func flush() { slot.clear() }
    func flush(removingDisplayedImage: Bool) async {
        slot.clear()
        guard removingDisplayedImage else { return }
        let target=UnsafeLayer(layer:layer),drawer=drawer
        await withCheckedContinuation { (continuation: CheckedContinuation<Void,Never>) in
            renderQueue.async {
                defer { continuation.resume() }
                guard let drawable=target.layer.nextDrawable(),let commands=drawer.queue.makeCommandBuffer() else { return }
                let pass=MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture=drawable.texture
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].clearColor=MTLClearColor(red:0,green:0,blue:0,alpha:1)
                pass.colorAttachments[0].storeAction = .store
                commands.makeRenderCommandEncoder(descriptor:pass)?.endEncoding()
                commands.present(drawable);commands.commit()
            }
        }
    }
}

/// Host time since the stream's first frame. It runs whatever the frames do.
final class MetalTimeline: @unchecked Sendable {
    private let lock=NSLock()
    private let clock: () -> CMTime
    private var origin: CMTime
    init(clock: @escaping () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }) { self.clock=clock;origin=clock() }
    func restart() { lock.lock();defer { lock.unlock() };origin=clock() }
    func now() -> CMTime { lock.lock();defer { lock.unlock() };return CMTimeSubtract(clock(),origin) }
}

private struct RenderFrame: @unchecked Sendable { let image: CVPixelBuffer;let time: CMTime;let readySeconds: CFTimeInterval?;let enqueuedSeconds: CFTimeInterval;let timing: VideoFrameTiming?;let shown: (@Sendable (CFTimeInterval) -> Void)?;let toneMap: HDRToneMap? }
/// When the GPU finished, from one Metal callback to the next.
private final class FrameTimes: @unchecked Sendable {
    private let lock=NSLock();private var completed: CFTimeInterval?
    func set(_ value: CFTimeInterval) { lock.lock();defer { lock.unlock() };completed=value }
    func get() -> CFTimeInterval? { lock.lock();defer { lock.unlock() };return completed }
}
/// CAMetalLayer's nextDrawable is meant to be called off the main thread.
private struct UnsafeLayer: @unchecked Sendable { let layer: CAMetalLayer }

/// The frames waiting for a drawable, oldest first. Past `capacity` the oldest goes, and that counts
/// as missed; a capacity of one is always the newest frame.
final class MetalFrameSlot<Frame>: @unchecked Sendable {
    private let lock=NSLock()
    private let capacity: Int
    private var frames: [Frame]=[]
    private var draining=false
    private var failure: (any Error)?
    private var missedCauses=RendererDropCauses()
    private var shown=ShownCadence()
    init(capacity: Int = 1) { self.capacity=max(1,capacity) }
    /// True when the caller must start draining.
    func offer(_ next: Frame) -> Bool {
        lock.lock();defer { lock.unlock() }
        if frames.count >= capacity { frames.removeFirst();missedCauses.count(.replaced) }
        frames.append(next)
        if draining { return false };draining=true;return true
    }
    /// Whether to keep draining; false also ends the drain, so `offer` starts another.
    var isWaiting: Bool {
        lock.lock();defer { lock.unlock() }
        if frames.isEmpty { draining=false;return false }
        return true
    }
    func take() -> Frame? { lock.lock();defer { lock.unlock() };return frames.isEmpty ? nil : frames.removeFirst() }
    func discardWaiting() { lock.lock();defer { lock.unlock() };if !frames.isEmpty { missedCauses.count(.noDrawable);frames.removeFirst() } }
    /// A flush: the waiting frame is no longer wanted, which is not a miss.
    func clear() { lock.lock();defer { lock.unlock() };frames=[] }
    func countMissed(_ cause: RendererDropCause) { lock.lock();defer { lock.unlock() };missedCauses.count(cause) }
    func recordShown(seconds: CFTimeInterval,ready: CFTimeInterval? = nil) {
        lock.lock();defer { lock.unlock() }
        lastShown=seconds
        shown.record(presentedMicros:Int64(seconds*1_000_000),readyToShownMicros:ready.map { Int64((seconds-$0)*1_000_000) })
    }
    func recordStages(_ stages: PresentationStages) { lock.lock();defer { lock.unlock() };shown.record(stages:stages) }
    private var lastShown: CFTimeInterval?
    private var refresh: Int64?
    private var screenHeadroom=1.0
    private var phase: (@Sendable (UInt64,UInt64,Int64,Int64) -> Void)?
    /// The screen's current EDR headroom, set on the main actor and read where frames are drawn.
    var headroom: Double { lock.lock();defer { lock.unlock() };return screenHeadroom }
    func setHeadroom(_ value: Double) { lock.lock();defer { lock.unlock() };screenHeadroom=value }
    var phaseReport: (@Sendable (UInt64,UInt64,Int64,Int64) -> Void)? { lock.lock();defer { lock.unlock() };return phase }
    func setPhaseReport(_ report: (@Sendable (UInt64,UInt64,Int64,Int64) -> Void)?) { lock.lock();defer { lock.unlock() };phase=report }
    /// The panel's last present, which is on its refresh grid with V-Sync on.
    var lastShownSeconds: CFTimeInterval? { lock.lock();defer { lock.unlock() };return lastShown }
    var refreshNanos: Int64? { lock.lock();defer { lock.unlock() };return refresh }
    func setRefresh(hertz: Double) { lock.lock();defer { lock.unlock() };refresh=hertz > 0 ? Int64(1_000_000_000/hertz) : nil }
    private var hostToEngine: Int64?,engineToMedia: Int64=0
    func setClock(hostToEngine: Int64,engineToMedia: Int64) {
        lock.lock();defer { lock.unlock() };self.hostToEngine=hostToEngine;self.engineToMedia=engineToMedia
    }
    func recordFromPC(host: Int64,received: UInt64,shownSeconds: CFTimeInterval) {
        lock.lock();defer { lock.unlock() }
        guard let hostToEngine else { return }
        let onEngine=host+hostToEngine
        shown.record(pcToReceivedMicros:Int64(received)-onEngine,pcToShownMicros:Int64(shownSeconds*1_000_000)-(onEngine+engineToMedia))
    }
    var cadence: ShownCadence { lock.lock();defer { lock.unlock() };return shown }
    var missed: UInt64 { causes.total }
    var causes: RendererDropCauses { lock.lock();defer { lock.unlock() };return missedCauses }
    func fail(_ error: any Error) { lock.lock();defer { lock.unlock() };failure=error }
    /// Reported once, at the next frame, through the presenter's usual failure path.
    func takeFailure() -> (any Error)? { lock.lock();defer { lock.unlock() };defer { failure=nil };return failure }
}
