import SwiftUI
import UIKit
import GameController
import MysticCore
import MysticKit
import MysticStream

struct RootView: View {
    let model: AppModel
    var body: some View {
        switch model.phase {
        case .hosts,.connecting: HostsView(model:model)
        case .pairing(let pin): PairingView(model:model,pin:pin)
        case .apps: AppsView(model:model)
        case .starting,.streaming: StreamScreen(model:model)
        }
    }
}

struct HostsView: View {
    let model: AppModel
    @State private var address=""
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.discovery.hosts) { host in
                        Button { model.connect(address:host.endpoint.address,port:host.endpoint.port) } label: {
                            VStack(alignment:.leading) {
                                Text(host.name)
                                Text(host.endpoint.address).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: { Text("On your network") } footer: { Text(model.discovery.status) }
                if !model.savedHosts.hosts.isEmpty {
                    Section("PCs") {
                        ForEach(model.savedHosts.hosts) { host in
                            Button { model.connect(address:host.endpoint.address,port:host.endpoint.port) } label: {
                                VStack(alignment:.leading) {
                                    Text(host.name)
                                    Text(host.endpoint.address).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section("Add a PC") {
                    TextField("IP address or host name",text:$address)
                        .addressKeyboard()
                    Button("Connect") { model.connect(address:address) }.disabled(address.isEmpty)
                }
                if model.phase == .connecting || model.errorMessage != nil {
                    Section {
                        if model.phase == .connecting { Label(model.status,systemImage:"network") }
                        if let error=model.errorMessage { Text(error).foregroundStyle(.red) }
                    }
                }
                Section {
                    NavigationLink("Settings") { SettingsView(model:model) }
                    NavigationLink("Session log") { LogView(model:model) }
                }
            }
            .navigationTitle("Mystic")
        }
        .onAppear { model.discovery.start() }
        .onDisappear { model.discovery.stop() }
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel
    private static let resolutions=[StreamPreferences.nativeResolution,"1280x720","1920x1080","2560x1440","3840x2160"]
    private static let rates: [UInt32]=[StreamPreferences.displayFrameRate]+Platform.frameRates
    private static let bitrates: [Int32]=[StreamPreferences.recommendedBitrate,10,20,30,50,80,100,150]
    var body: some View {
        Form {
            Picker("Resolution",selection:$model.video.resolution) {
                ForEach(Self.resolutions,id:\.self) { Text($0 == StreamPreferences.nativeResolution ? Platform.matchDisplay : $0).tag($0) }
            }
            Picker("Frame rate",selection:$model.video.fps) {
                ForEach(Self.rates,id:\.self) { Text($0 == StreamPreferences.displayFrameRate ? Platform.matchDisplay : "\($0) fps").tag($0) }
            }
            Picker("Bitrate",selection:$model.video.bitrateMbps) {
                ForEach(Self.bitrates,id:\.self) { Text($0 == StreamPreferences.recommendedBitrate ? "Recommended" : "\($0) Mbit/s").tag($0) }
            }
            Picker("Codec",selection:$model.video.codec) {
                ForEach(StreamPreferences.codecs,id:\.self) { Text($0 == "auto" ? "Automatic" : $0.uppercased()).tag($0) }
            }
            Section {
                Toggle("Send the session log to the PC",isOn:$model.sendLogToPC)
            } footer: {
                Text("Each log line goes to the PC you connect to, on UDP port \(RemoteLog.port), for troubleshooting. Build \(AppModel.build).")
            }
            Section {
                Text(Platform.settingsNote)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings")
    }
}

struct PairingView: View {
    let model: AppModel
    let pin: String
    var body: some View {
        VStack(spacing:40) {
            Text("Pair with \(model.hostName)").font(.title2)
            Text(pin).font(.system(size:160,weight:.bold,design:.monospaced))
            Text(model.status).foregroundStyle(.secondary)
            Button("Cancel") { model.cancel() }
        }
        .onBack { model.cancel() }
    }
}

struct AppsView: View {
    let model: AppModel
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:30) {
                    if let error=model.errorMessage { Text(error).foregroundStyle(.red) }
                    if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:380),spacing:40)],spacing:40) {
                        ForEach(model.apps) { app in
                            Button { model.launch(app) } label: {
                                Text(app.name).font(.headline).multilineTextAlignment(.center)
                                    .frame(maxWidth:.infinity,minHeight:180).padding(.horizontal,20)
                            }
                            .appCardStyle()
                        }
                    }
                    HStack(spacing:40) {
                        Button("Other PCs") { model.cancel() }
                        NavigationLink("Settings") { SettingsView(model:model) }
                        NavigationLink("Session log") { LogView(model:model) }
                    }
                }
                .padding(60)
            }
            .navigationTitle(model.hostName)
        }
        .onBack { model.cancel() }
    }
}

