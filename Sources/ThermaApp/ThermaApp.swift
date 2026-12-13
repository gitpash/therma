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
    var helperCapability: FanCapability?
    var helperVersion: String?
    var isHelperBusy = false
    var helperActionMessage: String?
    var availableUpdate: ReleaseInfo?
    var isCheckingUpdates = false
    var updateCheckMessage: String?
    var dismissedUpdateTag: String?
    var installPhase: UpdateInstallPhase?
    var installError: String?
    let canReplaceInPlace: Bool
    var checkForUpdates: Bool {
        didSet {
            updateChecker.isEnabled = checkForUpdates
            if checkForUpdates {
                checkForUpdatesIfDue()
            } else if installPhase == nil {
                availableUpdate = nil
                updateCheckMessage = nil
                installError = nil
            }
        }
    }

    private var brain: ThermaBrain
    private let store = SettingsStore()
    private let monitor = Monitor()
    private let helper = ThermaHelperClient()
    private let updateChecker = UpdateChecker()
    private var task: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var lastPeriodicUpdateCheck: TimeInterval = 0
    private var activity: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    init() {
        let settings = store.load()
        brain = ThermaBrain(settings: settings)
        selectedProfile = settings.profile
        triggerIDs = settings.triggerBundleIDs
        checkForUpdates = updateChecker.isEnabled
        if case .success = UpdateInstaller.validateInstallTarget(bundleURL: Bundle.main.bundleURL) {
            canReplaceInPlace = true
        } else {
            canReplaceInPlace = false
        }
        refreshLaunchAtLogin()
    }

    var helperVersionMismatch: Bool {
        helperStatus == .connected
            && helperVersion != nil
            && helperVersion != ThermaVersion.current
    }

    var canControlFans: Bool {
        guard helperStatus == .connected else { return false }
        if let cap = helperCapability, cap != .controllable { return false }
        return !snapshot.fans.isEmpty
    }

    var capabilityNotice: String? {
        if let cap = helperCapability {
            switch cap {
            case .controllable: break
            case .fanless: return "No controllable fans"
            case .unsupported(let reason): return "Unsupported: \(reason)"
            }
        }
        if snapshot.fans.isEmpty && snapshot.error == nil {
            return "No controllable fans"
        }
        return nil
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
        lastPeriodicUpdateCheck = MonotonicClock.now()
        checkForUpdatesIfDue()
    }

    func stop() {
        task?.cancel()
        task = nil
        updateTask?.cancel()
        updateTask = nil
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

        if checkForUpdates, now - lastPeriodicUpdateCheck >= 3600 {
            lastPeriodicUpdateCheck = now
            checkForUpdatesIfDue()
        }

        // Probe the helper first so a missing/dead helper is surfaced without issuing commands.
        let probe = await helper.send(.ping)
        helperStatus = helper.status
        var isUp = false
        if case .success(let resp) = probe {
            isUp = true
            helperCapability = resp.fanCapability
            helperVersion = resp.build
            if helperActionMessage != nil && !isHelperBusy {
                helperActionMessage = nil
            }
        } else {
            helperCapability = nil
            helperVersion = nil
        }

        let controllableByHelper = helperCapability.map { $0 == .controllable } ?? true
        let effectiveLimits = controllableByHelper ? limits : []
        let out = brain.step(ControlInput(
            now: now, controlTemp: snap.controlTemp, fans: effectiveLimits,
            runningBundleIDs: running, helperReachable: isUp))
        effectiveMode = out.mode
        note = (!validLimits && !snap.fans.isEmpty) ? "invalid fan limits — auto" : out.note
        guard controllableByHelper, let cmd = out.command else { return }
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

    func runHelperAction(_ action: HelperInstallAction) {
        guard !isHelperBusy else { return }
        let resourcesDir = Bundle.main.resourcePath ?? ""
        isHelperBusy = true
        helperActionMessage = nil
        Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                HelperInstaller.run(action, resourcesDir: resourcesDir)
            }.value
            guard let self else { return }
            self.isHelperBusy = false
            switch outcome {
            case .success:
                self.helperActionMessage = nil
                if action == .uninstall {
                    self.helper.disconnect()
                    self.helperStatus = .notInstalled
                    self.helperCapability = nil
                    self.helperVersion = nil
                } else {
                    self.helper.disconnect()
                    let probe = await self.helper.send(.ping)
                    self.helperStatus = self.helper.status
                    if case .success(let resp) = probe {
                        self.helperCapability = resp.fanCapability
                        self.helperVersion = resp.build
                    }
                }
            case .cancelled:
                break
            case .failure(let msg):
                self.helperActionMessage = msg
            }
        }
    }

    func checkForUpdatesIfDue() {
        guard checkForUpdates, updateTask == nil, installPhase == nil else { return }
        let checker = updateChecker
        updateTask = Task { [weak self] in
            let result = await checker.checkIfDue(force: false)
            guard let self else { return }
            self.updateTask = nil
            switch result {
            case .available(let release):
                self.availableUpdate = release
            case .upToDate:
                self.availableUpdate = nil
            case .skipped, .failed:
                break
            }
        }
    }

    func checkForUpdatesNow() {
        guard !isCheckingUpdates, installPhase == nil else { return }
        updateTask?.cancel()
        dismissedUpdateTag = nil
        installError = nil
        updateCheckMessage = nil
        isCheckingUpdates = true
        let checker = updateChecker
        updateTask = Task { [weak self] in
            let result = await checker.checkIfDue(force: true)
            guard let self else { return }
            self.isCheckingUpdates = false
            self.updateTask = nil
            switch result {
            case .available(let release):
                self.availableUpdate = release
                self.updateCheckMessage = "\(release.tag) available"
            case .upToDate:
                self.availableUpdate = nil
                self.updateCheckMessage = "Up to date"
            case .skipped(let reason):
                self.updateCheckMessage = reason.prefix(1).uppercased() + reason.dropFirst()
            case .failed(let reason):
                self.updateCheckMessage = Self.shortUpdateError(reason)
            }
        }
    }

    func dismissUpdateBanner() {
        dismissedUpdateTag = availableUpdate?.tag
    }

    func installAvailableUpdate() {
        guard let release = availableUpdate, installPhase == nil else { return }
        dismissedUpdateTag = nil
        guard canReplaceInPlace else {
            NSWorkspace.shared.open(release.pageURL)
            return
        }
        installError = nil
        installPhase = .downloading
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let staged = try await UpdateInstaller.downloadAndStage(release: release) { [weak self] phase in
                    Task { @MainActor [weak self] in
                        self?.installPhase = phase
                    }
                }
                try UpdateInstaller.launchReplacementScript(
                    staged: staged,
                    destinationAppURL: Bundle.main.bundleURL
                )
                self.stop()
                NSApplication.shared.terminate(nil)
            } catch {
                self.installPhase = nil
                self.installError = error.localizedDescription
            }
        }
    }

    private static func shortUpdateError(_ raw: String) -> String {
        if raw.hasPrefix("HTTP ") { return "Check failed (\(raw))" }
        if raw.localizedCaseInsensitiveContains("not connected")
            || raw.localizedCaseInsensitiveContains("offline")
        {
            return "Check failed (offline)"
        }
        if raw.localizedCaseInsensitiveContains("timed out") {
            return "Check timed out"
        }
        return "Check failed"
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
        .windowResizability(.contentSize)
    }
}

