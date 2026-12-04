import Foundation
import GameController
import Observation
import UIKit
import MysticCore
import MysticKit
import MysticStream

/// The apps' one model: saved PCs, pairing, the PC's apps and one stream at a time.
/// The stream itself is the Mac app's pipeline (StreamSession, StreamControllers, and
/// MysticStream's presenter, decoder and audio); this only puts the steps in order.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable { case hosts,connecting,pairing(pin: String),apps,starting,streaming }
    private(set) var phase: Phase = .hosts
    private(set) var status=""
    private(set) var errorMessage: String?
    private(set) var hostName=""
    private(set) var apps: [HostApp]=[]
    private(set) var log: [String]=[]
    private(set) var presenter: DisplayLayerPresenter?
    let savedHosts=SavedHosts()
    /// GameStream hosts announcing themselves on the network (Sunshine, Wolf), by address.
    let discovery: HostDiscovery
    /// The session log also goes to the PC (RemoteLog), unless Settings turns that off.
    var sendLogToPC: Bool {
        didSet { UserDefaults.standard.set(sendLogToPC,forKey:"tv.remotelog.v1");remote.setEnabled(sendLogToPC) }
    }
    /// The commit this build came from, as the build script stamps it into Info.plist.
    static let build=Bundle.main.object(forInfoDictionaryKey:"MysticBuild") as? String ?? "dev"
    /// Resolution, frame rate, bitrate and codec, kept between launches. The defaults follow the
    /// display: its resolution and refresh rate, with the bitrate Nightjar recommends for them.
    var video: StreamVideoSettings {
        didSet { if let data=try? JSONEncoder().encode(video) { UserDefaults.standard.set(data,forKey:"tv.video.v1") } }
    }
    init() {
        video=UserDefaults.standard.data(forKey:"tv.video.v1").flatMap { try? JSONDecoder().decode(StreamVideoSettings.self,from:$0) } ?? StreamVideoSettings()
        let sendLog=UserDefaults.standard.object(forKey:"tv.remotelog.v1") as? Bool ?? true
        sendLogToPC=sendLog
        #if os(tvOS)
        let app="MysticTV"
        #else
        let app="MysticMobile"
        #endif
        remote=RemoteLog(app:app,build:Self.build,device:UIDevice.current.model)
        remote.setEnabled(sendLog)
        let transport=AddressDiscovery()
        discovery=HostDiscovery(transport:transport)
        transport.note={ [weak self] line in self?.record(line) }
        // Before any connect, the log goes to the first PC found.
        transport.found={ [weak self] address in
            guard let self,self.target == nil else { return }
            self.logTarget(address)
        }
        record("\(app) \(Self.build) on \(UIDevice.current.systemName) \(UIDevice.current.systemVersion).")
        watchControllers()
    }

    @ObservationIgnored private let vault=CredentialsVault()
    @ObservationIgnored private let remote: RemoteLog
    @ObservationIgnored private var controllerObservers: [any NSObjectProtocol]=[]
    @ObservationIgnored private let clock: DateFormatter={
        let f=DateFormatter();f.locale=Locale(identifier:"en_US_POSIX");f.dateFormat="HH:mm:ss.SSS";return f
    }()
    @ObservationIgnored private var connection: (any HostService)?
    @ObservationIgnored private var target: HostEndpoint?
    @ObservationIgnored private var info: HostInfo?
    @ObservationIgnored private var capabilities: VideoCapabilities?
    @ObservationIgnored private var session: StreamSession?
    @ObservationIgnored private var decoder: VideoToolboxDecoder?
    @ObservationIgnored private var audio: AudioPlayer?
    @ObservationIgnored private var controllers: StreamControllers?
    @ObservationIgnored private var feedback: Task<Void,Never>?
    @ObservationIgnored private var operation: Task<Void,Never>?
    /// Every step checks it after each wait, so a step that a newer one replaced drops its result.
    @ObservationIgnored private var generation=UUID()

    func record(_ line: String) {
        let stamped="\(clock.string(from:Date())) \(line)"
        log.append(stamped)
        if log.count > 300 { log.removeFirst(log.count-300) }
        remote.send(stamped)
    }
    /// Lines only the PC gets: the engine's protocol log, with anything key-like taken out.
    private func recordRemoteOnly(_ line: String) {
        let redacted=line.replacingOccurrences(of:"[0-9A-Fa-f]{24,}",with:"<redacted>",options:.regularExpression)
        remote.send("\(clock.string(from:Date())) engine: \(redacted)")
    }
    /// The PC's address is where the log goes; the first PC found is the best guess before a connect.
    func logTarget(_ address: String) { remote.target(address) }
    /// Lifecycle, as the app moves between foreground and background.
    func scene(_ phase: String) {
        record("App \(phase).")
        if phase == "active",self.phase == .hosts { discovery.refresh() }
    }
    /// Each controller as it comes and goes, with the motion it reports (the accelerometer needs
    /// `motion`; Moonlight's iOS client also wanted gravity and user acceleration).
    private func watchControllers() {
        let center=NotificationCenter.default
        let describe: @MainActor (GCController,String) -> Void={ [weak self] pad,event in
            var parts=["\(pad.vendorName ?? "controller") (\(pad.productCategory)) \(event)"]
            parts.append(pad.extendedGamepad != nil ? "extended gamepad" : pad.microGamepad != nil ? "micro gamepad" : "no gamepad profile")
            if let motion=pad.motion {
                parts.append("motion: rotation \(motion.hasRotationRate), gravity+user accel \(motion.hasGravityAndUserAcceleration), attitude \(motion.hasAttitude), manual sensors \(motion.sensorsRequireManualActivation)")
            } else { parts.append("no motion") }
            parts.append(pad.light != nil ? "light" : "no light")
            parts.append(pad.haptics != nil ? "haptics" : "no haptics")
            if let battery=pad.battery { parts.append("battery \(Int(battery.batteryLevel*100))%") }
            self?.record("Controller: "+parts.joined(separator:", ")+".")
        }
        controllerObservers.append(center.addObserver(forName:.GCControllerDidConnect,object:nil,queue:.main) { note in
            // Delivered on the main queue, where the controller is used; GCController isn't Sendable.
            nonisolated(unsafe) let pad=note.object as? GCController
            MainActor.assumeIsolated { if let pad { describe(pad,"connected") } }
        })
        controllerObservers.append(center.addObserver(forName:.GCControllerDidDisconnect,object:nil,queue:.main) { note in
            nonisolated(unsafe) let pad=note.object as? GCController
            MainActor.assumeIsolated { if let pad { describe(pad,"disconnected") } }
        })
        for pad in GCController.controllers() { describe(pad,"present") }
    }

    // MARK: PCs and pairing

    func connect(address: String,port: UInt16=47989) {
        guard let target=HostEndpoint(address:address.trimmingCharacters(in:.whitespaces),port:port) else {
            errorMessage="Enter the PC's IP address or host name.";return
        }
        stopEverything()
        let token=UUID();generation=token
        errorMessage=nil;phase = .connecting;status="Connecting to \(target.address)…"
        record("Connecting to \(target.address):\(target.port).")
        let vault=vault,name=target.address,hostPort=target.port
        operation=Task { [weak self] in
            do {
                // A name is looked up once, here: the engine looks it up again for every request,
                // and on Apple TV a .local lookup can fail between two steps of pairing.
                let address=await Task.detached { Self.ipv4(for:name) }.value
                guard let self,self.generation == token else { return }
                if address != name { self.record(address.map { "\(name) is \($0)." } ?? "\(name) did not resolve to an IPv4 address; using the name.") }
                let endpoint=address.flatMap { HostEndpoint(address:$0,port:hostPort) } ?? target
                self.target=endpoint
                self.logTarget(endpoint.address)
                let key=endpoint.id,host=endpoint.address
                let connection=try await Task.detached { () throws -> any HostService in
                    try HostConnection(address:host,port:hostPort,identity:vault.identity(),certificate:vault.certificate(for:key))
                }.value
                guard self.generation == token else { connection.cancel();return }
                self.connection=connection
                let info=try await connection.serverInfo()
                guard self.generation == token else { return }
                self.info=info;self.hostName=info.name
                // One entry per PC: an older one under its .local name or an old address goes.
                if !info.uniqueID.isEmpty {
                    for old in self.savedHosts.hosts where old.uniqueID == info.uniqueID && old.endpoint != endpoint { self.savedHosts.remove(old.endpoint) }
                }
                self.savedHosts.remember(endpoint:endpoint,name:info.name,uniqueID:info.uniqueID)
                self.record("Connected to \(info.name) \(info.appVersion ?? "") at \(endpoint.address), \(info.paired ? "paired" : "not paired"), codecs 0x\(String(info.codecSupport,radix:16)).")
                if info.paired { try await self.loadApps(token:token) } else { self.pair(token:token) }
            } catch { self?.fail(error,token:token) }
        }
    }
    /// An IPv4 address for a host name (an address is returned as it is), or nil.
    nonisolated private static func ipv4(for name: String) -> String? {
        var probe=in_addr()
        if inet_pton(AF_INET,name,&probe) == 1 || name.contains(":") { return name }
        for attempt in 0..<3 {
            if attempt > 0 { usleep(300_000) }
            var hints=addrinfo();hints.ai_family=AF_INET;hints.ai_socktype=SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(name,nil,&hints,&list) == 0,let first=list else { continue }
            defer { freeaddrinfo(list) }
            guard let raw=first.pointee.ai_addr else { continue }
            var addr=raw.withMemoryRebound(to:sockaddr_in.self,capacity:1) { $0.pointee.sin_addr }
            var text=[CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET,&addr,&text,socklen_t(INET_ADDRSTRLEN)) != nil { return String(cString:text) }
        }
        return nil
    }
    /// Shows a PIN for the PC's pairing page, as the Mac app does.
    private func pair(token: UUID) {
        guard let connection,let target else { return }
        let pin=String(format:"%04d",Int.random(in:0...9999))
        phase = .pairing(pin:pin);status="Enter this PIN on \(hostName) to pair."
        record("Pairing with \(hostName) at \(target.address): waiting for the PIN on the PC.")
        let vault=vault,key=target.id
        operation=Task { [weak self] in
            do {
                let paired=try await connection.pair(pin:pin)
                self?.record("Pairing: the PC accepted; saving its certificate.")
                try await Task.detached { try vault.saveCertificate(paired.certificate,for:key) }.value
                guard let self,self.generation == token else { return }
                let info=try await connection.serverInfo()
                guard self.generation == token else { return }
                guard info.paired else { throw HostConnectionError("The PC did not confirm pairing.") }
                self.info=info
                self.record("Paired with \(info.name).")
                try await self.loadApps(token:token)
            } catch { self?.fail(error,token:token) }
        }
    }
    private func loadApps(token: UUID) async throws {
        guard let connection else { return }
        status="Loading apps…"
        let list=try await connection.apps()
        guard generation == token else { return }
        record("\(list.count) app\(list.count == 1 ? "" : "s") on \(hostName).")
        apps=list;phase = .apps
        status=list.isEmpty ? "\(hostName) has no apps to stream." : ""
    }
    /// Back to the list of PCs.
    func cancel() {
        stopEverything()
        phase = .hosts;status=""
    }

    // MARK: Streaming

    func launch(_ app: HostApp) {
        guard phase == .apps,let connection,let target,let info else { return }
        let token=UUID();generation=token
        phase = .starting;status="Launching \(app.name)…";errorMessage=nil
        record("Launching \(app.name).")
        operation=Task { [weak self] in
            guard let self else { return }
            do {
                if self.capabilities == nil { self.capabilities=await VideoCapabilities.probe() }
                guard self.generation == token,let capabilities=self.capabilities else { return }
                let video=self.video.validated(),screen=Self.screen()
                let mode=video.mode(displayPixels:screen.pixels,displayHertz:screen.hertz)
                // As the Mac: plain 4:2:0 SDR, of the chosen codec or any the decoder and the PC both have.
                var base=capabilities.supportedFormats & 0x1101
                switch video.codec {
                case "h264": base &= 0xF
                case "hevc": base &= 0xF00
                case "av1": base &= 0xF000
                default: break
                }
                let color=ColorOffer.make(base:base,decodable:0,hostCodecs:info.codecSupport,hdr:false,yuv444:false,sdr10:false,decoderReason:"")
                self.record("Decoder formats 0x\(String(capabilities.supportedFormats,radix:16)), PC codecs 0x\(String(info.codecSupport,radix:16)), offering 0x\(String(color.formats,radix:16)).")
                guard color.formats != 0 else { throw HostConnectionError("This device and the PC have no codec in common for these settings.") }
                self.record("Mode \(mode.width)x\(mode.height) at \(mode.fps) fps, \(mode.bitrateKbps/1000) Mbit/s, codec \(video.codec).")
                var options=LaunchOptions(app:app)
                options.width=mode.width;options.height=mode.height;options.fps=mode.fps
                options.clientRefreshRateX100=UInt32((screen.hertz ?? Double(mode.fps))*100)
                let pads=GCController.controllers().filter { $0.extendedGamepad != nil }.count
                options.gamepadMask=UInt16((1 << min(StreamControllers.slots,pads))-1)
                let launch=try await connection.launch(options)
                guard self.generation == token else { return }
                var config=StreamConfiguration()
                config.width=Int32(mode.width);config.height=Int32(mode.height);config.fps=Int32(mode.fps)
                config.bitrateKbps=mode.bitrateKbps;config.supportedVideoFormats=color.formats
                config.colorSpace=1;config.colorRange=0
                config.clientRefreshRateX100=Int32(options.clientRefreshRateX100)
                config.remoteInputAESKey=launch.key;config.remoteInputAESIV=launch.iv
                self.start(launch:launch,configuration:config,capabilities:capabilities,host:target.address,token:token)
            } catch { self.fail(error,token:token) }
        }
    }
    /// The display's current mode (the TV's output on Apple TV), which Native and Display follow.
    private static func screen() -> (pixels: (width: UInt32,height: UInt32)?,hertz: Double?) {
        guard let screen=UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.screen }).first else { return (nil,nil) }
        let size=screen.nativeBounds.size
        return ((UInt32(max(size.width,size.height)),UInt32(min(size.width,size.height))),Double(screen.maximumFramesPerSecond))
    }
    private func start(launch: LaunchedStream,configuration: StreamConfiguration,capabilities: VideoCapabilities,host: String,token: UUID) {
        do {
            let session=try StreamSession(inputFailure: { [weak self] in
                Task { @MainActor in self?.streamEnded("Controller input could not be delivered, so the stream was stopped.",token:token) }
            },recoveryFailure: { [weak self] message in Task { @MainActor in self?.record(message) } })
            let log: @Sendable (String) -> Void={ [weak self] message in Task { @MainActor in self?.record(message) } }
            let telemetry=VideoTelemetry()
            let presenter=DisplayLayerPresenter(telemetry:telemetry,mode:.lowLatency,vsync:true,renderer:.displayLayer,onFailure:log)
            let decoder=VideoToolboxDecoder(capabilities:capabilities,presenter:presenter,telemetry:telemetry,
                                            requestRecovery: { [weak session] in session?.requestVideoRecovery() },log:log)
            let audio=AudioPlayer(log:log)
            self.session=session;self.presenter=presenter;self.decoder=decoder;self.audio=audio
            controllers=makeControllers(session:session)
            status="Starting the stream…"
            session.start(host:host,launch:launch,configuration:configuration,decoder:decoder,audio:audio,
                event: { [weak self] event in Task { @MainActor in self?.handle(event,token:token) } },
                failure: { [weak self] failure in Task { @MainActor in self?.streamEnded(failure.message,token:token) } })
        } catch { fail(error,token:token) }
    }
    /// Controllers report on their own queue (ControllerActor); what they say comes back here.
    private func makeControllers(session: StreamSession) -> StreamControllers {
        let toMain: @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void={ work in
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
        return ControllerActor.run {
            let controllers=StreamControllers(feedbackFailure: { [weak self] message in toMain { self?.record(message) } },
                send: { [weak session] in session?.send($0) ?? false },
                failure: { [weak self] in toMain { self?.record("Controller input backlog was full.") } })
            // Start + Select + LB + RB, as on the Mac.
            controllers.leave={ [weak self] in toMain { self?.leave() } }
            return controllers
        }
    }
    private func handle(_ event: EngineEvent,token: UUID) {
        guard generation == token else { return }
        switch event {
        case .connected:
            phase = .streaming;status=""
            record("Streaming.")
            if let controllers { ControllerActor.run { controllers.setEnabled(true) } }
            watchRemote()
            monitorFeedback(token:token)
        case .stageStarting(let stage): status="\(stage.name)…";record("\(stage.name)…")
        case .stageComplete(let stage): record("\(stage.name) done.")
        case .stageFailed(let stage,let code): record("\(stage.name) failed (\(code)).")
        case .terminated(let code): streamEnded(StreamRecovery.terminationText(code:code) ?? "The PC ended the stream.",token:token)
        case .log(let message):
            // As the Mac: only the wrapper's own setup lines; protocol logs may carry launch keys.
            if message.hasPrefix("video decoder rejected ") || message.hasPrefix("audio renderer rejected ") { record(message) } else { recordRemoteOnly(message) }
        }
    }
    /// Rumble, triggers, light bar and the sensor rates the PC asks for, as the Mac fetches them.
    private func monitorFeedback(token: UUID) {
        feedback?.cancel()
        guard let session,let controllers else { return }
        feedback=Task { [weak self] in
            while !Task.isCancelled {
                guard let self,self.generation == token else { return }
                let pads = !GCController.controllers().isEmpty
                if pads {
                    let epoch=ControllerActor.run { controllers.feedbackEpoch }
                    let values=await session.takeControllerFeedback()
                    guard self.generation == token,!Task.isCancelled else { return }
                    ControllerActor.run { controllers.applyFeedback(values,epoch:epoch) }
                }
                do { try await Task.sleep(for:.milliseconds(pads ? 16 : 250)) } catch { return }
            }
        }
    }
    /// The Siri Remote isn't a game controller the PC gets, so its Back button leaves the stream.
    /// iPhone and iPad have none; there a tap on the picture offers Leave (StreamScreen).
    private func watchRemote() {
        for controller in GCController.controllers() where controller.extendedGamepad == nil {
            controller.microGamepad?.buttonMenu.pressedChangedHandler={ [weak self] _,_,pressed in
                guard pressed else { return }
                Task { @MainActor in self?.leave() }
            }
        }
    }
    func leave() {
        guard phase == .streaming || phase == .starting else { return }
        record("Left the stream.")
        stopStream()
        phase=apps.isEmpty ? .hosts : .apps;status=""
    }
    private func streamEnded(_ message: String,token: UUID) {
        guard generation == token else { return }
        record(message)
        stopStream()
        errorMessage=message
        phase=apps.isEmpty ? .hosts : .apps;status=""
    }
    private func stopStream() {
        generation=UUID()
        feedback?.cancel();feedback=nil
        operation?.cancel();operation=nil
        if let controllers { ControllerActor.run { controllers.setEnabled(false) } }
        controllers=nil
        for controller in GCController.controllers() { controller.microGamepad?.buttonMenu.pressedChangedHandler=nil }
        session?.stop {}
        session=nil;decoder=nil;audio=nil;presenter=nil
    }
    private func stopEverything() {
        stopStream()
        connection?.cancel();connection=nil
        info=nil;apps=[];hostName=""
    }
    private func fail(_ error: any Error,token: UUID) {
        guard generation == token else { return }
        let message=(error as? HostConnectionError)?.message ?? error.localizedDescription
        record("\(message) [\(String(reflecting:type(of:error))): \(String(describing:error))]")
        errorMessage=message
        if phase == .starting { stopStream();phase=apps.isEmpty ? .hosts : .apps } else { stopEverything();phase = .hosts }
        status=""
    }
}