struct LogView: View {
    let model: AppModel
    var body: some View {
        List(Array(model.log.enumerated().reversed()),id:\.offset) { Text($0.element).font(.caption) }
            .navigationTitle("Session log")
    }
}

struct StreamScreen: View {
    let model: AppModel
    @State private var showsLeave=false
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let presenter=model.presenter { StreamVideo(presenter:presenter).ignoresSafeArea() }
            if model.phase == .starting {
                VStack(spacing:30) {
                    ProgressView()
                    Text(model.status)
                    Text(Platform.leaveHint).font(.caption).foregroundStyle(.secondary)
                }
            }
            #if !os(tvOS)
            // No Siri Remote here: a tap on the picture shows a Leave button for a few seconds.
            Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                .onTapGesture { showsLeave.toggle() }
            if showsLeave {
                VStack {
                    HStack {
                        Spacer()
                        Button("Leave",systemImage:"xmark.circle.fill") { showsLeave=false;model.leave() }
                            .buttonStyle(.borderedProminent).padding()
                    }
                    Spacer()
                }
                .task { try? await Task.sleep(for:.seconds(4));showsLeave=false }
            }
            #endif
        }
        #if !os(tvOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #endif
    }
}

struct StreamVideo: UIViewControllerRepresentable {
    let presenter: DisplayLayerPresenter
    func makeUIViewController(context: Context) -> StreamViewController { StreamViewController(presenter:presenter) }
    func updateUIViewController(_ controller: StreamViewController,context: Context) {}
}

/// While a stream shows, game controllers belong to the PC: with `controllerUserInteractionEnabled`
/// off, tvOS hands their buttons only to GameController, so B or Menu don't also leave the screen.
final class StreamViewController: GCEventViewController {
    private let presenter: DisplayLayerPresenter
    init(presenter: DisplayLayerPresenter) {
        self.presenter=presenter
        super.init(nibName:nil,bundle:nil)
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidLoad() {
        super.viewDidLoad()
        controllerUserInteractionEnabled=false
        view.backgroundColor = .black
        view.layer.masksToBounds=true
        view.layer.addSublayer(presenter.surface)
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        presenter.layout(in:view.bounds,pixelsPerPoint:traitCollection.displayScale)
    }
}

/// What differs between the TV and a touch screen, in one place.
enum Platform {
    #if os(tvOS)
    static let matchDisplay="Match the TV"
    static let frameRates: [UInt32]=[30,60]
    static let leaveHint="Back on the Siri Remote, or Start + Select + LB + RB, leaves the stream."
    static let settingsNote="HDR and 120 Hz come later: on Apple TV the app has to switch the TV's own mode for them."
    #else
    static let matchDisplay="Match the display"
    static let frameRates: [UInt32]=[30,60,90,120]
    static let leaveHint="Tap the picture for Leave, or press Start + Select + LB + RB."
    static let settingsNote="HDR comes later. Match the display follows its size and refresh rate, up to 120 Hz on ProMotion."
    #endif
}

extension View {
    /// The TV's Back (Menu) button; a touch screen has none.
    @ViewBuilder func onBack(_ action: @escaping () -> Void) -> some View {
        #if os(tvOS)
        onExitCommand(perform:action)
        #else
        self
        #endif
    }
    @ViewBuilder func appCardStyle() -> some View {
        #if os(tvOS)
        buttonStyle(.card)
        #else
        buttonStyle(.bordered)
        #endif
    }
    @ViewBuilder func addressKeyboard() -> some View {
        #if os(tvOS)
        self
        #else
        keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never).autocorrectionDisabled()
        #endif
    }
}