// MARK: - Menu Bar Label

struct MenuLabel: View {
    let model: ThermaModel

    private var isForced: Bool {
        model.snapshot.fans.contains { $0.mode == .forced }
    }

    private var title: String {
        if let rpm = model.snapshot.avgRPM, rpm >= 1 {
            return ThermaFormat.menuBarTitle(cpuMax: model.snapshot.cpuMax, avgRPM: rpm)
        }
        return model.snapshot.cpuMax.map(ThermaFormat.temp) ?? "—"
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isForced ? "fan.fill" : "fan")
            Text(title)
                .monospacedDigit()
            if model.availableUpdate != nil {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .task { model.start() }
    }
}

// MARK: - Popover Root

struct PopoverView: View {
    @Bindable var model: ThermaModel

    @AppStorage("ui.expandManual") private var expandManual = false
    @AppStorage("ui.expandSensors") private var expandSensors = false
    @AppStorage("ui.expandTriggers") private var expandTriggers = false
    @AppStorage("ui.expandHealth") private var expandHealth = false

    @State private var manualPercent: Double = 60
    @State private var timerMinutes: Int = 0
    @State private var newBundleID = ""

    private var canControlFans: Bool { model.canControlFans }

    private var manualExpandedBinding: Binding<Bool> {
        Binding(
            get: { expandManual || model.hasActiveOverride },
            set: { expandManual = $0 }
        )
    }

