import AirtapCore
import AppKit
import SwiftUI

@MainActor
final class Model: ObservableObject {
    static let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/airtap.log")

    private static let lastSpeakerKey = "lastSpeaker"
    private static let iconSize = NSSize(width: 16, height: 16)

    @Published var apps: [ListedApp] = []
    @Published var speakers: [Speaker] = []
    @Published var app = ""
    @Published var speaker = "" {
        didSet {
            // Only a person's own pick is worth remembering, not the default chosen after a scan.
            guard !isApplyingSelection, speaker != oldValue else { return }
            userChoseSpeaker = true
            UserDefaults.standard.set(speaker, forKey: Self.lastSpeakerKey)
        }
    }
    private(set) var icons: [String: NSImage] = [:]
    private var userChoseSpeaker = false
    private var isApplyingSelection = false
    @Published var volume = 30.0 {
        didSet { session?.setVolume(volume) }
    }
    @Published var status = "Idle"
    @Published var health: StreamHealth?
    @Published var failed = false
    @Published var isScanning = false
    @Published var isStopping = false
    @Published var debug = Log.isDebugEnabled {
        didSet { Log.isDebugEnabled = debug }
    }
    private var session: StreamSession?

    var isStreaming: Bool { session != nil }

    func quit() {
        if isStreaming {
            let alert = NSAlert()
            alert.messageText = "Quit airtap?"
            alert.informativeText = "Audio is streaming to \(speaker) and will stop."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        NSApplication.shared.terminate(nil)
    }

    init() {
        let file = Log.fileSink(url: Self.logURL, maxBytes: 2 * 1024 * 1024)
        Log.sink = { line in
            file(Log.dated(line))
            Log.writeToStandardError(line)
        }
    }

    func refresh() {
        refreshApps()
        guard !isScanning else { return }
        isScanning = true
        Thread.detachNewThread {
            let found = SpeakerDiscovery.discover(timeout: 4)
            DispatchQueue.main.async {
                self.speakers = SpeakerChoice.retaining(self.isStreaming ? self.speaker : nil, in: found, from: self.speakers)
                self.isApplyingSelection = true
                let saved = UserDefaults.standard.string(forKey: Self.lastSpeakerKey)
                self.speaker = SpeakerChoice.select(
                    saved: saved, available: found.map(\.name), current: self.speaker, userChose: self.userChoseSpeaker, isStreaming: self.isStreaming
                )
                self.isApplyingSelection = false
                Log.info("app", "found \(found.count) speakers; selected '\(self.speaker)' (last used: '\(saved ?? "none")')")
                self.isScanning = false
            }
        }
    }

    private func refreshApps() {
        let running = NSWorkspace.shared.runningApplications.compactMap { application -> (RunningApp, NSImage?)? in
            guard AppCatalog.isListable(application.activationPolicy), let id = application.bundleIdentifier else { return nil }
            return (RunningApp(bundleID: id, name: application.localizedName ?? id, isRegular: application.activationPolicy == .regular), application.icon)
        }
        let inUse = isStreaming ? app : nil
        let listed = AppCatalog.listed(audio: audioApps(), running: running.map(\.0), excluding: Bundle.main.bundleIdentifier, keeping: inUse)
        apps = AppCatalog.retaining(inUse, in: listed, from: apps)
        icons = [:]
        for (app, icon) in running {
            guard let image = icon?.copy() as? NSImage else { continue }
            image.size = Self.iconSize
            icons[app.bundleID] = image
        }
        if let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil) {
            image.size = Self.iconSize
            icons[AppCatalog.musicPlayerService.bundleID] = image
        }
        Log.debug("app") { "apps with audio: \(self.apps.map { "\($0.name)\($0.isPlaying ? "*" : "")" }), icons for \(self.icons.count) running apps" }
        // The app that was selected may have stopped making sound; keep it only if it is still listed.
        if !isStreaming, !apps.contains(where: { $0.bundleID == app }) { app = apps.first?.bundleID ?? "" }
    }

    func toggle() {
        if let session {
            // Stopping un-mutes the app and says goodbye to the speaker; a new session must not start before that is done.
            self.session = nil
            isStopping = true
            status = "Stopping…"
            Thread.detachNewThread {
                session.stop()
                DispatchQueue.main.async {
                    self.isStopping = false
                    self.health = nil
                    self.failed = false
                    self.status = "Idle"
                }
            }
            return
        }
        let session = StreamSession(app: app, speaker: speaker, matchesSpeakerExactly: true, volume: volume)
        session.onState = { state in
            DispatchQueue.main.async { self.show(state) }
        }
        session.onHealth = { health in
            DispatchQueue.main.async { if self.session != nil { self.health = health } }
        }
        failed = false
        do {
            try session.start()
            self.session = session
            status = "Connecting to \(speaker)…"
        } catch {
            failed = true
            status = "\(error)"
        }
    }

