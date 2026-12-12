import AppKit
import Observation
import ServiceManagement
import SwiftUI
import ThermaCore

@MainActor
@Observable
final class ThermaModel {
    var snapshot: SensorSnapshot = .empty
    var helperStatus: HelperStatus = .unknown
    var effectiveMode: EffectiveMode = .profile(.auto, .manual)
    var note: String?
    var lastCommand: HelperCommand?
    var triggerIDs: [String] = []
    var selectedProfile: ProfileID = .auto
    var launchAtLogin = false
    var launchAtLoginError: String?

    private var brain: ThermaBrain
    private let store = SettingsStore()
    private let monitor = Monitor()
    private let helper = ThermaHelperClient()
    private var task: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    init() {
        let settings = store.load()
        brain = ThermaBrain(settings: settings)
        selectedProfile = settings.profile
        triggerIDs = settings.triggerBundleIDs
        refreshLaunchAtLogin()
    }

    var hasActiveOverride: Bool { if case .override = effectiveMode { return true }; return false }
    var overrideExpiry: Date? {
        if case .override(let o) = effectiveMode, let e = o.expiresAt {
            let remaining = e - MonotonicClock.now()
            return remaining > 0 ? Date().addingTimeInterval(remaining) : nil
        }
        return nil
    }

    func start() {
        guard task == nil else { return }
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Active thermal monitoring and fan control"
            )
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.brain.engine.reset()
                }
            }
        }
        let monitor = self.monitor
        task = Task { [weak self] in
            while !Task.isCancelled {
                let snap = await monitor.snapshot()  // runs on the actor, off the main thread
                guard let self else { return }
                self.snapshot = snap
                await self.controlStep(snap)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        helper.disconnect()
    }

    /// One control iteration: decide via the brain, then talk to the helper. Helper unreachable ⇒ do nothing.
    /// This loop itself is the sole heartbeat for `thermad` (no separate blind ping timer).
    private func controlStep(_ snap: SensorSnapshot) async {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let validLimits = snap.fans.allSatisfy {
            $0.minRPM.isFinite && $0.maxRPM.isFinite && $0.minRPM > 0 && $0.maxRPM >= $0.minRPM
        }
        let limits = validLimits ? snap.fans.map { FanLimits(min: $0.minRPM, max: $0.maxRPM) } : []
        let now = MonotonicClock.now()

        // Probe the helper first so a missing/dead helper is surfaced without issuing commands.
        let probe = await helper.send(.ping)
        helperStatus = helper.status
        var isUp = false
        if case .success = probe { isUp = true }

        let out = brain.step(ControlInput(
            now: now, controlTemp: snap.controlTemp, fans: limits,
            runningBundleIDs: running, helperReachable: isUp))
        effectiveMode = out.mode
        note = (!validLimits && !snap.fans.isEmpty) ? "invalid fan limits — auto" : out.note
        guard let cmd = out.command else { return }
        lastCommand = cmd
        let req: HelperRequest
        switch cmd {
        case .auto: req = .auto
        case .set(let rpm): req = validLimits ? .set(rpm) : .auto
        }
        let result = await helper.send(req)
        helperStatus = helper.status
        switch result {
        case .success(let resp):
            if !resp.ok {
                note = "Helper error: \(resp.error ?? "unknown")"
                brain.engine.reset()
            }
        case .failure(let err):
            note = "Helper send failed: \(err)"
            brain.engine.reset()
        }
    }

    // MARK: User actions

    func select(_ p: ProfileID) {
        brain.state.selectProfile(p)
        selectedProfile = p
        effectiveMode = brain.state.effective(now: MonotonicClock.now())
        persist()
    }

    func setManual(percent: Double, minutes: Int?) {
        let now = MonotonicClock.now()
        brain.state.setOverride(.percent(percent, duration: minutes.map { Double($0) * 60 }, now: now))
        effectiveMode = brain.state.effective(now: now)
    }

    func maxNow(minutes: Int?) {
        let now = MonotonicClock.now()
        brain.state.setOverride(.maxNow(duration: minutes.map { Double($0) * 60 }, now: now))
        effectiveMode = brain.state.effective(now: now)
    }

    func cancelOverride() {
        brain.state.setOverride(nil)
        effectiveMode = brain.state.effective(now: MonotonicClock.now())
    }

    func addTrigger(_ id: String) {
        let t = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !triggerIDs.contains(t) else { return }
        triggerIDs.append(t)
        persist()
    }

    func removeTrigger(_ id: String) {
        triggerIDs.removeAll { $0 == id }
        persist()
    }

    private func persist() {
        brain.state.settings.triggerBundleIDs = triggerIDs
        store.save(brain.state.settings)
    }

    func runningApps() -> [(name: String, bundleID: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app in app.bundleIdentifier.map { (app.localizedName ?? $0, $0) } }
            .filter { !triggerIDs.contains($0.1) }
            .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    func refreshLaunchAtLogin() {
        let st = SMAppService.mainApp.status
        launchAtLogin = st == .enabled
        if st == .requiresApproval {
            launchAtLoginError = "Approve Therma in System Settings → General → Login Items"
        } else if launchAtLoginError?.contains("Login Items") == true {
            launchAtLoginError = nil
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = "\(error.localizedDescription)"
        }
        refreshLaunchAtLogin()
    }
}

@main
struct ThermaApp: App {
    @State private var model = ThermaModel()

    init() {}

    var body: some Scene {
        MenuBarExtra {
            PopoverView(model: model)
        } label: {
            MenuLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuLabel: View {
    let model: ThermaModel
    var body: some View {
        Text(
            ThermaFormat.menuBarTitle(
                cpuMax: model.snapshot.cpuMax, avgRPM: model.snapshot.avgRPM)
        )
        .monospacedDigit()
        .task { model.start() }
    }
}

struct PopoverView: View {
    @Bindable var model: ThermaModel
    @State private var manualPercent: Double = 60
    @State private var timerMinutes: Int = 0   // 0 = no timer
    @State private var newBundleID = ""

    var body: some View {
        let s = model.snapshot
        VStack(alignment: .leading, spacing: 12) {
            if let e = s.error {
                Text("SMC unavailable: \(e)").font(.caption).foregroundStyle(.red)
            }
            Section("Fans", fans: s.fans)
            temps(s)
            Divider()
            control
            Divider()
            triggers
            Divider()
            maintenance(s)
            Divider()
            HStack {
                Toggle("Launch at login", isOn: Binding(
                    get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                    .toggleStyle(.checkbox).font(.callout)
                Spacer()
                Button("Quit") {
                    model.stop()
                    NSApplication.shared.terminate(nil)
                }
                    .keyboardShortcut("q")
            }
            if let e = model.launchAtLoginError {
                Text(e).font(.caption2).foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            model.start()
            model.refreshLaunchAtLogin()
        }
    }

    // MARK: Control

    private var helperUsable: Bool { model.helperStatus == .connected }

    @ViewBuilder
    private var control: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Fan control").font(.headline)
            helperBanner
            Picker("Profile", selection: Binding(
                get: { model.selectedProfile }, set: { model.select($0) })
            ) {
                ForEach(ProfileID.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(!helperUsable)

            Text(modeDescription).font(.caption).foregroundStyle(.secondary)
            if let n = model.note { Text(n).font(.caption2).foregroundStyle(.orange) }

            HStack {
                Text("Manual").font(.callout)
                Slider(value: $manualPercent, in: 0...100, step: 5)
                Text("\(Int(manualPercent))%").monospacedDigit().font(.callout).frame(width: 40, alignment: .trailing)
            }
            HStack {
                Picker("Timer", selection: $timerMinutes) {
                    Text("No timer").tag(0)
                    Text("15 min").tag(15)
                    Text("30 min").tag(30)
                    Text("60 min").tag(60)
                }
                .labelsHidden().frame(width: 100)
                Button("Set") { model.setManual(percent: manualPercent, minutes: timerMinutes == 0 ? nil : timerMinutes) }
                Button("Max now") { model.maxNow(minutes: timerMinutes == 0 ? nil : timerMinutes) }
                if model.hasActiveOverride {
                    Button("Cancel") { model.cancelOverride() }
                }
            }
            .disabled(!helperUsable)
            if let e = model.overrideExpiry {
                Text("Override ends \(e.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var helperBanner: some View {
        switch model.helperStatus {
        case .connected:
            Label("Helper connected", systemImage: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(.green)
        case .notInstalled:
            Label("Helper not installed — run scripts/install-helper.sh", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        case .unreachable(let m):
            Label("Helper unreachable (\(m)) — control paused", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
        case .unknown:
            Label("Connecting to helper…", systemImage: "ellipsis.circle")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var modeDescription: String {
        switch model.effectiveMode {
        case .override(let o): return o.isMaxNow ? "Manual: max speed" : "Manual: \(Int(o.fraction * 100))% of range"
        case .profile(let id, .trigger): return "\(id.title) (app trigger)"
        case .profile(let id, _): return "Profile: \(id.title)"
        }
    }

    // MARK: Triggers

    @ViewBuilder
    private var triggers: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Performance when these apps run").font(.headline)
            if model.triggerIDs.isEmpty {
                Text("None").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.triggerIDs, id: \.self) { id in
                HStack {
                    Text(id).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { model.removeTrigger(id) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            HStack {
                TextField("bundle id", text: $newBundleID).textFieldStyle(.roundedBorder).font(.caption)
                    .onSubmit { model.addTrigger(newBundleID); newBundleID = "" }
                Button("Add") { model.addTrigger(newBundleID); newBundleID = "" }
                    .disabled(newBundleID.trimmingCharacters(in: .whitespaces).isEmpty)
                Menu("Running…") {
                    ForEach(model.runningApps(), id: \.bundleID) { app in
                        Button(app.name) { model.addTrigger(app.bundleID) }
                    }
                }
                .frame(width: 90)
            }
        }
    }

    @ViewBuilder
    private func temps(_ s: SensorSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Temperatures").font(.headline)
            ForEach(s.groups) { g in
                HStack {
                    Text(g.group.rawValue)
                    Spacer()
                    Text("avg \(ThermaFormat.temp(g.average))  max \(ThermaFormat.temp(g.maximum))")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
    }

    @ViewBuilder
    private func maintenance(_ s: SensorSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Maintenance").font(.headline)
            row("Thermal state", s.thermalState)
            if let m = s.smart, m.smartReadable {
                row("SSD wear", "\(m.percentageUsed)% used")
                row("SSD written", String(format: "%.1f TB", m.terabytesWritten))
                row("SSD spare", "\(m.availableSparePercent)%")
                if let t = m.temperatureCelsius { row("SSD temp", "\(t)°") }
                row("Power-on", "\(m.powerOnHours) h")
                row("Media errors", "\(m.mediaErrors)")
            } else {
                row("SSD SMART", "n/a")
            }
            if let b = s.battery {
                if let h = b.healthPercent {
                    row("Battery health", String(format: "%.0f%%", h))
                } else if let mc = b.maxCapacity {
                    row("Battery capacity", "\(mc)%")
                }
                if let c = b.cycleCount { row("Battery cycles", "\(c)") }
                if let t = b.temperatureCelsius { row("Battery temp", String(format: "%.1f°", t)) }
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k)
            Spacer()
            Text(v).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.callout)
    }
}

struct Section: View {
    let title: String
    let fans: [FanStatus]
    init(_ title: String, fans: [FanStatus]) {
        self.title = title
        self.fans = fans
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            if fans.isEmpty { Text("No fans reported").font(.callout).foregroundStyle(.secondary) }
            ForEach(fans) { f in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("Fan \(f.index + 1)")
                        Text(f.mode.rawValue)
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .background(.quaternary, in: Capsule())
                        Spacer()
                        Text("\(ThermaFormat.rpm(f.actualRPM)) RPM").monospacedDigit()
                    }
                    .font(.callout)
                    ProgressView(
                        value: ThermaFormat.fanFraction(
                            actual: f.actualRPM, min: f.minRPM, max: f.maxRPM))
                    Text(
                        "min \(ThermaFormat.rpm(f.minRPM)) · max \(ThermaFormat.rpm(f.maxRPM))"
                            + (f.targetRPM.map { " · target \(ThermaFormat.rpm($0))" } ?? "")
                    )
                    .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}