    private var manualSummary: String {
        if case .override(let o) = model.effectiveMode {
            return o.isMaxNow ? "Max" : "\(Int((o.fraction * 100).rounded()))%"
        }
        return "Off"
    }

    private var healthSummary: String {
        let s = model.snapshot
        var parts: [String] = []
        if let m = s.smart, m.smartReadable {
            parts.append("SSD \(m.percentageUsed)%")
        }
        if let c = s.battery?.cycleCount {
            parts.append("\(c) cyc")
        }
        return parts.isEmpty ? "n/a" : parts.joined(separator: " · ")
    }

    private var ssdTemp: Double? {
        model.snapshot.group(.ssd)?.maximum
            ?? model.snapshot.smart?.temperatureCelsius.map(Double.init)
    }

    var body: some View {
        let s = model.snapshot
        VStack(alignment: .leading, spacing: 10) {
            PopoverHeaderView(
                helperStatus: model.helperStatus,
                thermalState: s.thermalState
            )

            WarningBannerView(
                smcError: s.error,
                helperStatus: model.helperStatus,
                helperVersion: model.helperVersion,
                helperVersionMismatch: model.helperVersionMismatch,
                isHelperBusy: model.isHelperBusy,
                helperActionMessage: model.helperActionMessage,
                onInstallHelper: { model.runHelperAction(.install) }
            )

            if let update = model.availableUpdate,
               model.dismissedUpdateTag != update.tag || model.installPhase != nil
            {
                UpdateBannerView(
                    release: update,
                    canReplaceInPlace: model.canReplaceInPlace,
                    installPhase: model.installPhase,
                    installError: model.installError,
                    onInstall: { model.installAvailableUpdate() },
                    onOpenRelease: { url in NSWorkspace.shared.open(url) },
                    onDismiss: { model.dismissUpdateBanner() }
                )
            }

            ModeTilesView(
                effectiveMode: model.effectiveMode,
                helperUsable: canControlFans,
                onSelect: { model.select($0) }
            )

            ActiveStatusStripView(
                effectiveMode: model.effectiveMode,
                overrideExpiry: model.overrideExpiry,
                note: model.note,
                capabilityNotice: model.capabilityNotice,
                helperUsable: canControlFans,
                onCancelOverride: { model.cancelOverride() }
            )

            TelemetryCardView(
                fans: s.fans,
                cpuMax: s.cpuMax,
                gpuMax: s.group(.gpu)?.maximum,
                ssdMax: ssdTemp
            )

            VStack(spacing: 6) {
                CollapsibleCard(
                    title: "Manual Control",
                    icon: "slider.horizontal.3",
                    summary: manualSummary,
                    isExpanded: manualExpandedBinding
                ) {
                    ManualControlSection(
                        manualPercent: $manualPercent,
                        timerMinutes: $timerMinutes,
                        helperUsable: canControlFans,
                        hasActiveOverride: model.hasActiveOverride,
                        onApply: {
                            model.setManual(
                                percent: manualPercent,
                                minutes: timerMinutes == 0 ? nil : timerMinutes
                            )
                        },
                        onMax: {
                            model.maxNow(minutes: timerMinutes == 0 ? nil : timerMinutes)
                        },
                        onCancel: { model.cancelOverride() }
                    )
                }

                CollapsibleCard(
                    title: "All Sensors",
                    icon: "thermometer.medium",
                    summary: s.groups.isEmpty ? "—" : "\(s.groups.count) groups",
                    isExpanded: $expandSensors
                ) {
                    AllSensorsSection(groups: s.groups)
                }

                CollapsibleCard(
                    title: "App Triggers",
                    icon: "bolt.circle",
                    summary: model.triggerIDs.isEmpty ? "Off" : "\(model.triggerIDs.count) active",
                    isExpanded: $expandTriggers
                ) {
                    AppTriggersSection(
                        triggerIDs: model.triggerIDs,
                        newBundleID: $newBundleID,
                        runningApps: { model.runningApps() },
                        onAdd: { model.addTrigger($0) },
                        onRemove: { model.removeTrigger($0) }
                    )
                }

                CollapsibleCard(
                    title: "System Health",
                    icon: "heart.text.square",
                    summary: healthSummary,
                    isExpanded: $expandHealth
                ) {
                    SystemHealthSection(
                        smart: s.smart,
                        battery: s.battery,
                        helperStatus: model.helperStatus,
                        helperVersion: model.helperVersion,
                        isHelperBusy: model.isHelperBusy,
                        checkForUpdates: $model.checkForUpdates,
                        isCheckingUpdates: model.isCheckingUpdates,
                        updateCheckMessage: model.updateCheckMessage,
                        availableUpdate: model.availableUpdate,
                        isInstallingUpdate: model.installPhase != nil,
                        onCheckForUpdatesNow: { model.checkForUpdatesNow() },
                        onInstallUpdate: { model.installAvailableUpdate() },
                        onInstallHelper: { model.runHelperAction(.install) },
                        onUninstallHelper: { model.runHelperAction(.uninstall) }
                    )
                }
            }

            PopoverFooterView(
                launchAtLogin: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ),
                launchAtLoginError: model.launchAtLoginError,
                availableUpdate: model.availableUpdate,
                onOpenUpdate: { url in NSWorkspace.shared.open(url) },
                onQuit: {
                    model.stop()
                    NSApplication.shared.terminate(nil)
                }
            )
        }
        .padding(12)
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            model.start()
            model.refreshLaunchAtLogin()
            model.checkForUpdatesIfDue()
        }
    }
}