    private func show(_ state: StreamSession.State) {
        guard session != nil else { return }
        switch state {
        case .connecting: status = "Connecting to \(speaker)…"
        case .streaming(let name): status = "Streaming to \(name)"
        case .reconnecting(let reason):
            health = nil
            status = "Reconnecting: \(reason)"
        }
    }

    /// What the dot beside the status line means.
    var indicator: (color: Color, text: String) {
        if failed { return (.red, status) }
        guard isStreaming else { return (.secondary, status) }
        guard let health else { return (.orange, status) }
        return (health.assessment.level == .good ? .green : .yellow, health.summary)
    }
}

struct MenuView: View {
    static let detailsWindowID = "details"

    @ObservedObject var model: Model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("App", selection: $model.app) {
                ForEach(model.apps) { app in
                    Label {
                        Text(app.name + (app.isPlaying ? "  ▶" : ""))
                    } icon: {
                        Image(nsImage: model.icons[app.bundleID] ?? NSImage())
                    }
                    .tag(app.bundleID)
                }
            }
            .disabled(model.isStreaming)
            Picker("Speaker", selection: $model.speaker) {
                ForEach(model.speakers, id: \.name) { Text($0.name).tag($0.name) }
            }
            .disabled(model.isStreaming)
            HStack {
                Text("Volume")
                Slider(value: $model.volume, in: 0...100)
            }
            HStack {
                Button(model.isStreaming ? "Stop" : "Start") { model.toggle() }
                    .disabled(model.app.isEmpty || model.speaker.isEmpty || model.isStopping)
                Button(model.isScanning ? "Scanning…" : "Refresh") { model.refresh() }
                    .disabled(model.isScanning)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(model.indicator.color).frame(width: 8, height: 8)
                Text(model.indicator.text).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            if model.health != nil {
                Button("Technical details…") {
                    openWindow(id: Self.detailsWindowID)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                .font(.caption)
            }
            Divider()
            Toggle("Debug log", isOn: $model.debug).font(.caption)
            HStack {
                Button("Open log") { NSWorkspace.shared.open(Model.logURL) }.font(.caption)
                Spacer()
                Button("Quit") { model.quit() }
            }
        }
        .padding(12)
        .frame(width: 330)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(WindowFitter(trigger: [model.health != nil]))
        .onAppear { model.refresh() }
    }
}

/// A menu bar window keeps the tallest height it has had, so after the content shrinks it is resized to fit, top edge fixed.
struct WindowFitter: NSViewRepresentable {
    let trigger: [Bool]

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window, let content = window.contentView else { return }
            let fitting = content.fittingSize.height
            let delta = window.contentLayoutRect.height - fitting
            guard abs(delta) > 1 else { return }
            var frame = window.frame
            frame.size.height -= delta
            frame.origin.y += delta
            window.setFrame(frame, display: true)
        }
    }
}

struct DetailsWindow: View {
    @ObservedObject var model: Model

    var body: some View {
        Group {
            if let health = model.health {
                DetailsView(health: health)
            } else {
                Text("No active stream").foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(minWidth: 320, alignment: .topLeading)
    }
}

struct DetailsView: View {
    let health: StreamHealth

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(health.sections, id: \.title) { section in
                VStack(alignment: .leading, spacing: 2) {
                    Text(section.title).font(.caption.weight(.semibold))
                    ForEach(section.rows, id: \.label) { row in
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.label).foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Text(row.value).monospacedDigit().multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
            if !health.assessment.problems.isEmpty {
                Text(health.assessment.problems.joined(separator: "\n")).foregroundStyle(.yellow)
            }
        }
        .font(.caption)
    }
}

@main
struct AirtapApp: App {
    /// Owned here, not by the popover's view, so a running stream stays reachable however the popover is rebuilt.
    @StateObject private var model: Model

    init() {
        // Scan at launch rather than when the popover is first opened, so the last speaker is already picked by then.
        let model = MainActor.assumeIsolated {
            let model = Model()
            model.refresh()
            return model
        }
        _model = StateObject(wrappedValue: model)
    }

    var body: some Scene {
        MenuBarExtra("airtap", systemImage: "airplayaudio") { MenuView(model: model) }
            .menuBarExtraStyle(.window)
        Window("Technical Details", id: MenuView.detailsWindowID) { DetailsWindow(model: model) }
            .windowResizability(.contentSize)
    }
}