// MARK: - Card Styling & Collapsible Container

private struct ThermaCardModifier: ViewModifier {
    let padding: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary.opacity(0.07), lineWidth: 0.5)
            )
    }
}

private extension View {
    func thermaCard(padding: CGFloat = 10) -> some View {
        modifier(ThermaCardModifier(padding: padding))
    }
}

private struct CollapsibleCard<Content: View>: View {
    let title: String
    let icon: String
    let summary: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    Text(title)
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                    .opacity(0.5)
                    .padding(.vertical, 7)
                content()
            }
        }
        .thermaCard(padding: 9)
    }
}

// MARK: - Header & Warnings

private struct PopoverHeaderView: View {
    let helperStatus: HelperStatus
    let thermalState: String

    private var statusDotColor: Color {
        switch helperStatus {
        case .connected: .green
        case .notInstalled, .unreachable: .orange
        case .unknown: .secondary
        }
    }

    private var statusTooltip: String {
        switch helperStatus {
        case .connected: "Helper connected"
        case .notInstalled: "Helper not installed — click Install helper…"
        case .unreachable(let msg): "Helper unreachable (\(msg))"
        case .unknown: "Connecting to helper…"
        }
    }

    private var thermalForeground: AnyShapeStyle {
        switch thermalState.lowercased() {
        case "fair": AnyShapeStyle(.orange)
        case "serious", "critical": AnyShapeStyle(.red)
        default: AnyShapeStyle(.secondary)
        }
    }

    private var thermalBackground: AnyShapeStyle {
        switch thermalState.lowercased() {
        case "fair": AnyShapeStyle(.orange.opacity(0.14))
        case "serious", "critical": AnyShapeStyle(.red.opacity(0.16))
        default: AnyShapeStyle(.primary.opacity(0.06))
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "fan")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("Therma")
                .font(.headline)
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
                .help(statusTooltip)
            Spacer()
            Text(thermalState.capitalized)
                .font(.caption2.weight(.medium))
                .foregroundStyle(thermalForeground)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(thermalBackground, in: Capsule())
        }
    }
}

private struct WarningBannerView: View {
    let smcError: String?
    let helperStatus: HelperStatus
    let helperVersion: String?
    let helperVersionMismatch: Bool
    let isHelperBusy: Bool
    let helperActionMessage: String?
    let onInstallHelper: () -> Void

    private var warning: (text: String, isError: Bool, actionLabel: String?)? {
        if let e = smcError {
            return ("SMC unavailable: \(e)", true, nil)
        }
        switch helperStatus {
        case .notInstalled:
            return ("Helper not installed — click Install helper…", false, "Install helper…")
        case .unreachable(let msg):
            return ("Helper unreachable (\(msg))", false, "Reinstall helper…")
        case .connected:
            if helperVersionMismatch, let hv = helperVersion {
                return ("Helper v\(hv) differs from app v\(ThermaVersion.current)", false, "Reinstall helper…")
            }
            if let msg = helperActionMessage, !msg.isEmpty {
                return (msg, true, nil)
            }
            return nil
        case .unknown:
            if let msg = helperActionMessage, !msg.isEmpty {
                return (msg, true, nil)
            }
            return nil
        }
    }

    var body: some View {
        if let w = warning {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                    Text(w.text)
                        .font(.caption2)
                        .lineLimit(3)
                }
                if let actionLabel = w.actionLabel {
                    HStack(spacing: 6) {
                        Button(isHelperBusy ? "Working…" : actionLabel, action: onInstallHelper)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(isHelperBusy)
                        if let msg = helperActionMessage, !msg.isEmpty, w.text != msg {
                            Text(msg)
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(2)
                        }
                    }
                }
            }
            .foregroundStyle(w.isError ? .red : .orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((w.isError ? Color.red : Color.orange).opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder((w.isError ? Color.red : Color.orange).opacity(0.25), lineWidth: 0.5)
            )
        }
    }
}

private struct UpdateBannerView: View {
    let release: ReleaseInfo
    let canReplaceInPlace: Bool
    let installPhase: UpdateInstallPhase?
    let installError: String?
    let onInstall: () -> Void
    let onOpenRelease: (URL) -> Void
    let onDismiss: () -> Void

    private var phaseLabel: String {
        switch installPhase {
        case .downloading: "Downloading…"
        case .verifying: "Verifying SHA-256…"
        case .extracting: "Installing…"
        case nil: ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                Text("Therma \(release.tag) available")
                    .font(.caption.weight(.medium))
                Spacer(minLength: 4)
                if installPhase == nil {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss for this session")
                }
            }

            if installPhase != nil {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(phaseLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    Button(canReplaceInPlace ? "Update & Relaunch" : "Download…", action: onInstall)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    Button("Release Notes") {
                        onOpenRelease(release.pageURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if let err = installError, !err.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                    Button("Open Release…") {
                        onOpenRelease(release.pageURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 0.5)
        )
    }
}

// MARK: - Control Center Mode Tiles & Active Status Strip

private extension ProfileID {
    var shortLabel: String {
        switch self {
        case .auto: "System"
        case .smart: "Smart"
        case .performance: "Perf"
        case .silent: "Silent"
        }
    }

    var symbolName: String {
        switch self {
        case .auto: "laptopcomputer"
        case .smart: "gauge.with.dots.needle.50percent"
        case .performance: "flame.fill"
        case .silent: "moon.fill"
        }
    }

    var helpText: String {
        switch self {
        case .auto: "System default — hand fan control back to macOS (Apple's built-in curve)"
        case .smart: "Recommended — silent below 60 °C, ramps smoothly to max at 92 °C"
        case .performance: "Proactive cooling from 52 °C, max at 88 °C (heavy load or gaming)"
        case .silent: "Quiet cap (~20%) above 68 °C; safety override to 100% at 95 °C"
        }
    }

    var tileTint: Color {
        switch self {
        case .auto: .accentColor
        case .smart: .blue
        case .performance: .orange
        case .silent: .indigo
        }
    }
}

private struct ModeTilesView: View {
    let effectiveMode: EffectiveMode
    let helperUsable: Bool
    let onSelect: (ProfileID) -> Void

    private func isSelected(_ profile: ProfileID) -> Bool {
        if case .profile(let active, _) = effectiveMode {
            return active == profile
        }
        return false
    }

    private func isTriggered(_ profile: ProfileID) -> Bool {
        if case .profile(let active, .trigger) = effectiveMode {
            return active == profile
        }
        return false
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(ProfileID.allCases) { profile in
                ModeTileButton(
                    profile: profile,
                    isSelected: isSelected(profile),
                    isTriggered: isTriggered(profile),
                    helperUsable: helperUsable,
                    action: { onSelect(profile) }
                )
            }
        }
        .disabled(!helperUsable)
        .opacity(helperUsable ? 1 : 0.45)
    }
}

private struct ModeTileButton: View {
    let profile: ProfileID
    let isSelected: Bool
    let isTriggered: Bool
    let helperUsable: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var fillStyle: AnyShapeStyle {
        if isSelected {
            AnyShapeStyle(profile.tileTint.opacity(0.18))
        } else {
            AnyShapeStyle(.primary.opacity(isHovered && helperUsable ? 0.09 : 0.05))
        }
    }

    private var borderStyle: AnyShapeStyle {
        if isSelected {
            AnyShapeStyle(profile.tileTint.opacity(0.45))
        } else {
            AnyShapeStyle(.primary.opacity(0.07))
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: profile.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(
                        isSelected ? AnyShapeStyle(profile.tileTint) : AnyShapeStyle(.secondary)
                    )
                Text(profile.shortLabel)
                    .font(.caption2.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        isSelected ? AnyShapeStyle(profile.tileTint) : AnyShapeStyle(.primary)
                    )
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(fillStyle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(borderStyle, lineWidth: isSelected ? 1 : 0.5)
            )
            .overlay(alignment: .topTrailing) {
                if isTriggered {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(profile.tileTint)
                        .padding(4)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(profile.helpText)
    }
}

private struct ActiveStatusStripView: View {
    let effectiveMode: EffectiveMode
    let overrideExpiry: Date?
    let note: String?
    let capabilityNotice: String?
    let helperUsable: Bool
    let onCancelOverride: () -> Void

    private var visibleNote: String? {
        guard let n = note, !n.isEmpty else { return nil }
        if !helperUsable && n.localizedCaseInsensitiveContains("helper unreachable") {
            return nil
        }
        return n
    }

    private var statusInfo: (icon: String, text: String, tint: Color, canCancel: Bool)? {
        if let cap = capabilityNotice {
            return ("info.circle", cap, .secondary, false)
        }
        switch effectiveMode {
        case .override(let o):
            var text = o.isMaxNow ? "Manual Max" : "Manual \(Int((o.fraction * 100).rounded()))%"
            if let exp = overrideExpiry {
                text += " · until \(exp.formatted(date: .omitted, time: .shortened))"
            }
            return ("hand.raised.fill", text, .orange, true)
        case .profile(let id, .trigger):
            return ("bolt.fill", "\(id.shortLabel) · App trigger", .orange, false)
        case .profile:
            if let n = visibleNote {
                return ("info.circle.fill", n, .orange, false)
            }
            return nil
        }
    }

    var body: some View {
        if let info = statusInfo {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: info.icon)
                        .font(.caption2)
                        .foregroundStyle(info.tint)
                    Text(info.text)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if info.canCancel {
                        Button(action: onCancelOverride) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Cancel manual override")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(info.tint.opacity(0.11))
                )

                if info.canCancel, let n = visibleNote {
                    Text(n)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 4)
                }
            }
        }
    }
}

// MARK: - Compact Telemetry Card

private struct TelemetryCardView: View {
    let fans: [FanStatus]
    let cpuMax: Double?
    let gpuMax: Double?
    let ssdMax: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if fans.isEmpty {
                Text("No fans reported")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(fans) { fan in
                        FanRowView(fan: fan)
                    }
                }
            }

            Divider()
                .opacity(0.5)

            HStack(spacing: 6) {
                TempChipView(label: "CPU", value: cpuMax)
                TempChipView(label: "GPU", value: gpuMax)
                TempChipView(label: "SSD", value: ssdMax)
            }
        }
        .thermaCard()
    }
}

private struct FanRowView: View {
    let fan: FanStatus

    private var fraction: Double {
        ThermaFormat.fanFraction(actual: fan.actualRPM, min: fan.minRPM, max: fan.maxRPM)
    }

    private var tooltip: String {
        let base = "Min \(ThermaFormat.rpm(fan.minRPM)) · Max \(ThermaFormat.rpm(fan.maxRPM))"
        if let target = fan.targetRPM {
            return "\(base) · Target \(ThermaFormat.rpm(target)) RPM"
        }
        return "\(base) RPM"
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("Fan \(fan.index + 1)")
                    .font(.caption.weight(.medium))
                if fan.mode == .forced {
                    Text("forced")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(.orange.opacity(0.15), in: Capsule())
                }
            }
            .fixedSize()

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.primary.opacity(0.09))
                    Capsule()
                        .fill(fraction >= 0.85 ? Color.orange : Color.accentColor)
                        .frame(width: max(0, geo.size.width * fraction))
                        .animation(.snappy(duration: 0.25), value: fraction)
                }
            }
            .frame(height: 4)

            Text("\(Int(fan.actualRPM.rounded()).formatted(.number)) RPM")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 62, alignment: .trailing)
        }
        .help(tooltip)
    }
}

private struct TempChipView: View {
    let label: String
    let value: Double?

    private var tempStyle: AnyShapeStyle {
        guard let v = value else { return AnyShapeStyle(.secondary) }
        if v >= 92 { return AnyShapeStyle(.red) }
        if v >= 80 { return AnyShapeStyle(.orange) }
        return AnyShapeStyle(.primary)
    }

    var body: some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value.map(ThermaFormat.temp) ?? "—")
                .font(.callout.weight(.medium).monospacedDigit())
                .foregroundStyle(tempStyle)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Collapsible Sections

private struct ManualControlSection: View {
    @Binding var manualPercent: Double
    @Binding var timerMinutes: Int
    let helperUsable: Bool
    let hasActiveOverride: Bool
    let onApply: () -> Void
    let onMax: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Slider(value: $manualPercent, in: 0...100, step: 5)
                Text("\(Int(manualPercent))%")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .frame(width: 34, alignment: .trailing)
            }

            Picker("Timer", selection: $timerMinutes) {
                Text("∞").tag(0)
                Text("15m").tag(15)
                Text("30m").tag(30)
                Text("60m").tag(60)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)

            HStack(spacing: 6) {
                Button("Apply", action: onApply)
                    .buttonStyle(.borderedProminent)
                Button("Max", action: onMax)
                    .buttonStyle(.bordered)
                Spacer()
                if hasActiveOverride {
                    Button("Cancel", action: onCancel)
                        .buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
        }
        .disabled(!helperUsable)
        .opacity(helperUsable ? 1 : 0.5)
    }
}

private struct AllSensorsSection: View {
    let groups: [SensorGroup]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if groups.isEmpty {
                Text("No sensor readings")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(groups) { g in
                    HStack {
                        Text(g.group.rawValue)
                            .font(.caption)
                        Spacer()
                        Text("avg \(ThermaFormat.temp(g.average))  max \(ThermaFormat.temp(g.maximum))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct AppTriggersSection: View {
    let triggerIDs: [String]
    @Binding var newBundleID: String
    let runningApps: () -> [(name: String, bundleID: String)]
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    private func displayName(for bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return bundleID
        }
        let name = FileManager.default.displayName(atPath: url.path)
        return name.isEmpty ? bundleID : name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if triggerIDs.isEmpty {
                Text("Switches to Perf when selected apps run")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(triggerIDs, id: \.self) { id in
                    HStack(spacing: 6) {
                        Text(displayName(for: id))
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(id)
                        Spacer()
                        Button {
                            onRemove(id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(id)")
                    }
                }
            }

            HStack(spacing: 5) {
                TextField("Bundle ID", text: $newBundleID)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit {
                        onAdd(newBundleID)
                        newBundleID = ""
                    }
                Button {
                    onAdd(newBundleID)
                    newBundleID = ""
                } label: {
                    Image(systemName: "plus")
                }
                .controlSize(.small)
                .disabled(newBundleID.trimmingCharacters(in: .whitespaces).isEmpty)

                Menu("Running…") {
                    let apps = runningApps()
                    if apps.isEmpty {
                        Text("No other apps")
                    } else {
                        ForEach(apps, id: \.bundleID) { app in
                            Button(app.name) { onAdd(app.bundleID) }
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
    }
}

private struct SystemHealthSection: View {
    let smart: NVMeSMARTInfo?
    let battery: BatteryInfo?
    let helperStatus: HelperStatus
    let helperVersion: String?
    let isHelperBusy: Bool
    @Binding var checkForUpdates: Bool
    let isCheckingUpdates: Bool
    let updateCheckMessage: String?
    let availableUpdate: ReleaseInfo?
    let isInstallingUpdate: Bool
    let onCheckForUpdatesNow: () -> Void
    let onInstallUpdate: () -> Void
    let onInstallHelper: () -> Void
    let onUninstallHelper: () -> Void

    private var helperLabel: String {
        switch helperStatus {
        case .connected:
            return helperVersion.map { "v\($0)" } ?? "Connected"
        case .notInstalled:
            return "Not installed"
        case .unreachable:
            return "Unreachable"
        case .unknown:
            return "Checking…"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let m = smart, m.smartReadable {
                HealthRow(label: "SSD wear", value: "\(m.percentageUsed)% used")
                HealthRow(label: "SSD written", value: String(format: "%.1f TB", m.terabytesWritten))
                HealthRow(label: "SSD spare", value: "\(m.availableSparePercent)%")
                if let t = m.temperatureCelsius {
                    HealthRow(label: "SSD temp", value: "\(t)°")
                }
                HealthRow(label: "Power-on", value: "\(m.powerOnHours) h")
                HealthRow(label: "Media errors", value: "\(m.mediaErrors)")
            } else {
                HealthRow(label: "SSD SMART", value: "n/a")
            }

            if let b = battery {
                Divider().opacity(0.4).padding(.vertical, 2)
                if let h = b.healthPercent {
                    HealthRow(label: "Battery health", value: String(format: "%.0f%%", h))
                } else if let mc = b.maxCapacity {
                    HealthRow(label: "Battery capacity", value: "\(mc)%")
                }
                if let c = b.cycleCount {
                    HealthRow(label: "Battery cycles", value: "\(c)")
                }
                if let t = b.temperatureCelsius {
                    HealthRow(label: "Battery temp", value: String(format: "%.1f°", t))
                }
            }

            Divider().opacity(0.4).padding(.vertical, 2)
            HealthRow(label: "Therma", value: "v\(ThermaVersion.current)")
            HealthRow(label: "Helper", value: helperLabel)

            HStack(spacing: 6) {
                if helperStatus == .notInstalled {
                    Button(isHelperBusy ? "Installing…" : "Install helper…", action: onInstallHelper)
                        .buttonStyle(.bordered)
                } else {
                    Button(isHelperBusy ? "Working…" : "Reinstall helper…", action: onInstallHelper)
                        .buttonStyle(.bordered)
                    Button("Uninstall helper…", action: onUninstallHelper)
                        .buttonStyle(.bordered)
                }
                Spacer()
            }
            .controlSize(.mini)
            .disabled(isHelperBusy)
            .padding(.top, 2)

            HStack(spacing: 6) {
                Toggle("Check for updates", isOn: $checkForUpdates)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                Spacer(minLength: 4)
                Button(isCheckingUpdates ? "Checking…" : "Check now", action: onCheckForUpdatesNow)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isCheckingUpdates || isInstallingUpdate)
            }
            .padding(.top, 2)

            if updateCheckMessage != nil || availableUpdate != nil {
                HStack(spacing: 6) {
                    if let msg = updateCheckMessage {
                        Text(msg)
                            .font(.caption2)
                            .foregroundStyle(
                                availableUpdate != nil
                                    ? AnyShapeStyle(Color.accentColor)
                                    : AnyShapeStyle(.secondary)
                            )
                            .lineLimit(2)
                    } else if let rel = availableUpdate {
                        Text("\(rel.tag) available")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer(minLength: 4)
                    if availableUpdate != nil {
                        Button("Update…", action: onInstallUpdate)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(isInstallingUpdate)
                    }
                }
            }
        }
    }
}

private struct HealthRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .font(.caption)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Footer

private struct PopoverFooterView: View {
    @Binding var launchAtLogin: Bool
    let launchAtLoginError: String?
    let availableUpdate: ReleaseInfo?
    let onOpenUpdate: (URL) -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                Spacer()
                if let update = availableUpdate {
                    Button {
                        onOpenUpdate(update.pageURL)
                    } label: {
                        Text("Update v\(update.version.description)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Open release \(update.tag) on GitHub")
                }
                Button("Quit", action: onQuit)
                    .keyboardShortcut("q")
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
            if let e = launchAtLoginError {
                Text(e)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
    }
}
