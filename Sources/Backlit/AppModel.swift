import AppKit
import SwiftUI
import ServiceManagement
import Combine
import OSLog

/// Pure decision seam for mode-driven capture; the existing driver still owns
/// asynchronous starts, cancellation and all operating-system authorization.
enum MusicCapturePolicy {
    enum Action: Equatable { case start, stop, none }
    static func action(mode: GlowMode, enabled: Bool, eligible: Bool,
                       preview: Bool, failed: Bool, active: Bool) -> Action {
        guard !preview, mode == .music, enabled, eligible else { return active ? .stop : .none }
        return !failed && !active ? .start : .none
    }
}

@MainActor final class LightPresentation: ObservableObject {
    @Published var level = 0.0

    func percentValue(locale: Locale) -> String {
        LogoPercentage.format(level, locale: locale)
    }
}

@MainActor final class AppModel: ObservableObject {
    struct MusicCaptureObservation {
        let deviceAvailable: Bool
        let locked: Bool
        let lidClosed: Bool
    }
    let updater = AppUpdater()
    let demo: Bool
    let defaults: UserDefaults
    @Published var menuBarIconVisible = true {
        didSet {
            guard !isLoading, !appIconVisibilityChanging, menuBarIconVisible != oldValue else { return }
            applyAppIconVisibility()
        }
    }
    @Published var dockIconVisible = true {
        didSet {
            guard !isLoading, !appIconVisibilityChanging, dockIconVisible != oldValue else { return }
            applyAppIconVisibility()
        }
    }
    var onAppIconVisibilityChange: ((AppIconVisibility) -> AppIconVisibilityResult)?
    private var appIconVisibilityChanging = false
    private var appIconVisibilityFailure: String?
    func applyAppIconVisibility() {
        guard !isLoading, !appIconVisibilityChanging else { return }
        appIconVisibilityChanging = true
        defer { appIconVisibilityChanging = false }
        let requested = AppIconVisibility(dock: dockIconVisible, menuBar: menuBarIconVisible).normalized
        let result = onAppIconVisibilityChange?(requested) ?? AppIconVisibilityResult(visibility: requested)
        dockIconVisible = result.visibility.dock; menuBarIconVisible = result.visibility.menuBar
        // A total native failure must not save an inaccessible launch preference.
        if result.visibility.hasVisibleEntry {
            defaults.set(dockIconVisible, forKey: "dockIcon.visible")
            defaults.set(menuBarIconVisible, forKey: "menuBarIcon.visible")
        }
        if let failure = result.failure { notice = failure }
        else if notice == appIconVisibilityFailure { notice = nil }
        appIconVisibilityFailure = result.failure
    }
    let device: LogoDevice
    let audio = SystemAudio()
    let touch = TouchResponse()
    let typing = TypingInput()
    private let powerMonitor = PowerSourceMonitor()
    private var typingDown = false {
        willSet { if newValue != typingDown { objectWillChange.send() } }
    }
    private var typingStartPolicy = TypingStartPolicy()
    var typingDriver: TypingDriver?
    private var touchWanted = false
    @Published var typingStatus = "Typing response is off"
    @Published var typingAccessFeedback: String?
    @Published var typingAccessCheck: TypingPermissionCheck?
    @Published var typingEnabled = false {
        didSet { guard !isLoading else { return }; defaults.set(typingEnabled, forKey: "typing.enabled"); synchronizeTyping() }
    }
    @Published var musicAutomatic = true { didSet { guard !isLoading else { return }; musicResponse.reset(); save(); requestFrame() } }
    @Published var musicPreset: MusicResponsePreset = .balanced { didSet { guard !isLoading else { return }; musicResponse.reset(); save(); requestFrame() } }
    @Published var batteryOptions = BatteryResponseOptions() {
        didSet {
            guard !isLoading else { return }
            if let data = try? JSONEncoder().encode(batteryOptions) { defaults.set(data, forKey: "battery.response") }
            requestFrame()
        }
    }
    @Published var batteryAvailable = false
    @Published var chargeReady = false
    @Published var automationsEnabled = false {
        didSet {
            guard !isLoading else { return }
            defaults.set(automationsEnabled, forKey: "automation.enabled")
            AutomationRouter.shared.enabled = automationsEnabled && !demo
            requestFrame()
        }
    }
    private var activitySampler: any ActivitySampling
    private var lastActivitySample: TimeInterval?
    private var networkFade = NetworkFade()
    @Published private(set) var activityState = ActivityState.idle
    @Published var activityMetric: ActivityMetric = .cpu {
        didSet {
            guard !isLoading, activityMetric != oldValue else { return }
            defaults.set(activityMetric.rawValue, forKey: "activity.metric")
            resetActivity()
            requestFrame()
        }
    }
    @Published var activityScale: NetworkScale = .hundred {
        didSet {
            guard !isLoading, activityScale != oldValue else { return }
            defaults.set(activityScale.rawValue, forKey: "activity.networkScaleMbps")
            guard mode == .activity, activityMetric == .network else { return }
            // A scale change should not throw away a valid interval or flash the logo off.
            if case .reading(let reading) = activityState {
                activityState = .reading(ActivityReading(
                    utilization: Effects.clamp((reading.downloadMbps + reading.uploadMbps) / Double(activityScale.rawValue)),
                    downloadMbps: reading.downloadMbps, uploadMbps: reading.uploadMbps))
            }
            requestFrame()
        }
    }
    private var batteryResponse = BatteryResponse()
    private var musicResponse = MusicResponse()
    let touchSources: [TouchSource]
    var touchAvailable:Bool {!touchSources.isEmpty || typingEnabled}
    @Published var touchSource:TouchSource = .screen {didSet {
        guard !isLoading else{return};defaults.set(touchSource.rawValue,forKey:"touch.source")
        synchronizeTouch(forceRestart: true)
    }}
    @Published var touchClickBlink = false {didSet {if !isLoading {defaults.set(touchClickBlink,forKey:"touch.clickBlink")}}}
    private var touchBlinking = false
    private var blinkGeneration = 0
    @Published var touchDown = false
    @Published var touchStatus = "Waiting for touch"
    var availableModes:[GlowMode] {GlowMode.allCases.filter{$0 != .touch || touchAvailable}}
    // Presentation can retain a selected unavailable input mode without admitting
    // it through external control or silently switching to an illuminated mode.
    var presentedModes: [GlowMode] { GlowMode.allCases.filter { availableModes.contains($0) || $0 == mode } }
    var unavailableTouchMessage: String? {
        mode == .touch && !touchAvailable ? "No trackpad input is available. Enable typing response or choose another behavior." : nil
    }
    let bridge = HomeBridge()
    @Published var mode: GlowMode = .battery { didSet { guard !isLoading else{return}; lastSourceSample = -Double.infinity; if mode == .battery {lastBatterySample = -Double.infinity}; save(); if mode != .music { stopAudio() } else if oldValue != .music { clearAudioFailure() }
        if mode != oldValue {
            if mode == .activity || oldValue == .activity { logoObservation.requirePostApplySample() }
            resetActivity()
        }
        synchronizeTouch()
        batteryResponse.reset(); musicResponse.reset(); synchronizeTyping(); configureTimer(); requestFrame() } }
    @Published var enabled = true { didSet {
        guard !isLoading else{return}
        if enabled != oldValue { logoObservation.requirePostApplySample(); resetActivity() }
        let withdrawsRecovery = !enabled && (automaticStartupPending || pendingLifecycleRecovery?.sessionToken != nil || terminalRecovery != nil)
        if !enabled { cancelTerminalRecovery() }
        let withdrawsAcquisition = !enabled && (startupLogoProbe != nil || freshAdmission != nil)
        if !enabled { freshAdmission = nil; startupLogoProbe = nil; cancelPendingAutomaticRecovery(); repairResumeAllowed = false; invalidateLightReadyNotice() }
        if withdrawsRecovery {
            pendingLifecycleRecovery = nil; reconnecting = false
            savedLidRecoveryAllowed = false; controlWanted = false
        }
        defaults.set(enabled,forKey:"enabled")
        if withdrawsAcquisition { controlWanted = false }
        if !withdrawsRecovery && !withdrawsAcquisition && !ambientChangeInProgress {
            if canReconnectLight { controlWanted = true }
            else if enabled, !oldValue, !controlWanted, retryableStartupService, !needsLightRecovery {
                startupLogoProbe = StartupLogoProbe(at: startupProbeClock())
            }
        }
        synchronizeTouch()
        if !enabled && (audioRunning || audioStarting) {stopAudio()}
        synchronizeTyping(); requestFrame(); configureTimer()
    } }
    @Published var brightness = 0.68 { didSet { save(); requestFrame() } }
    @Published var period = 6.0 { didSet { save(); requestFrame() } }
    @Published var intensity = 1.0 { didSet { save(); requestFrame() } }
    var musicIntensityPosition: Double {
        get { MusicIntensity.position(for: intensity) }
        set { intensity = MusicIntensity.multiplier(at: newValue) }
    }
    @Published var strobe = false { didSet { save(); requestFrame() } }
    @Published var controlWanted = false
    @Published var controlling = false
    let presentation = LightPresentation()
    private(set) var output = 0.0
    @Published var battery = 0.0
    @Published var activelyCharging = false
    @Published var charging = false
    var batteryIsPulsing: Bool { batteryAvailable && charging && activelyCharging && battery < 1 && batteryOptions.chargingStyle == .breathe && BatteryResponseOptions.bound(batteryOptions.pulseMinimum, 0...1, fallback: 0) < 1 }
    var batteryPowerLabel: String {
        guard batteryAvailable else { return "Battery state unavailable" }
        if !charging { return "On battery" }
        if battery >= 1 { return "Fully charged" }
        return activelyCharging ? "Charging" : "Plugged in · Not charging"
    }
    func updateBattery(_ snapshot: RuntimeServices.BatterySnapshot?) {
        let level = snapshot?.level ?? 0, external = snapshot?.externalPower ?? false
        let active = snapshot?.activelyCharging ?? false, available = snapshot != nil
        if battery != level { battery = level }
        if charging != external { charging = external }
        if activelyCharging != active { activelyCharging = active }
        if batteryAvailable != available { batteryAvailable = available }
    }
    @Published var agents: [AgentEvent] = []
    @Published var agentMetadataLimited = false
    var agentSessionStatus: AgentSessionStatus { .init(events: agents, incomplete: agentMetadataLimited) }
    var agentMetadataWarning: String? { agentSessionStatus.warning }
    @Published var audioRunning = false
    @Published var audioPermissionHelp = false
    @Published private(set) var audioCaptureError: String?
    @Published var audioStarting = false
    @Published private(set) var audioStopping = false
    @Published var keepClosed = false
    @Published private(set) var lidRequested = false
    @Published private(set) var lidPreferenceStatus = "Off"
    private let lidIntentController: LidIntentController
    private let lidIntentEnvironment: LidIntentEnvironment?
    private var lastLidIntentCheck = -Double.infinity
    @Published private var lastHardwareResult: FadeApplyResult?
    private func setHardwareResult(_ result: FadeApplyResult?) {
        guard lastHardwareResult != result else { return }
        if result != .applied { logoObservation.requirePostApplySample() }
        lastHardwareResult = result
    }
    private var lidOffPending = false
    @Published private(set) var lidSessionDuration = LidSessionDuration() {
        didSet {
            guard !isLoading, let data = try? JSONEncoder().encode(lidSessionDuration) else { return }
            defaults.set(data, forKey: LidSessionDuration.preferenceKey)
        }
    }
    var canEditLidDuration: Bool { !lidRequested && watcher == nil && !lidStopPending && !lidStopper.hasOutstandingFilesystemWork }
    @Published var ambientUnlocked = false
    @Published var bridgeEnabled = false
    @Published var bridgeLAN = false
    @Published var bridgeStatus = "Not connected"
    @Published private(set) var mcpAccess: MCPAccess = .off
    private let bridgeStartup = BridgeStartupResume()
    @Published private var pendingHomeAssistantResume = false
    var bridgeRequested: Bool { bridgeEnabled || pendingHomeAssistantResume }
    private var agentRateLimit = ExternalControlRateLimit()
    private let externalControlObservation: (() -> ExternalControlContext)?
    @Published var language = "system" {
        didSet { save(); if language != oldValue { onLanguageChange?() } }
    }
    /// Capture/preview override never changes the persisted language preference.
    @Published var languageOverride: AppLanguage? {
        didSet { if languageOverride != oldValue { onLanguageChange?() } }
    }
    @Published private(set) var systemPreferredLanguages: [String] = []
    private let preferredLanguagesProvider: () -> [String]
    /// Region and number conventions are independent of the interface language.
    @Published private(set) var formattingLocale: Locale = .autoupdatingCurrent
    private let formattingLocaleProvider: () -> Locale
    func formattedInteger(_ value: Int) -> String {
        value.formatted(.number.locale(formattingLocale))
    }
    func formattedDecimal(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)).locale(formattingLocale))
    }
    func formattedLogoPercent(_ value: Double) -> String {
        LogoPercentage.format(value, locale: formattingLocale, includeSign: true)
    }
    func formattedPercent(_ value: Double) -> String {
        (Double(Effects.percent(value)) / 100).formatted(.percent.precision(.fractionLength(0)).locale(formattingLocale))
    }
    var onLanguageChange: (() -> Void)?
    var resolvedLanguage: AppLanguage {
        languageOverride ?? AppLanguage.resolve(preference: language, preferredLanguages: systemPreferredLanguages)
    }
    func refreshPreferredLanguages() {
        let prior = resolvedLanguage
        systemPreferredLanguages = preferredLanguagesProvider()
        formattingLocale = formattingLocaleProvider()
        if prior != resolvedLanguage { onLanguageChange?() }
    }
    @Published var appearance = "system" { didSet { save() } }
    @Published var error: String? {
        didSet { localizedErrorMessage = nil; localizedFailureGroup = nil }
    }
    private var localizedErrorMessage: AppDisplayError?
    private var localizedFailureGroup: DisplayFailureGroup?
    var localizedError: String {
        localizedFailureGroup?.render(language: resolvedLanguage) ?? localizedErrorMessage?.render(language: resolvedLanguage) ?? l(error ?? "")
    }
    func presentError(_ message: AppDisplayError) {
        // Keep diagnostics/protocol-facing state stable; render the typed message only
        // at the presentation boundary so changing language also updates an open alert.
        error = message.render(language: .english)
        localizedErrorMessage = message
    }
    func presentFailure(_ failure: Error) {
        error = failure.localizedDescription
        localizedFailureGroup = failure as? DisplayFailureGroup
    }
    @Published private(set) var hardwareFailure: String?
    @Published private var storedNotice: String?
    var notice: String? {
        get { storedNotice == Self.lightReadyNotice && !lightReady ? nil : storedNotice }
        set { storedNotice = newValue }
    }
    private static let lightReadyNotice = "Your light is ready."
    /// Ownership and cleanup completion alone do not establish output readiness.
    var lightReady: Bool { enabled && hardwareFrameConfirmed }
    /// Ownership holds the restore journal; it is not a successful output frame.
    var hardwareFrameConfirmed: Bool {
        (!demo || hardwareApply != nil) && controlWanted && controlling &&
            lastHardwareResult == .applied && hardwareFailure == nil && pausedReason == nil &&
            lifecycleAllowsFrames && !systemSleeping && !cachedLocked && consoleActive &&
            (!screenSleeping || (cachedLid && keepClosed)) && !automaticRecoveryPending &&
            !reconnecting && !lidStopPending && !lidStopper.hasOutstandingFilesystemWork &&
            lidIntentController.intent?.blocked != true && lidIntentController.intent?.savedPause == nil
    }
    func announceLightReadiness() {
        if lightReady { notice = Self.lightReadyNotice }
        else { invalidateLightReadyNotice() }
    }
    private func invalidateLightReadyNotice() {
        if storedNotice == Self.lightReadyNotice { storedNotice = nil }
    }
    @Published var pausedReason: String?
    @Published private(set) var logoShortcuts: [LogoShortcutAction:LogoShortcut] = [:]
    @Published var shortcutIssues: [LogoShortcutAction:String] = [:]
    @Published private(set) var recordingShortcut = false
    var shortcutLabel: String { logoShortcuts[.toggle]?.label ?? "Off" }
    var onShortcutChange: ((LogoShortcutAction,LogoShortcut?)->String?)?
    var onShortcutRecordingChange: ((Bool)->Void)?
    let shiftBrightnessKeys = ShiftBrightnessKeys()
    var shiftBrightnessDriver: ShiftBrightnessDriver?
    @Published private(set) var shiftBrightnessEnabled = false
    @Published private(set) var shiftBrightnessStatus = "Hardware brightness keys use macOS."
    @Published var selectedPage = "light"
    var openWindow: (() -> Void)?
    var onIconChange: (() -> Void)?
    var onControlCenterRefresh: ((Bool) -> Void)?
    private var lastPresentedLogoConnection = false
    var isPreviewVisible:(()->Bool)?
    var visualUpdatesAllowed: Bool {
        VisualUpdatePolicy.allows(locked: cachedLocked, screenSleeping: screenSleeping,
                                  systemSleeping: systemSleeping, consoleActive: consoleActive)
    }
    private var isLoading = true
    private var timer: Timer?
    private var terminationApproved = false
    private let quitRunLoop = QuitRunLoop()
    private var isStopping = false
    private(set) var hardwareRecoveryInProgress = false
    private(set) var hardwareApplyInProgress = false
    var hardwareOperationInProgress: Bool { hardwareRecoveryInProgress || hardwareApplyInProgress || ambientAuthorizationInProgress }
    private(set) var lidCleanupInProgress = false
    var lifecycleAllowsFrames: Bool { !isStopping && !hardwareOperationInProgress && !savedLidCheckInProgress && !lidCleanupInProgress && !lidStopFailed && !recoveryBlocksAdmission && !ownedLidAwaitingCleanup }
    private let hardwareRestore: (() throws -> Void)?
    private let hardwareApply: ((Double, Bool) throws -> FadeApplyResult)?
    private let recoveryEnvironment: LightRecoveryEnvironment?
    private var restorationUnconfirmed = false
    private var repairResumeAllowed = false
    private var logoNeedsRecovery: Bool { recoveryEnvironment?.logoNeedsRecovery() ?? (!demo && device.needsRecovery) }
    private var lidNeedsRecovery: Bool {
        recoveryEnvironment?.lidNeedsRecovery() ?? (!demo && LidWatcherStopper.journalNeedsRecovery(AgentBridge.directory.appendingPathComponent("lid-recovery.json")))
    }
    var unownedLidRecoveryRequired: Bool {
        LightRecoveryAdmission.unownedLidNeedsRepair(journalNeedsRecovery: lidNeedsRecovery, hasOwnedWatcher: watcher != nil)
    }
    private var ownedLidAwaitingCleanup: Bool { watcher != nil && watcher?.isRunning == false }
    private var recoveryBlocksAdmission: Bool { unownedLidRecoveryRequired || restorationUnconfirmed }
    var needsLightRecovery: Bool { logoNeedsRecovery || recoveryBlocksAdmission || lidStopFailed || hardwareFailure != nil }
    private var recoveryHardwareAvailable: Bool { recoveryEnvironment?.hardwareAvailable() ?? (!demo && device.available) }
    private var canReconnectHardware: Bool {
        recoveryHardwareAvailable && !logoNeedsRecovery && !recoveryBlocksAdmission && !ownedLidAwaitingCleanup &&
            !lidStopPending && !lidCleanupInProgress && !lidStopFailed && !lidStopper.hasOutstandingFilesystemWork
    }
    private var canReconnectLight: Bool { canReconnectHardware && !savedLidPauseNeedsReview }
    private let automaticRecoveryStartupEnvironment: AutomaticRecoveryStartupEnvironment?
    private var automaticStartupChecked = false
    @Published private(set) var automaticStartupPending = false
    private var automaticStartupInProgress = false
    private let ambientAuthorization: ((Bool) throws -> Void)?
    private let ambientReconnect: (() throws -> Void)?
    private var ambientChangeInProgress = false
    private var ambientAuthorizationInProgress = false
    private var ambientResumeAllowed = false
    private let lidPauseRecoveryEnvironment: LidPauseRecoveryEnvironment?
    private var savedLidRecoveryAllowed = true
    private var savedLidCheckInProgress = false
    private var controlOffPending = false
    private let recoveryLogger = Logger(subsystem: "local.backlit", category: "recovery")
    @Published private(set) var reconnecting = false
    private struct PendingLifecycleRecovery {
        var attempts = 0
        var retryAt: Double
        let message: String
        var sessionToken: UUID? = nil
        var intentID: UUID? = nil
    }
    private var pendingLifecycleRecovery: PendingLifecycleRecovery?
    var recoveryClock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    private var terminalRecovery: TerminalRecovery?
    private var freshAdmission: StartupLogoProbe?
    var automaticRecoveryPending: Bool { pendingLifecycleRecovery != nil || terminalRecovery != nil }
    private let readDisplayPause: () -> Bool?
    private let readLowPowerMode: () -> Bool
    private var nativeDisplayPaused = false
    private var lifecycleInterrupted: Bool { systemSleeping || screenSleeping || nativeDisplayPaused || cachedLocked || !consoleActive }
    private var tickCount = 0
    private var lastSourceSample = -Double.infinity
    private var lastBatterySample = -Double.infinity
    private var lastAgentPrune = -Double.infinity
    private var lastPreviewSample = -Double.infinity
    private var lastPreviewMode: GlowMode?
    private var timerInterval = 0.0
    private var framePending = false
    private var competingController: String?
    private var logoObservation = LogoIndicatorObservation()
    private let startupLogoProbeForTests: (() -> Bool)?
    private let startupProbeClock: () -> Double
    private let readLogoEnabled: () -> Bool?
    @Published private var startupLogoProbe: StartupLogoProbe?
    private var retryableStartupService: Bool { startupLogoProbeForTests != nil || (!demo && device.launchServiceMayBecomeReadable) }
    var logoConnectionConfirmed: Bool { hardwareFrameConfirmed && logoObservation.confirmedEnabled != nil }
    var logoStatus: LogoStatus {
        let hardwareEnabled = controlWanted ? logoObservation.confirmedEnabled : logoObservation.enabled
        return LogoStatus(requested: output, hardwareEnabled: hardwareEnabled,
                          controlling: logoConnectionConfirmed, lidClosed: cachedLid, preview: demo && hardwareApply == nil,
                          paused: controlWanted && controlling && hardwareFailure == nil && lastHardwareResult == .paused,
                          locale: formattingLocale)
    }
    private var cachedLid = false
    private var cachedLocked = false
    private var cachedAway = false
    private var audioConsent = false
    private var musicHardwareReady = false
    private let musicCaptureObservation: (() -> MusicCaptureObservation)?
    private lazy var audioSession = AudioSessionDriver(
        start: { [audio = self.audio] in try await audio.start() },
        stop: { [audio = self.audio] in await audio.stop() },
        eligible: { [weak self] in
            guard let self else { return false }
            return !self.demo && self.musicCaptureAllowed
        },
        changed: { [weak self] state in
            guard let self else { return }
            self.audioStarting = state == .starting
            self.audioRunning = state == .running
            self.audioStopping = state == .stopping
            if state == .running { self.audioConsent = true }
            self.requestFrame()
        },
        failed: { [weak self] error in
            guard let self else { return }
            self.audioConsent = false
            self.audioPermissionHelp = true
            self.audioCaptureError = SystemAudio.friendly(error).localizedDescription
            self.error = self.audioCaptureError
            self.requestFrame()
        })
    private var screenSleeping = false
    private var systemSleeping = false
    private var consoleActive = true
    private var watcher: (any LidWatcherProcess)?
    private let lidStopper: LidWatcherStopper
    @Published private(set) var lidStopPending = false
    var onLidStopCompleted: ((Bool) -> Void)?
    private var lidStopFailed = false
    private var lease: URL?
    private var observers: [NSObjectProtocol] = []
    private let epoch = ProcessInfo.processInfo.systemUptime
    var id: String { defaults.string(forKey:"installation.id")! }
    var agentState: AgentState { AgentBridge.aggregate(agents) }
    func applyAgentScan(_ scan: AgentEventScan) {
        let next = scan.events.sorted { $0.time < $1.time }
        if agents != next { agents = next }
        if agentMetadataLimited != scan.limited { agentMetadataLimited = scan.limited }
    }
    var isChinese: Bool { resolvedLanguage == .chineseTraditional }
    var savedLidPauseNeedsReview: Bool {
        lidIntentController.intent?.savedPause.map { $0.needsQualifiedHandback || !$0.canRetry } == true
    }
    var savedLidRecoveryUnconfirmed: Bool { lidIntentController.intent?.savedPause?.needsQualifiedHandback == true }
    func t(_ english: String, _ chinese: String) -> String {
        Localization.text(english, language: resolvedLanguage, traditionalChinese: chinese)
    }
    func l(_ english: String) -> String { Localization.text(english, language: resolvedLanguage) }
    func lf(_ template: String, arguments: [String:String]) -> String {
        Localization.format(l(template), arguments: arguments)
    }
    var status: String {
        if automaticStartupPending || terminalRecovery != nil { return "Verifying previous light cleanup before reconnecting" }
        if restorationUnconfirmed && hardwareFailure != nil && !unownedLidRecoveryRequired {
            return "Restore your light to continue"
        }
        if recoveryBlocksAdmission { return "Restore your light to finish the previous lid session" }
        if ownedLidAwaitingCleanup { return "Waiting for closed-lid cleanup" }
        if automaticRecoveryPending || reconnecting { return lifecycleInterrupted ? "Waiting to reconnect after wake" : "Reconnecting to your MacBook" }
        if let hardwareFailure { return "Logo control unavailable: \(hardwareFailure)" }
        if let pausedReason { return pausedReason }
        // Explain a saved safety pause without turning it into a runtime pause
        // or hiding a current pause or the user's explicit Off choice.
        if (!demo || hardwareApply != nil), enabled, let pause = lidIntentController.intent?.savedPause {
            if pause.needsQualifiedHandback { return pause.status }
            return cachedLid ? "Closed-lid lighting paused after an error" : pause.status
        }
        if demo && hardwareApply == nil { return "Preview · logo unchanged" }
        if startupLogoProbe != nil || freshAdmission != nil { return "Connecting to your MacBook" }
        if !recoveryHardwareAvailable { return "Preview · compatible logo not found" }
        if !controlWanted && needsLightRecovery { return "Restore your light to continue" }
        if !enabled { return "Logo off" }
        guard controlling else { return "Connecting to your MacBook" }
        switch lastHardwareResult {
        case .waiting: return "Waiting for light output"
        case .paused: return "Light output paused"
        case nil: return "Connecting to your MacBook"
        case .applied: break
        }
        // Zero is intentional during a baseline or a failed sample. Explain
        // that dark output without implying the user switched the logo off.
        if mode == .activity, output == 0, activityState == .measuring || activityState == .unavailable {
            return activityState.status
        }
        if let label = logoStatus.statusLabel { return label }
        switch mode {
        case .steady:return "Glowing"
        case .breathe:return "Breathing"
        case .battery:
            if !batteryAvailable { return "Battery state unavailable" }
            if batteryResponse.completionActive { return "Charge-ready signal" }
            if batteryIsPulsing { return "Pulsing while charging" }
            if charging && batteryOptions.chargingStyle != .level { return "Steady while plugged in" }
            return "Following your battery"
        case .activity: return activityState.status
        case .music:return audioRunning ? "Moving with your music" : "Ready for your music"
        case .agents:return "Watching your agents"
        case .touch:if let message = unavailableTouchMessage { return message }; return touchDown || typingDown ? "Input active · light on" : typingEnabled ? "Ready for trackpad or typing" : "Ready for \(touchSource.title.lowercased()) touch"
        case .typing:return typingDown ? "Typing active · light on" : typingStatus
        }
    }
    var colorScheme: ColorScheme? { appearance == "dark" ? .dark : appearance == "light" ? .light : nil }

    init(demo: Bool = false, defaults: UserDefaults? = nil, lidStopper: LidWatcherStopper? = nil,
         musicCaptureObservation: (() -> MusicCaptureObservation)? = nil,
         preferredLanguages: @escaping () -> [String] = { AppLanguage.systemPreferredLanguages },
         formattingLocale: @escaping () -> Locale = { .autoupdatingCurrent },
         hardwareRestore: (() throws -> Void)? = nil, lidIntentEnvironment: LidIntentEnvironment? = nil,
         hardwareApply: ((Double, Bool) throws -> FadeApplyResult)? = nil,
         lidPauseRecoveryEnvironment: LidPauseRecoveryEnvironment? = nil,
         ambientAuthorization: ((Bool) throws -> Void)? = nil,
         ambientReconnect: (() throws -> Void)? = nil,
         automaticRecoveryStartupEnvironment: AutomaticRecoveryStartupEnvironment? = nil,
         externalControlObservation: (() -> ExternalControlContext)? = nil,
         recoveryEnvironment: LightRecoveryEnvironment? = nil, touchSources injectedTouchSources: [TouchSource]? = nil,
         startupLogoProbeForTests: (() -> Bool)? = nil, startupProbeClock: (() -> Double)? = nil,
         readLogoEnabledForTests: (() -> Bool?)? = nil, displayPauseForTests: (() -> Bool?)? = nil,
         lowPowerForTests: (() -> Bool)? = nil,
         activitySampler: any ActivitySampling = SystemActivitySampler()) {
        self.activitySampler = activitySampler
        self.readLowPowerMode = (demo ? lowPowerForTests : nil) ?? { ProcessInfo.processInfo.isLowPowerModeEnabled }
        self.readDisplayPause = demo ? (displayPauseForTests ?? { false }) : {
            guard let state = FadeSafetySnapshot.read(lid: false, sleepCycle: nil) else { return nil }
            return state.locked || state.sleeping
        }
        self.startupLogoProbeForTests = demo ? startupLogoProbeForTests : nil
        self.startupProbeClock = (demo ? startupProbeClock : nil) ?? { ProcessInfo.processInfo.systemUptime }
        self.readLogoEnabled = demo ? (readLogoEnabledForTests ?? { nil }) : LogoDevice.enabledState
        self.formattingLocaleProvider = formattingLocale
        self.formattingLocale = formattingLocale()
        self.preferredLanguagesProvider = preferredLanguages
        self.systemPreferredLanguages = preferredLanguages()
        self.touchSources = injectedTouchSources ?? TouchResponse.sources
        self.externalControlObservation = externalControlObservation
        self.recoveryEnvironment = demo ? recoveryEnvironment : nil
        self.hardwareRestore = hardwareRestore
        self.hardwareApply = hardwareApply
        self.ambientAuthorization = ambientAuthorization
        self.ambientReconnect = ambientReconnect
        self.automaticRecoveryStartupEnvironment = automaticRecoveryStartupEnvironment
        self.lidPauseRecoveryEnvironment = lidPauseRecoveryEnvironment
        self.lidIntentEnvironment = lidIntentEnvironment
        self.musicCaptureObservation = musicCaptureObservation
        self.lidStopper = lidStopper ?? LidWatcherStopper()
        self.demo = demo
        self.defaults = defaults ?? (demo ? UserDefaults(suiteName:(Bundle.main.bundleIdentifier ?? "local.backlit") + ".preview")! : .standard)
        LidSessionIntent.migrateStoredDuration(self.defaults)
        lidIntentController = LidIntentController(defaults: self.defaults)
        let requested = lidIntentController.intent != nil
        lidRequested = requested
        lidPreferenceStatus = lidIntentController.intent?.savedPause?.status ??
            (requested ? "Remembered. Waiting for your Mac and light to be ready." : "Off")
        let appIcons = AppIconVisibility.load(self.defaults)
        menuBarIconVisible = appIcons.menuBar; dockIconVisible = appIcons.dock
        if !appIcons.menuBar { self.defaults.set(true, forKey: "dockIcon.visible") }
        if let data = self.defaults.data(forKey: LidSessionDuration.preferenceKey),
           let duration = try? JSONDecoder().decode(LidSessionDuration.self, from: data) {
            lidSessionDuration = duration
            // Persist the normalized cap without changing unrelated settings.
            if let normalized = try? JSONEncoder().encode(duration) { self.defaults.set(normalized, forKey: LidSessionDuration.preferenceKey) }
        }
        device = LogoDevice(directory:AgentBridge.directory, defaults: self.defaults)
        if let raw = self.defaults.string(forKey: "mode") {
            if raw == "signals" {
                mode = .battery
                self.defaults.set(GlowMode.battery.rawValue, forKey: "mode")
            } else if let mode = GlowMode(rawValue: raw) { self.mode = mode }
        }
        if let raw = self.defaults.string(forKey: "activity.metric"), let metric = ActivityMetric(rawValue: raw) {
            activityMetric = metric
        }
        activityScale = NetworkScale.load(self.defaults.object(forKey: "activity.networkScaleMbps"))
        let savedEffect = EffectPreferenceValues(brightness: self.defaults.object(forKey: "brightness"),
            period: self.defaults.object(forKey: "period"), intensity: self.defaults.object(forKey: "intensity"))
        brightness = savedEffect.brightness
        period = savedEffect.period
        intensity = savedEffect.intensity
        if let raw=self.defaults.string(forKey:"touch.source"),let source=TouchSource(rawValue:raw),touchSources.contains(source) {touchSource=source}
        else {touchSource=touchSources.first ?? .screen}
        touchClickBlink = self.defaults.bool(forKey:"touch.clickBlink")
        strobe = self.defaults.bool(forKey:"strobe")
        typingEnabled = self.defaults.bool(forKey: "typing.enabled")
        automationsEnabled = self.defaults.bool(forKey: "automation.enabled")
        mcpAccess = MCPAccess(rawValue:self.defaults.string(forKey:"mcp.access") ?? "off") ?? .off
        if self.defaults.object(forKey: "music.automatic") != nil { musicAutomatic = self.defaults.bool(forKey: "music.automatic") }
        if let raw = self.defaults.string(forKey: "music.preset"), let preset = MusicResponsePreset(rawValue: raw) { musicPreset = preset }
        if let data = self.defaults.data(forKey: "battery.response"), let options = try? JSONDecoder().decode(BatteryResponseOptions.self, from: data) { batteryOptions = options }
        if self.defaults.object(forKey:"enabled") != nil { enabled = self.defaults.bool(forKey:"enabled") }
        language = self.defaults.string(forKey:"language") ?? "system"
        appearance = self.defaults.string(forKey:"appearance") ?? "system"
        logoShortcuts = LogoShortcutPreferences.load(self.defaults)
        if self.defaults.string(forKey:"installation.id") == nil { self.defaults.set(UUID().uuidString,forKey:"installation.id") }
        ambientUnlocked = self.defaults.bool(forKey:"ambientUnlocked")
        touch.onChange = { [weak self] down,count in
            guard let self else{return}
            self.touchDown=down
            self.touchStatus=self.touch.eventCount == 0 ? "Waiting for \(self.touchSource.title.lowercased()) touch" : (down ? "Touch detected · hold to keep lit" : "Touch released · light off")
            if self.mode == .touch {self.cachedLocked=RuntimeServices.locked;self.requestFrame()}
        }
        touch.onClick = { [weak self] in
            guard let self,self.mode == .touch,self.enabled,self.touchClickBlink,self.touchDown,self.touchSource != .screen else{return}
            self.blinkGeneration += 1;let generation=self.blinkGeneration
            self.touchBlinking=true;self.tick()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.09) { [weak self] in
                guard let self,self.blinkGeneration == generation else{return}
                self.touchBlinking=false;self.tick()
            }
        }
        typing.onActivity = { [weak self] active in
            guard let self else { return }
            if active && RuntimeServices.locked {
                self.cachedLocked = true
                self.typing.stop()
                self.typingStartPolicy = TypingStartPolicy()
                return
            }
            self.typingDown = active
            self.requestFrame()
        }
        typing.onStatus = { [weak self] status in self?.typingStatus = status }
        audio.onFailure = { [weak self] text, token in Task { @MainActor in
            guard let self, self.audioRunning, self.audio.acceptsFailure(token) else { return }
            self.audioConsent = false
            self.audioSession.requestStop()
            self.audioRunning = false; self.audioPermissionHelp = true
            self.audioCaptureError = text; self.error = text; self.requestFrame()
        } }
        bridge.state = { [weak self] in self?.apiState() ?? [:] }
        bridge.command = { [weak self] command in
            guard let self, self.bridgeEnabled else { throw ExternalControlError(.accessDisabled, "Enable Home Assistant in Connections first.") }
            try self.performExternal(command)
        }
        bridge.agentState = { [weak self] in
            guard let self else { throw ExternalControlError(.unavailable, "Backlit is not ready.") }
            return self.agentLightState()
        }
        bridge.agentCommand = { [weak self] command in
            guard let self, self.mcpAccess == .control else { throw ExternalControlError(.accessDisabled, "Allow light changes in Backlit Connections first.") }
            try self.performExternal(command, agent: true)
        }
        bridge.onStatus = { [weak self] text in self?.bridgeStatus = text }
        shiftBrightnessKeys.onAction = { [weak self] action in self?.performLogoShortcut(action) }
        shiftBrightnessKeys.onFailure = { [weak self] message in
            guard let self else { return }
            self.shiftBrightnessEnabled = false; self.defaults.set(false,forKey:"shortcut.shiftBrightness.enabled")
            self.shiftBrightnessStatus = message; self.notice = message
        }
        bridge.onFailure = { [weak self] text in
            guard let self else { return }
            self.bridgeStartup.invalidate(); self.pendingHomeAssistantResume = false
            self.bridge.stop(); self.bridgeEnabled = false; self.mcpAccess = .off
            self.defaults.set(false,forKey:"bridge.enabled"); self.defaults.set("off",forKey:"mcp.access")
            self.presentError(.listenerFailed(detail: text))
        }
        self.lidStopper.onResult = { [weak self] result in
            guard let self else { return }
            self.lidStopFailed = !result.safeToQuit
            var safe = result.safeToQuit
            if result.safeToQuit {
                self.watcher = nil; self.lease = nil
                if result.leaseRemovalError != nil { self.notice = "Normal lid sleep was restored. A leftover session file could not be removed." }
                // The lid helper may have triggered fade recovery. Retire that
                // session before another frame or the pending quit can proceed.
                let interruptedToken = self.ownedAutomaticRecoveryToken
                do { if self.controlling { try self.restoreOwnedHardware() } }
                catch {
                    self.presentFailure(error); safe = false
                    if !self.isStopping && self.controlWanted && self.lifecycleInterrupted {
                        self.deferLifecycleRecovery(error, token: interruptedToken)
                    }
                }
            } else {
                self.error = "Closed-lid cleanup could not be confirmed. Review power recovery in Settings, then retry."
            }
            self.lidStopPending = false
            self.lidCleanupInProgress = false
            if !safe && (!self.automaticRecoveryPending || !result.safeToQuit) {
                self.pendingLifecycleRecovery = nil
                self.lidIntentController.block(); self.controlWanted = false; self.cancelStopping()
                self.lidPreferenceStatus = "Paused after an error. Restore your light before retrying."
            } else if self.lidRequested { self.lidPreferenceStatus = "Remembered. Waiting for your Mac and light to be ready." }
            self.lastLidIntentCheck = -Double.infinity
            if !self.isStopping { self.configureTimer(); self.requestFrame() }
            self.onLidStopCompleted?(safe)
        }
        isLoading = false
    }
    func start() { start(observing: NSWorkspace.shared.notificationCenter) }

    func start(observing center: NotificationCenter) {
        let states: [(Notification.Name,(AppModel)->Void)] = [
            (NSWorkspace.screensDidSleepNotification, { $0.screenSleeping = true; $0.logoObservation.lifecycleTransition(resuming: false); $0.touch.reset(); $0.shiftBrightnessKeys.resetGesture() }),
            (NSWorkspace.screensDidWakeNotification, { $0.screenSleeping = false; $0.logoObservation.lifecycleTransition(resuming: true); $0.touch.reset() }),
            (NSWorkspace.willSleepNotification, { $0.systemSleeping = true; $0.logoObservation.lifecycleTransition(resuming: false); $0.touch.reset(); $0.shiftBrightnessKeys.resetGesture(); $0.stopAudio(); $0.stopLid(); $0.releaseHardware() }),
            (NSWorkspace.didWakeNotification, { $0.systemSleeping = false; $0.logoObservation.lifecycleTransition(resuming: true); $0.touch.reset() }),
            (NSWorkspace.sessionDidResignActiveNotification, { $0.consoleActive = false; $0.logoObservation.lifecycleTransition(resuming: false); $0.touch.reset(); $0.shiftBrightnessKeys.resetGesture(); $0.stopAudio(); $0.releaseHardware() }),
            (NSWorkspace.sessionDidBecomeActiveNotification, { $0.consoleActive = true; $0.logoObservation.lifecycleTransition(resuming: true); $0.touch.reset() })
        ]
        for (name,action) in states { observers.append(center.addObserver(forName:name,object:nil,queue:.main){[weak self] _ in Task { @MainActor in if let self { action(self); self.resetActivity(); self.lastSourceSample = -Double.infinity; self.synchronizeTouch(); self.synchronizeTyping(); self.requestFrame() } }}) }
        if !demo, enabled, device.available, !keepClosed, lidIntentController.intent == nil {
            _ = try? LogoDevice.retireRestoredJournal(in: AgentBridge.directory, sessionIsSafe: {
                !self.lifecycleInterrupted && RuntimeServices.physicalLidClosed == false &&
                    LidResumeSafety.sessionUnlocked() && self.device.competingApp == nil
            }, readMapping: device.mapping)
        }
        controlWanted = canReconnectLight
        if enabled, !controlWanted, retryableStartupService {
            startupLogoProbe = StartupLogoProbe(at: startupProbeClock())
        }
        configureTimer()
        if !controlWanted && needsLightRecovery { notice = "A previous light session needs restoration. Use Restore Light to finish its cleanup." }
        if !demo { resumeSavedBridge() }
        if !demo, defaults.bool(forKey:"shortcut.shiftBrightness.enabled") { configureShiftBrightness(true,prompt:false) }
        startPowerMonitoring()
        if !demo {
            // Before the first tick can create a session: leftovers from
            // earlier runs only. Recovery journals are never touched.
            SupportFilePruner.pruneFadeLeases()
            SupportFilePruner.pruneLidTimers(keeping: lidIntentController.intent?.id)
            pruneAgentFiles()
        }
        // The first tick samples lock/power/ownership policy before either
        // input monitor can register. All starts go through synchronization.
        tick()
    }
    /// Stale agent files are removed off the main thread; the reader already
    /// ignores them, so timing here is not important.
    private func pruneAgentFiles() {
        lastAgentPrune = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos: .utility).async {
            SupportFilePruner.pruneAgentEvents()
            SupportFilePruner.pruneAgentBackups()
        }
    }
    func save() {
        guard !isLoading else{return}
        defaults.set(mode.rawValue,forKey:"mode"); defaults.set(brightness,forKey:"brightness")
        defaults.set(period,forKey:"period"); defaults.set(intensity,forKey:"intensity"); defaults.set(strobe,forKey:"strobe")
        defaults.set(language,forKey:"language"); defaults.set(appearance,forKey:"appearance")
        defaults.set(musicAutomatic, forKey: "music.automatic")
        defaults.set(musicPreset.rawValue, forKey: "music.preset")
    }
    func tick() {
        var sampledNewStatus = false
        var refreshInactiveStatus = false
        let wasSignalingCharge = batteryResponse.completionActive
        defer {
            // Lifecycle callbacks can invalidate the connection before this tick.
            let connected = logoConnectionConfirmed
            let connectionChanged = !hardwareOperationInProgress && lastPresentedLogoConnection != connected
            if connectionChanged { lastPresentedLogoConnection = connected }
            if sampledNewStatus || connectionChanged || refreshInactiveStatus || wasSignalingCharge != batteryResponse.completionActive {
                objectWillChange.send()
            }
            if !lightReady { invalidateLightReadyNotice() }
            // Recovery and busy gates also change the native presentation.
            // Invalidate once even when no ordinary effect frame may proceed.
            onIconChange?()
            if let forceReload = logoObservation.takeRefresh(
                canPresent: visualUpdatesAllowed && !hardwareOperationInProgress,
                observationChanged: sampledNewStatus || connectionChanged
            ) {
                onControlCenterRefresh?(forceReload)
            } else if connectionChanged {
                onControlCenterRefresh?(false)
            }
        }
        if terminalRecovery != nil {
            // An interrupted explicit Restore Light has its own admission
            // latch. Only a same-owner terminal check may run ahead of it.
            checkTerminalRecovery()
            return
        }
        if !recoverAutomaticStartupIfNeeded() { resetActivity(); return }
        // A stopped retained helper must enter its existing verified cleanup
        // path before the dead-owner admission guard can withhold frames.
        if !hardwareOperationInProgress, !isStopping, !lidCleanupInProgress, !lidStopFailed,
           let watcher, !watcher.isRunning, !lidStopPending { stopLid(); return }
        if recoveryBlocksAdmission {
            resetActivity()
            controlWanted = false
            if !hardwareOperationInProgress {
                musicHardwareReady = false
                if audioRunning || audioStarting { stopAudio() }
                synchronizeTouch(); synchronizeTyping()
            }
            return
        }
        guard lifecycleAllowsFrames else { return }
        if controlOffPending { controlOffPending = false; stopLid(); releaseHardware(); return }
        if lidOffPending { stopLid(); return }
        tickCount += 1
        let now = ProcessInfo.processInfo.systemUptime
        if now-lastSourceSample >= 1 {
            lastSourceSample = now
            // External recovery files and service availability can change
            // while disconnected without any published property changing.
            refreshInactiveStatus = !controlWanted || !controlling
            competingController = demo ? nil : device.competingApp
            if now-lastBatterySample >= 15 {
                lastBatterySample=now
                updateBattery(demo ? .init(level: 0.82, externalPower: false, activelyCharging: false) : RuntimeServices.batterySnapshot())
                if !batteryAvailable { batteryResponse.reset() }
            }
            if !demo && now-lastAgentPrune >= 600 { pruneAgentFiles() }
            if mode == .agents || bridgeEnabled || mcpAccess != .off {
                applyAgentScan(demo ? AgentEventScan(events: [], limited: false) : AgentBridge.scanEvents())
            }
            let wasLidClosed = cachedLid
            let wasLocked = cachedLocked
            cachedLid = demo ? false : RuntimeServices.lidClosed
            cachedLocked = demo ? false : RuntimeServices.locked
            cachedAway = demo ? false : RuntimeServices.away
            if !demo {
                // A closed-lid session or a lock screen can return to the
                // desktop without sending a system wake notification.
                if wasLidClosed != cachedLid || wasLocked != cachedLocked {
                    let resumed = (wasLidClosed && !cachedLid) || (wasLocked && !cachedLocked)
                    logoObservation.observedLidOrLockTransition(resuming: resumed)
                }
            }
            if visualUpdatesAllowed && (!demo || hardwareApply != nil) {
                sampledNewStatus = logoObservation.sample(readLogoEnabled)
            }
        }
        if let lidIntentEnvironment {
            cachedLid = lidIntentEnvironment.closed() ?? false
            cachedLocked = !lidIntentEnvironment.safety().unlocked
        }
        // This must precede begin/apply: begin itself creates an owned journal,
        // and no new effect may run while old cleanup remains unverified.
        recoverSavedLidPause()
        synchronizeLidIntent(preflightOnly: true)
        guard lifecycleAllowsFrames else { return }
        // A remembered choice can prepare ownership while closed; the helper
        // itself still waits for fresh safety checks and its original deadline.
        let allowClosed = frameAllowsClosedLid
        // Sampling the lock only once per second leaves a window for an animated
        // frame to run after native sleep. This check can only inhibit a frame.
        // The actual lid state, owner and safety generation are still required
        // by the fade guard. An unreadable sample cannot end an observed pause.
        let earlyPause = observedDisplayPause(allowClosed: allowClosed)
        if earlyPause != nativeDisplayPaused {
            nativeDisplayPaused = earlyPause
            logoObservation.lifecycleTransition(resuming: !earlyPause)
        }
        let nextPause = framePause(for: mode, allowClosed: allowClosed, displayPaused: nativeDisplayPaused)
        if pausedReason != nextPause {
            pausedReason = nextPause
        }
        retryStartupLogoIfNeeded()
        synchronizeTouch()
        synchronizeTyping()
        if nextPause != nil && touchDown { touch.reset() }
        let nextOutput = effectOutput(at: now)
        // A pre-apply observation still describes the previous frame when
        // two applied frames cross zero without an intervening wait.
        if mode == .activity || mode == .steady, (output > 0) != (nextOutput > 0) {
            logoObservation.requirePostApplySample()
        }
        output = nextOutput
        // Capture pauses independently of hardware ownership: losing the
        // device must not keep audio active after display sleep or lock.
        if pausedReason != nil && (audioRunning || audioStarting) { stopAudio() }
        if controlWanted && (!demo || hardwareApply != nil) {
            if pausedReason != nil { releaseHardware() }
            else if resumeAfterLifecycleRecovery() && lidIntentController.intent?.blocked != true {
                do {
                    try withHardwareApply {
                        try updateMusicHardwareReadiness {
                            if !controlling {
                                guard canBeginAfterVerification() else { return .waiting }
                                if let acquire = recoveryEnvironment?.acquireHardware { try acquire() }
                                else if hardwareApply == nil { try device.begin() }
                                controlling = true
                                freshAdmission = nil
                                startupLogoProbe = nil
                            }
                            if let hardwareApply { return try hardwareApply(output, keepClosed) }
                            let frame = frameParameters(for: output, at: now)
                            return try device.apply(output, closedLid: keepClosed, frameInterval: frame.interval,
                                                    stableSourceLevel: frame.ceiling)
                        }
                    }
                    if hardwareFailure != nil { hardwareFailure = nil }
                } catch is NativeDisplayPause where controlling && !keepClosed && watcher == nil {
                    nativeDisplayPaused = true
                    logoObservation.lifecycleTransition(resuming: false)
                    pausedReason = "Paused with your display"
                    output = 0
                    releaseHardware()
                } catch let failure as LogoDevice.AcquisitionNotReady where !controlling && watcher == nil && !keepClosed && !cachedLid {
                    if freshAdmission != nil {
                        // A disappearing service must not fall through to a
                        // normal startup probe that lacks the endpoint gate.
                        freshAdmission?.acquisitionFailure = failure.localizedDescription
                        setHardwareResult(.waiting)
                        return
                    }
                    if enabled, controlWanted, !isStopping, !controlOffPending {
                        // Keep the budget if detection succeeded but acquisition still could not start.
                        var probe = startupLogoProbe ?? StartupLogoProbe(at: startupProbeClock())
                        probe.acquisitionFailure = failure.localizedDescription
                        startupLogoProbe = probe
                    }
                    controlWanted = false
                } catch let issue as FadeTerminalObservationError where lidIntentController.intent == nil {
                    if !deferTerminalRecovery(issue) {
                        hardwareFailure = issue.localizedDescription
                        controlWanted = false
                        presentFailure(issue)
                    }
                    return
                } catch { hardwareFailure = error.localizedDescription; self.presentFailure(error); lidIntentController.block(); controlWanted = false; stopLid(); releaseHardware() }
            }
        }
        let shouldReconnect = controlWanted && (automaticRecoveryPending || device.automaticRecoveryPending)
        if reconnecting != shouldReconnect { reconnecting = shouldReconnect }
        if (!demo || hardwareApply != nil) && logoObservation.sampleAfterApply(
            awake: visualUpdatesAllowed && hardwareFrameConfirmed,
            applied: lastHardwareResult == .applied, read: readLogoEnabled
        ) {
            sampledNewStatus = true
        }
        if logoConnectionConfirmed, let notice,
           LogoDevice.AcquisitionNotReady.allCases.contains(where: { $0.localizedDescription == notice }) {
            self.notice = nil
        }
        if isPreviewVisible?() != false { refreshPreview(at: now) }
        synchronizeTouch(); synchronizeTyping()
        synchronizeLidIntent()
        // Capture starts only after ownership and the first output request
        // succeed, and stops if that work failed or the session became unsafe.
        synchronizeMusicCapture()
        configureTimer()
    }
    /// Reopening a view must not wait for the next hardware tick or
    /// perform a new sample. Only publish already observed output.
    func previewWillAppear() {
        refreshPreview(at: ProcessInfo.processInfo.systemUptime, opening: true)
    }

    private func refreshPreview(at now: TimeInterval, opening: Bool = false) {
        guard visualUpdatesAllowed else { return }
        let level = logoStatus.level
        let changedMode = lastPreviewMode != mode
        lastPreviewMode = mode
        let previous = presentation.level
        guard previous != level else { return }
        if !opening && !changedMode && mode != .activity && mode != .steady {
            guard now - lastPreviewSample >= 0.1,
                  min(previous, level) < 0.01 || abs(previous - level) > 0.005 ||
                  Effects.percent(previous) != Effects.percent(level) else { return }
        }
        presentation.level = level
        lastPreviewSample = now
    }

    private var frameAllowsClosedLid: Bool {
        cachedLid && (keepClosed || (lidRequested && lidIntentController.intent?.blocked == false && !cachedLocked))
    }

    private func observedDisplayPause(allowClosed: Bool) -> Bool {
        !allowClosed && !cachedLid && (controlWanted || nativeDisplayPaused)
            && (readDisplayPause() ?? nativeDisplayPaused)
    }

    private func framePause(for target: GlowMode, allowClosed: Bool, displayPaused: Bool) -> String? {
        let lowPower = readLowPowerMode()
        return FramePausePolicy.message(systemSleeping: systemSleeping,
            competingController: competingController, consoleActive: consoleActive,
            criticalThermal: ProcessInfo.processInfo.thermalState == .critical,
            liveHardware: !demo || hardwareApply != nil, mode: target, allowClosed: allowClosed,
            screenSleeping: screenSleeping || displayPaused, locked: cachedLocked, lowPower: lowPower)
            ?? (displayPaused ? "Paused with your display" : nil)
    }

    /// Retiring the old journal is not permission to write a new frame.
    /// Keep a single budget even when acquisition loses the service again.
    private func canBeginAfterVerification() -> Bool {
        guard var probe = freshAdmission else { return true }
        func safe() -> Bool {
            enabled && controlWanted && !controlOffPending && !isStopping && !keepClosed &&
                !cachedLid && !cachedLocked && !systemSleeping && !screenSleeping && consoleActive &&
                readDisplayPause() == false && (demo || RuntimeServices.physicalLidClosed == false)
        }
        switch probe.admission(at: recoveryClock(), safe: safe()) {
        case .expired:
            freshAdmission = nil
            controlWanted = false
            notice = probe.acquisitionFailure ?? LogoDevice.AcquisitionNotReady.lidStateUnavailable.localizedDescription
            return false
        case .wait: return false
        case .probe:
            freshAdmission = probe
            let ready = demo ? recoveryEnvironment?.openEndpointAvailable() == true : device.refreshOpenEndpoint()
            return ready && freshAdmission != nil && safe() && canReconnectLight
        }
    }

    private func retryStartupLogoIfNeeded() {
        guard var probe = startupLogoProbe else { return }
        guard enabled, !controlling, !controlOffPending, watcher == nil, !keepClosed,
              !needsLightRecovery, !savedLidPauseNeedsReview, lidIntentController.intent?.blocked != true else {
            startupLogoProbe = nil
            return
        }
        // An admitted probe may still reach an unsafe frame before acquisition.
        guard !controlWanted else { return }
        let physicalLidOpen = demo ? !cachedLid : RuntimeServices.physicalLidClosed == false
        let safe = pausedReason == nil && visualUpdatesAllowed && physicalLidOpen
        let now = startupProbeClock()
        switch probe.admission(at: now, safe: safe) {
        case .expired:
            startupLogoProbe = nil
            // Nothing took ownership, so there is no session for Restore Light to clean up.
            if let failure = probe.acquisitionFailure { notice = failure }
        case .wait: break
        case .probe:
            // Leave the pending marker in place across the probe. A reentrant
            // user Off action can withdraw it, and must never be overwritten.
            startupLogoProbe = probe
            var found = recoveryHardwareAvailable
            if !found {
                _ = withHardwareApply { found = startupLogoProbeForTests?() ?? device.retryStartupService() }
            }
            guard startupLogoProbe != nil else { return }
            if found, enabled, !controlOffPending, canReconnectLight, visualUpdatesAllowed,
               pausedReason == nil, lidIntentController.intent?.blocked != true {
                controlWanted = true
            } else if !found && !retryableStartupService {
                startupLogoProbe = nil
            }
        }
    }

    func frameParameters(for level: Double, at now: TimeInterval) -> (ceiling: Double, interval: TimeInterval) {
        if enabled, mode == .activity, activityMetric == .network, !cachedLid,
           !keepClosed || device.ownsIndependentSource {
            networkFade.update(output: level, at: now)
            return (networkFade.ceiling, networkFade.planningInterval)
        }
        if cachedLid || keepClosed { networkFade = NetworkFade() }
        return (Effects.sourceLevel(for: mode, enabled: enabled, brightness: brightness,
                                    output: level, batteryAnimating: batteryResponse.requiresAnimation),
                EffectCadence.animationInterval(for: mode, output: level))
    }

    private func resetActivity() {
        networkFade = NetworkFade()
        guard lastActivitySample != nil || activityState != .idle else { return }
        activitySampler.reset()
        lastActivitySample = nil
        activityState = .idle
    }

    private func activityOutput(at now: TimeInterval) -> Double {
        guard enabled, pausedReason == nil, lifecycleAllowsFrames, demo || controlWanted,
              !automaticRecoveryPending, !reconnecting, !systemSleeping, consoleActive,
              !cachedLocked, !nativeDisplayPaused, !cachedLid || keepClosed,
              !screenSleeping || (keepClosed && cachedLid),
              lidIntentController.intent?.blocked != true, now.isFinite else {
            resetActivity()
            return 0
        }
        // The ordinary 1 Hz effect timer has 100 ms tolerance. Extra UI and
        // closed-lid frames must not trigger more kernel reads between ticks.
        if let previous = lastActivitySample {
            if now < previous || now - previous > 5 { resetActivity() }
            else if now - previous < 0.85 { return activityState.level }
        }
        let first = lastActivitySample == nil
        lastActivitySample = now
        let next: ActivityState
        if let reading = activitySampler.sample(activityMetric, now: now, networkScaleMbps: Double(activityScale.rawValue)),
           reading.utilization.isFinite {
            next = .reading(reading)
        } else {
            next = first && activityMetric != .memory ? .measuring : .unavailable
        }
        if activityState != next { activityState = next }
        return next.level
    }

    func effectOutput(at now: Double) -> Double {
        var input = EffectInput()
        input.mode = mode; input.enabled = enabled; input.brightness = brightness; input.period = period
        if mode == .activity { input.activity = activityOutput(at: now) }
        input.battery = batteryAvailable ? battery : 0
        if mode == .battery && enabled && pausedReason == nil && batteryAvailable {
            input.battery = batteryResponse.update(charge: battery, externalPower: charging, at: now, options: batteryOptions, activelyCharging: activelyCharging)
        } else { batteryResponse.reset() }
        if chargeReady != batteryResponse.ready { chargeReady = batteryResponse.ready }
        if mode == .music && (audioRunning || demo) {
            let energy = demo ? 0.35 + 0.35 * sin((now - epoch) * 5) : audio.level
            input.audio = musicResponse.update(energy: energy, at: now, automatic: musicAutomatic, preset: musicPreset)
        }
        input.intensity = intensity; input.strobe = strobe
        input.agent = agentState; input.away = cachedAway
        input.touchDown = (touchDown && !touchBlinking) || typingDown
        input.typingDown = typingDown
        return pausedReason == nil ? Effects.level(at: now - epoch, input: input) : 0
    }
    func requestFrame() {
        guard !framePending else { return }
        framePending = true
        DispatchQueue.main.async { [weak self] in self?.framePending=false;self?.tick() }
    }
    func configureTimer() {
        guard lifecycleAllowsFrames || (terminalRecovery != nil && !isStopping) else { timer?.invalidate(); return }
        let animated = terminalRecovery == nil && pausedReason == nil && (device.closedEffectNeedsAnimation || (enabled && (mode == .breathe || (mode == .music && (audioRunning || demo)) || (mode == .agents && agentState != .waiting) || (mode == .battery && batteryResponse.requiresAnimation))))
        let interval = animated ? EffectCadence.animationInterval(for: mode, output: output) : 1.0
        guard timerInterval != interval || timer?.isValid != true else { return }
        timer?.invalidate(); timerInterval = interval
        let next=Timer(timeInterval:interval,repeats:true){[weak self] _ in MainActor.assumeIsolated{self?.tick()}}
        next.tolerance=animated ? min(0.005,interval*0.06) : 0.1
        RunLoop.main.add(next,forMode:.common);timer=next
    }
    var inputSessionEligible: Bool {
        let allowedClosed = keepClosed && cachedLid
        return lifecycleAllowsFrames && !automaticRecoveryPending && !reconnecting && controlWanted && (mode == .touch || mode == .typing) && enabled &&
            pausedReason == nil && !cachedLocked && !systemSleeping && consoleActive &&
            (!screenSleeping || allowedClosed)
    }
    private func synchronizeTouch(forceRestart: Bool = false) {
        let shouldRun = !demo && mode == .touch && inputSessionEligible
        let previous = touchWanted
        touchWanted = shouldRun
        if shouldRun && (!previous || forceRestart) {
            touchStatus = touch.start(source: touchSource) ? "Ready for trackpad contact" : "Trackpad events are unavailable on this macOS build"
        } else if !shouldRun && previous { touch.stop() }
    }
    private func startPowerMonitoring() {
        guard !demo else { return }
        powerMonitor.start { [weak self] in
            self?.lastBatterySample = -Double.infinity
            self?.lastSourceSample = -Double.infinity
            self?.requestFrame()
        }
    }
    func synchronizeTyping(forceRestart: Bool = false) {
        let shouldRun = !demo && typingInputEligible
        let driver = demo ? typingDriver : nil
        let eligible = driver?.eligible() ?? shouldRun
        let action = typingStartPolicy.action(eligible: eligible, force: forceRestart,
            now: driver?.now() ?? ProcessInfo.processInfo.systemUptime,
            permission: { driver?.permission() ?? self.typing.permissionGranted })
        if action == .start {
            if let driver { _ = driver.start() } else { _ = typing.start() }
        } else if action == .stop {
            if driver?.running() ?? typing.running {
                if let driver { driver.stop() } else { typing.stop() }
            }
            typingDown = false
            let status = eligible ? "Input Monitoring permission is required for typing response" : "Typing response is off"
            if typingStatus != status { typingStatus = status }
        }
        if !eligible { typingDown = false }
    }
    var typingInputEligible: Bool {
        inputSessionEligible && (mode == .typing || (mode == .touch && typingEnabled))
    }
    /// Deliberate access action shared by the standalone behavior and Trackpad option.
    func retryTypingAccess() {
        guard !demo else { notice = "Typing input is disabled in preview."; return }
        let check = typing.requestPermissionCheck()
        typingAccessCheck = check
        typingAccessFeedback = check.diagnostic
        guard check.after else {
            typingStatus = typing.status
            return
        }
        guard typingInputEligible else {
            typingAccessFeedback = check.diagnostic + " Typing is paused: \(pausedReason ?? (!enabled ? "turn the logo on" : "select Typing with the Mac awake, unlocked and light control active"))."
            return
        }
        synchronizeTyping(forceRestart: true)
        typingAccessFeedback = check.diagnostic + " " + typing.status
    }
    /// Supply synthetic state only in previews/tests, without registering input taps.
    func setPreviewInput(typing: Bool, blinking: Bool, away: Bool) {
        guard demo else { return }
        typingDown = typing; touchBlinking = blinking; cachedAway = away
    }
    func setPreviewInputSession(lidClosed: Bool, locked: Bool = false,
                                screenAsleep: Bool, systemAsleep: Bool = false,
                                sessionActive: Bool = true) {
        guard demo else { return }
        cachedLid = lidClosed; cachedLocked = locked; screenSleeping = screenAsleep
        systemSleeping = systemAsleep; consoleActive = sessionActive
    }
    func setTypingEnabled(_ enabled: Bool) {
        guard !demo else { notice = "Typing input is disabled in preview."; return }
        if enabled && !typing.permissionGranted { _ = typing.requestPermission() }
        let restart = typingEnabled == enabled
        typingEnabled = enabled
        if restart { synchronizeTyping(forceRestart: enabled) }
    }
    func performAutomation(_ command: AutomationCommand) throws {
        guard automationsEnabled else { throw ExternalControlError(.accessDisabled, "Enable Backlit links and other apps in Connections first.") }
        let change: LightCommand
        switch command {
        case .power(let on): change = LightCommand(enabled: on)
        case .toggle: change = LightCommand(enabled: !enabled)
        case .brightness(let level): change = LightCommand(brightness: level)
        case .mode(let selected): change = LightCommand(mode: selected)
        }
        try performExternal(change)
    }
    @discardableResult func setLogoShortcut(_ binding: LogoShortcut?, action: LogoShortcutAction) -> Bool {
        do {
            if let binding {
                try binding.validate()
                guard !logoShortcuts.contains(where:{$0.key != action && $0.value.matches(binding)}) else {
                    throw ShortcutError(message:"That combination is assigned to another Backlit action.")
                }
            }
            if let issue = onShortcutChange?(action,binding) { throw ShortcutError(message:issue) }
            try LogoShortcutPreferences.save(binding,action:action,defaults:defaults)
            logoShortcuts[action] = binding
            shortcutIssues.removeValue(forKey:action)
            return true
        } catch { shortcutIssues[action] = error.localizedDescription; return false }
    }
    func setShortcutRecording(_ recording: Bool) {
        guard recordingShortcut != recording else { return }
        recordingShortcut = recording; shiftBrightnessKeys.cancelPendingActions(); onShortcutRecordingChange?(recording)
    }
    func configureShiftBrightness(_ enabled: Bool, prompt: Bool) {
        let driver = demo ? shiftBrightnessDriver : nil
        guard !demo || driver != nil else { notice = "Hardware-key capture is disabled in isolated preview."; return }
        if !enabled {
            stopShiftBrightness(); shiftBrightnessEnabled = false
            defaults.set(false,forKey:"shortcut.shiftBrightness.enabled")
            shiftBrightnessStatus = "Hardware brightness keys use macOS."
            return
        }
        let issue: String?
        if let driver { issue = driver.start(prompt) }
        else { issue = shiftBrightnessKeys.start(prompt:prompt) }
        if let issue {
            shiftBrightnessEnabled = false; defaults.set(false,forKey:"shortcut.shiftBrightness.enabled")
            shiftBrightnessStatus = issue; notice = issue
        } else {
            shiftBrightnessEnabled = true; defaults.set(true,forKey:"shortcut.shiftBrightness.enabled")
            shiftBrightnessStatus = "Experimental filter active. Test Shift + brightness on your keyboard; screen suppression is not yet verified."
        }
    }
    private func stopShiftBrightness() {
        if demo, let driver = shiftBrightnessDriver { driver.stop() }
        else { shiftBrightnessKeys.stop() }
    }
    func performLogoShortcut(_ action: LogoShortcutAction) {
        guard !recordingShortcut else { return }
        if action == .toggle { enabled.toggle(); return }
        guard !mode.hasAutomaticBrightness else {
            notice = mode == .activity
                ? "System Activity controls its own brightness. Select a manual behavior to use brightness shortcuts."
                : "Battery controls its own brightness. Select a manual behavior to use brightness shortcuts."
            return
        }
        guard lifecycleAllowsFrames, !automaticRecoveryPending, !reconnecting, !lidStopPending,
              !externalControlContext.needsRecovery else {
            notice = "Finish light recovery before using brightness shortcuts."; return
        }
        guard demo || device.available else { notice = "Compatible logo hardware is unavailable."; return }
        guard let next = LogoBrightnessStep.next(brightness,action:action,mode:mode) else { return }
        if brightness != next { brightness = next }
        notice = enabled ? "Manual logo brightness: \(Effects.percent(next))%" : "Saved brightness: \(Effects.percent(next))% · logo is off"
    }
    private var externalControlContext: ExternalControlContext {
        if demo, var observation = externalControlObservation?() {
            observation.mode = mode; observation.enabled = enabled
            observation.needsRecovery = observation.needsRecovery || recoveryBlocksAdmission || lidStopFailed
            observation.busy = observation.busy || !lifecycleAllowsFrames || lidStopPending || lidStopper.hasOutstandingFilesystemWork
            return observation
        }
        if demo && recoveryEnvironment == nil { return ExternalControlContext(needsRecovery: recoveryBlocksAdmission,
            mode:mode,enabled:enabled,availableModes:availableModes) }
        return ExternalControlContext(hardwareAvailable: recoveryHardwareAvailable, controlWanted: controlWanted,
            controlling: controlling, needsRecovery: ExternalControlContext.recoveryRequired(controlling:controlling,
                journalPresent:logoNeedsRecovery,failurePresent:hardwareFailure != nil) || recoveryBlocksAdmission || savedLidPauseNeedsReview || lidStopFailed,
            busy: !lifecycleAllowsFrames || automaticStartupPending || automaticRecoveryPending || reconnecting || lidStopPending || lidStopper.hasOutstandingFilesystemWork,
            paused: pausedReason, mode: mode, enabled: enabled, availableModes: availableModes,
            musicAuthorized: audioConsent, typingAuthorized: typing.permissionGranted)
    }
    // The native Control Center entry is deliberately separate from public URL,
    // MCP and Home Assistant opt-ins, but uses their complete safety admission.
    // It cannot repair hardware, enable permissions, or change the selected mode.
    func performControlCenterPower(_ value: Bool) throws {
        guard !demo || externalControlObservation != nil else { throw AutomationError.unavailable }
        try performExternal(LightCommand(enabled: value))
    }

    func controlCenterObservation() -> (requested: Bool, effective: Bool, available: Bool) {
        let context = externalControlContext
        let available = !demo && context.hardwareAvailable && context.controlWanted &&
            !context.needsRecovery && !context.busy
        let effective = available && enabled && logoConnectionConfirmed && logoObservation.enabled == true
        return (enabled, effective, available)
    }

    private func performExternal(_ command: LightCommand, agent: Bool = false) throws {
        // Legacy links/Home Assistant may save a manual level while automatic output is
        // active. Agents get an explicit automatic-brightness error instead.
        try externalControlContext.validate(command,rejectAutomaticBrightness:agent)
        // The current mode may be exempt (Battery or Agents). Decline a
        // paused target before saving any part of an external command.
        if !command.isOffOnly, !demo || hardwareApply != nil {
            let allowClosed = frameAllowsClosedLid
            if let reason = framePause(for: command.mode ?? mode, allowClosed: allowClosed,
                                       displayPaused: observedDisplayPause(allowClosed: allowClosed)) {
                throw ExternalControlError(.paused, reason)
            }
        }
        let changed = command.mode.map { $0 != mode } == true ||
            command.brightness.map { $0 != brightness } == true || command.enabled.map { $0 != enabled } == true
        guard changed else { return }
        if agent, !agentRateLimit.admit(at:ProcessInfo.processInfo.systemUptime) {
            throw ExternalControlError(.rateLimited, "Light updates are too frequent. Wait briefly and read status before retrying.")
        }
        if command.enabled == false, enabled { enabled = false }
        if let selected = command.mode, selected != mode { mode = selected }
        if let level = command.brightness, level != brightness { brightness = level }
        if let on = command.enabled, on != enabled { enabled = on }
        tick()
    }
    func agentLightState() -> AgentLightState {
        let context = externalControlContext
        let result: String
        if context.needsRecovery { result = "recovery_required" }
        else if context.busy { result = "waiting" }
        else if pausedReason != nil { result = "paused" }
        else if (demo && recoveryEnvironment == nil) || !controlling { result = "unavailable" }
        else {
            switch lastHardwareResult {
            case .applied: result = "applied"
            case .paused: result = "paused"
            default: result = "waiting"
            }
        }
        let age = logoObservation.sampleAge(at: ProcessInfo.processInfo.systemUptime)
        return AgentLightState(access:mcpAccess, enabled:enabled, mode:mode.externalName,
            manualBrightnessPercent:Effects.clamp(brightness)*100, calculatedOutputPercent:Effects.clamp(output)*100,
            hardwareEnabled:logoObservation.enabled, hardwareSampleAgeSeconds:age,
            hardwareSupported:context.hardwareAvailable, controlling:controlling, preview:demo, recoveryRequired:context.needsRecovery, busy:context.busy,
            paused:pausedReason, applicationResult:result, observedAt:ISO8601DateFormatter().string(from:Date()),
            availableModes:GlowMode.allCases.map { selected in
                let reason: String?
                if !availableModes.contains(selected) { reason = "Unavailable on this Mac" }
                else if selected == .music && !audioConsent { reason = "Select Music in Backlit and allow system audio first" }
                else if selected == .typing && !context.typingAuthorized { reason = "Enable typing access in Backlit first" }
                else { reason = nil }
                return .init(name:selected.externalName, selectable:reason == nil, reason:reason)
            }, agentScanLimited:agentMetadataLimited)
    }
    func repairAndResume() {
        guard !hardwareOperationInProgress, terminalRecovery == nil else { return }
        pendingLifecycleRecovery = nil
        let requestedLidID = lidIntentController.intent?.id
        repairResumeAllowed = true
        defer { repairResumeAllowed = false }
        guard restore(), repairResumeAllowed, !isStopping, !controlOffPending,
              canReconnectHardware else { return }
        do { try clearAutomaticRecoveryAfterExplicitAction() }
        catch { self.presentFailure(error); return }
        if let requestedLidID {
            do { _ = try lidIntentController.rearmAfterExplicitRestore(expectedID: requestedLidID) }
            catch { self.presentFailure(error); return }
        }
        guard canReconnectLight else { return }
        savedLidRecoveryAllowed = true
        controlWanted = true
        tick(); announceLightReadiness()
    }
    func setControl(_ wanted: Bool) {
        if terminalRecovery != nil {
            if !wanted { cancelTerminalRecovery() }
            return
        }
        if !wanted {
            freshAdmission = nil
            startupLogoProbe = nil
            cancelPendingAutomaticRecovery()
            repairResumeAllowed = false
            ambientResumeAllowed = false
            invalidateLightReadyNotice()
            // Withdrawal is allowed even inside a verification-pumped callback.
            // Cleanup waits for the active batch, but a restart cannot win.
            savedLidRecoveryAllowed = false; controlWanted = false
            controlOffPending = true
            pendingLifecycleRecovery = nil; reconnecting = false
            if hardwareOperationInProgress || lidCleanupInProgress { requestFrame(); return }
        }
        guard !hardwareOperationInProgress, !lidCleanupInProgress else { notice = "Light recovery is still in progress."; return }
        if demo && hardwareApply == nil { notice = "This is an isolated preview. Your real logo is unchanged."; return }
        guard !wanted || !recoveryBlocksAdmission else { notice = "Restore your light before starting another session."; return }
        controlWanted = wanted
        controlOffPending = false
        savedLidRecoveryAllowed = wanted
        if !wanted { pendingLifecycleRecovery = nil; reconnecting = false; stopLid(); releaseHardware() }
        tick()
    }
    /// Terminal verification pumps the run loop for safety notifications. Keep
    /// timer/user callbacks from entering another hardware operation meanwhile.
    /// Routine applies do not stop capture or schedule another frame.
    @discardableResult func withHardwareApply(_ operation: () throws -> Void) rethrows -> Bool {
        guard !hardwareOperationInProgress else { return false }
        hardwareApplyInProgress = true
        defer { hardwareApplyInProgress = false }
        try operation()
        return true
    }
    @discardableResult func withHardwareRecovery(_ operation: () throws -> Void) rethrows -> Bool {
        guard !hardwareOperationInProgress else { return false }
        hardwareRecoveryInProgress = true
        invalidateLightReadyNotice()
        setHardwareResult(nil)
        musicHardwareReady = false
        if audioRunning || audioStarting { stopAudio() }
        defer { hardwareRecoveryInProgress = false; requestFrame() }
        try operation()
        return true
    }
    func releaseHardware() {
        resetActivity()
        guard controlling, terminalRecovery == nil, !restorationUnconfirmed,
              !hardwareOperationInProgress, !lidCleanupInProgress else { return }
        // A failed sleep/lock cleanup keeps the owned session and journal. Do
        // not repeatedly touch hardware while macOS is still transitioning.
        if automaticRecoveryPending && !isStopping && controlWanted { return }
        let interruptedToken = ownedAutomaticRecoveryToken
        do { try restoreOwnedHardware(); pendingLifecycleRecovery = nil }
        catch let issue as FadeTerminalObservationError where lidIntentController.intent == nil {
            if !deferTerminalRecovery(issue) {
                controlWanted = false
                presentFailure(issue)
            }
        }
        catch {
            if !isStopping && controlWanted && lifecycleInterrupted {
                deferLifecycleRecovery(error, token: interruptedToken)
            } else {
                pendingLifecycleRecovery = nil
                lidIntentController.block(); self.presentFailure(error); controlWanted = false
            }
        }
    }
    private var terminalOwner: UUID? {
        demo ? recoveryEnvironment?.ownedTerminalToken() : device.ownedFadeRecoveryToken
    }

    private var terminalIntentActive: Bool {
        enabled && controlling && !isStopping && !controlOffPending && !ambientChangeInProgress &&
            !keepClosed && lidIntentController.intent == nil && watcher == nil &&
            !lidCleanupInProgress && !lidStopPending && !lidStopFailed &&
            !lidStopper.hasOutstandingFilesystemWork && !lidNeedsRecovery
    }

    private func deferTerminalRecovery(_ issue: FadeTerminalObservationError) -> Bool {
        guard (controlWanted || repairResumeAllowed), terminalIntentActive,
              !automaticRecoveryPending, !automaticStartupPending, hardwareFailure == nil,
              let token = terminalOwner,
              let retry = TerminalRecovery(token: token, failure: issue, now: recoveryClock()) else { return false }
        terminalRecovery = retry
        restorationUnconfirmed = true
        controlWanted = false
        reconnecting = true
        resetActivity()
        setHardwareResult(nil)
        logoObservation.invalidate()
        musicHardwareReady = false
        if audioRunning || audioStarting { stopAudio() }
        synchronizeTouch()
        synchronizeTyping()
        recoveryLogger.notice("Terminal observation pending. Reason \(String(describing: issue), privacy: .public), budget \(retry.remaining).")
        configureTimer()
        return true
    }

    private func cancelTerminalRecovery() {
        guard terminalRecovery != nil else { return }
        terminalRecovery = nil
        reconnecting = false
        controlWanted = false
        // Leave the failed-restore latch and journal intact for explicit repair.
    }

    private func checkTerminalRecovery() {
        guard var retry = terminalRecovery, !hardwareOperationInProgress else { return }
        func stop(_ failure: Error) {
            cancelTerminalRecovery()
            hardwareFailure = failure.localizedDescription
            recoveryLogger.error("Terminal verification stopped with \(retry.remaining) checks left. Manual recovery is required.")
        }
        guard terminalIntentActive, terminalOwner == retry.token else {
            stop(retry.failure)
            return
        }
        let lidOpen = demo ? !cachedLid : RuntimeServices.physicalLidClosed == false
        if !demo {
            // The ordinary sampler runs only after this recovery gate.
            // Never carry a cached pre-sleep lock into an unlocked session.
            cachedLocked = !LidResumeSafety.sessionUnlocked()
            competingController = device.competingApp
        }
        let display = readDisplayPause()
        let paused = systemSleeping || screenSleeping || !consoleActive || display != false || !lidOpen || cachedLocked
        switch retry.decision(at: recoveryClock(), paused: paused) {
        case .expired: stop(retry.failure); return
        case .wait: terminalRecovery = retry; return
        case .check: terminalRecovery = retry
        }
        func eligible() -> Bool {
            terminalRecovery?.token == retry.token && terminalOwner == retry.token && terminalIntentActive &&
                recoveryHardwareAvailable && !systemSleeping && !screenSleeping && consoleActive &&
                readDisplayPause() == false && (demo ? !cachedLid && !cachedLocked : RuntimeServices.physicalLidClosed == false) &&
                framePause(for: mode, allowClosed: false, displayPaused: false) == nil
        }
        var finished = false
        do {
            if eligible() {
                try withHardwareRecovery {
                    if demo {
                        finished = try recoveryEnvironment?.finishTerminalRecovery?(retry.token, eligible) ?? false
                    } else {
                        finished = try device.finishTerminalRecovery(token: retry.token, eligible: eligible)
                    }
                }
            }
        } catch {
            if terminalRecovery != nil { stop(error) }
            return
        }
        guard terminalRecovery != nil else { return } // Off or quit during observation.
        guard finished else {
            if retry.remaining == 0 { stop(retry.failure) }
            return
        }
        controlling = false
        guard !logoNeedsRecovery, finishPowerRecovery({}), !lidNeedsRecovery else {
            stop(retry.failure)
            return
        }
        terminalRecovery = nil
        restorationUnconfirmed = false
        reconnecting = false
        hardwareFailure = nil
        if error == retry.failure.localizedDescription { error = nil }
        guard enabled, !isStopping, !controlOffPending, canReconnectLight else { return }
        savedLidRecoveryAllowed = true
        freshAdmission = StartupLogoProbe(at: recoveryClock(), immediate: true)
        controlWanted = true
        lastSourceSample = -Double.infinity
        logoObservation.invalidate()
        recoveryLogger.notice("Terminal verification succeeded with \(retry.remaining) checks left. Rechecking the current request.")
        // A new ordinary tick must re-evaluate all policy and the latest
        // mode/brightness. Never reuse an output captured before the wait.
        requestFrame()
    }

    private var ownedAutomaticRecoveryToken: UUID? {
        automaticRecoveryStartupEnvironment?.ownedToken() ?? (demo ? nil : device.ownedFadeRecoveryToken)
    }
    private func deferLifecycleRecovery(_ failure: Error, token capturedToken: UUID? = nil) {
        guard pendingLifecycleRecovery == nil else { return }
        if let recovery = selectedAutomaticRecovery,
           let token = capturedToken ?? ownedAutomaticRecoveryToken,
           let intent = lidIntentController.intent, !intent.blocked {
            do {
                // The original interrupted cleanup was not a retry. Persist
                // its exact owned token before scheduling the first retry.
                try recovery.begin(token: token, reason: .lifecycle)
                pendingLifecycleRecovery = .init(retryAt: 0, message: failure.localizedDescription,
                                                  sessionToken: token, intentID: intent.id)
                reconnecting = true
                notice = "Backlit will verify cleanup and reconnect when your Mac is awake."
                setHardwareResult(nil); musicHardwareReady = false
                if audioRunning || audioStarting { stopAudio() }
                return
            } catch {
                hardwareFailure = error.localizedDescription; self.presentFailure(error)
                lidIntentController.block(); controlWanted = false
                return
            }
        }
        guard lidIntentController.block(reason: .interruptedCleanup) else {
            hardwareFailure = "The closed-lid recovery choice could not be saved. Restore your light before retrying."
            controlWanted = false; return
        }
        let attempts = lidIntentController.intent?.pause?.attempts ?? 0
        pendingLifecycleRecovery = .init(attempts: attempts, retryAt: recoveryClock() + 0.5, message: failure.localizedDescription)
        reconnecting = true
        recoveryLogger.notice("Owned light cleanup was interrupted; waiting for a safe awake session before retrying.")
        // Keep mode, power and closed-lid intent. No effects resume until the
        // same owned session's restoration has been positively verified.
        notice = "Backlit will reconnect when your Mac is awake and unlocked."
        if error == failure.localizedDescription { error = nil }
        setHardwareResult(nil); musicHardwareReady = false
        if audioRunning || audioStarting { stopAudio() }
    }
    private func resumeAfterLifecycleRecovery() -> Bool {
        guard var pending = pendingLifecycleRecovery else { return true }
        guard controlWanted, !isStopping, !lifecycleInterrupted, !hardwareOperationInProgress,
              !lidCleanupInProgress, !lidStopPending, !lidStopFailed, pausedReason == nil else { return false }
        if let token = pending.sessionToken {
            return resumeTokenBoundLifecycleRecovery(pending, token: token)
        }
        let now = recoveryClock()
        guard now.isFinite, now >= pending.retryAt else { return false }
        guard pending.attempts < LidSavedPause.attemptLimit else {
            pendingLifecycleRecovery = nil; reconnecting = false
            lidIntentController.block(); controlWanted = false
            return false
        }
        pending.attempts += 1
        do { try lidIntentController.recordCleanupAttempt(clock: currentLidIntentEnvironment().clock()) }
        catch {
            pendingLifecycleRecovery = nil; reconnecting = false
            hardwareFailure = error.localizedDescription; controlWanted = false
            return false
        }
        recoveryLogger.notice("Retrying verified light cleanup, attempt \(pending.attempts).")
        pendingLifecycleRecovery = pending
        do {
            try restoreOwnedHardware()
            // A successful existing restore callback is not qualified native
            // handback. Preserve any saved pause, its timer and retry history.
            pendingLifecycleRecovery = nil
            reconnecting = false
            if lidIntentController.intent?.savedPause?.needsQualifiedHandback == true {
                recoveryLogger.notice("Cleanup returned, but saved closed-lid handback remains unconfirmed.")
            } else {
                recoveryLogger.notice("Owned cleanup verified; reconnecting the requested light behavior.")
            }
            if error == pending.message { error = nil }
            notice = lidIntentController.intent?.savedPause?.needsQualifiedHandback == true ? LidSavedPause.unconfirmedStatus : nil
            // Restoration can pump Off, brightness, mode or lifecycle changes.
            // The queued next frame recomputes all policy/output; never apply
            // the value calculated before the restore callback returned.
            return false
        } catch {
            guard controlWanted, !isStopping else {
                pendingLifecycleRecovery = nil; reconnecting = false
                return false
            }
            if pending.attempts < 3 {
                pending.retryAt = now + pow(2, Double(pending.attempts - 1))
                pendingLifecycleRecovery = pending
            } else {
                pendingLifecycleRecovery = nil
                reconnecting = false
                recoveryLogger.error("Automatic cleanup retry limit reached; keeping recovery and stopping light control.")
                hardwareFailure = error.localizedDescription; self.presentFailure(error)
                lidIntentController.block(); controlWanted = false
            }
            return false
        }
    }
    private func resumeTokenBoundLifecycleRecovery(_ pending: PendingLifecycleRecovery, token: UUID) -> Bool {
        guard let recovery = selectedAutomaticRecovery, savedLidRecoveryAllowed, enabled,
              lidIntentController.intent?.id == pending.intentID,
              lidIntentController.intent?.blocked == false, !lidNeedsRecovery else { return false }
        do {
            guard try recovery.cleanupReady() else { return false }
            try restoreOwnedHardware(expectedFadeToken: token)
            guard controlWanted, savedLidRecoveryAllowed, enabled, !isStopping, !controlOffPending,
                  lidIntentController.intent?.id == pending.intentID,
                  lidIntentController.intent?.blocked == false else {
                pendingLifecycleRecovery = nil; reconnecting = false; controlWanted = false
                return false
            }
            try recovery.verified(token: token)
            pendingLifecycleRecovery = nil; reconnecting = false
            if error == pending.message { error = nil }
            notice = "Light cleanup verified. Reconnecting automatically."
            // Recompute policy/output on the next frame. The coordinator still
            // consumes the durable admission before creating its replacement.
            return false
        } catch {
            guard controlWanted, savedLidRecoveryAllowed, enabled, !isStopping,
                  lidIntentController.intent?.id == pending.intentID else { return false }
            do {
                // Charge the next bounded cleanup attempt before waiting for
                // its deadline. Relaunch cannot replenish this durable budget.
                try recovery.begin(token: token, reason: .lifecycle)
            } catch {
                pendingLifecycleRecovery = nil; reconnecting = false
                hardwareFailure = error.localizedDescription; self.presentFailure(error)
                lidIntentController.block(); controlWanted = false
            }
            return false
        }
    }
    private func restoreOwnedHardware(expectedFadeToken: UUID? = nil) throws {
        let restored = try withHardwareRecovery {
            if let hardwareRestore { try hardwareRestore() }
            else { try device.restore(expectedFadeToken: expectedFadeToken) }
            logoObservation.invalidate()
            controlling = false
        }
        guard restored else { throw RuntimeServices.failure("Light recovery is still in progress.") }
    }
    @discardableResult func restore() -> Bool {
        // A preview must supply every native action before testing this path.
        let isolated = demo && recoveryEnvironment != nil && hardwareRestore != nil && hardwareApply != nil
        guard (!demo || isolated), !hardwareOperationInProgress, terminalRecovery == nil else { return false }
        freshAdmission = nil
        pendingLifecycleRecovery = nil
        savedLidRecoveryAllowed = false
        reconnecting = false
        controlWanted = false
        musicHardwareReady = false
        if audioRunning || audioStarting { stopAudio() }
        if lidStopPending || watcher?.isRunning == true {
            stopLid(); notice = "Closed-lid cleanup is in progress. Retry Restore Light when it finishes."; return false
        }
        var restored = false
        do {
            try withHardwareRecovery {
                // A failed/refused later stage cannot be mistaken for success
                // merely because the first stage retired its own journal.
                restorationUnconfirmed = true
                if isolated, let hardwareRestore { try hardwareRestore() }
                else { try device.restore() }
                controlling = false
                let forcePowerRestore = watcher != nil
                guard try finishPowerRecovery({
                    if isolated, let recoveryEnvironment { try recoveryEnvironment.repairLid(forcePowerRestore) }
                    else { try RuntimeServices.repairLid(forcePowerRestore: forcePowerRestore) }
                }), !logoNeedsRecovery, !lidNeedsRecovery else {
                    throw RuntimeServices.failure("Light or lid recovery remains unconfirmed. Recovery was retained.")
                }
                restorationUnconfirmed = false
                hardwareFailure = nil
                if lidIntentController.intent?.savedPause?.needsQualifiedHandback == true {
                    notice = "Restoration was requested. Native handback remains unconfirmed, so the saved closed-lid choice stays paused."
                    return
                } else if lidIntentController.intent?.blocked == true {
                    lidIntentController.block(detail: "Your light was restored. Turn closed-lid lighting off and on to retry.")
                }
                notice = "The saved logo and lid settings were restored."
                restored = true
            }
        }
        catch let issue as FadeTerminalObservationError where repairResumeAllowed && lidIntentController.intent == nil {
            if !deferTerminalRecovery(issue) { presentFailure(issue) }
        }
        catch { self.presentFailure(error); controlWanted = false }
        return restored && !recoveryBlocksAdmission && !lidStopPending && !lidStopper.hasOutstandingFilesystemWork
    }
    /// Owned journals exist during healthy operation too. Readiness therefore
    /// requires an applied frame, not a waiting helper or a safely paused fade.
    /// A frame that has issued its command and is waiting to observe the
    /// output is still owned, healthy hardware. In Music that happens on
    /// every beat that crosses zero. Treating each such frame as "not ready"
    /// stopped capture, which silenced the audio, which made the next frame
    /// ready again: capture restarted about twice a second. Readiness earned
    /// by an applied frame is therefore kept across brief waits. A wait that
    /// persists, a pause, an error or a recovery still withdraws it.
    static let musicReadinessGrace = 2.0
    private var lastMusicReadyFrame: Double?
    func updateMusicHardwareReadiness(_ operation: () throws -> FadeApplyResult) rethrows {
        let wasReady = musicHardwareReady
        musicHardwareReady = false
        defer { if lastHardwareResult != .applied { invalidateLightReadyNotice() } }
        let result: FadeApplyResult
        do { result = try operation() }
        catch { setHardwareResult(nil); throw error }
        setHardwareResult(result)
        let now = recoveryClock()
        switch result {
        case .applied:
            musicHardwareReady = true; lastMusicReadyFrame = now
        case .waiting:
            if wasReady, let last = lastMusicReadyFrame, now.isFinite, now >= last,
               now - last <= Self.musicReadinessGrace { musicHardwareReady = true }
            else { lastMusicReadyFrame = nil }
        case .paused:
            lastMusicReadyFrame = nil
        }
    }
    var musicCaptureAllowed: Bool {
        let observed = musicCaptureObservation?() ?? .init(deviceAvailable: device.available,
                                                         locked: cachedLocked, lidClosed: cachedLid)
        let allowedClosed = keepClosed && observed.lidClosed
        return lifecycleAllowsFrames && controlWanted && controlling &&
            musicHardwareReady && observed.deviceAvailable && !observed.locked &&
            mode == .music && enabled && pausedReason == nil && !systemSleeping && consoleActive &&
            (!screenSleeping || allowedClosed)
    }
    private func synchronizeMusicCapture() {
        switch MusicCapturePolicy.action(mode: mode, enabled: enabled, eligible: musicCaptureAllowed,
            preview: demo, failed: audioPermissionHelp, active: audioRunning || audioStarting) {
        case .start: startAudio()
        case .stop: stopAudio()
        case .none: break
        }
    }
    private func clearAudioFailure() {
        if let audioCaptureError, error == audioCaptureError { error = nil }
        audioCaptureError = nil; audioPermissionHelp = false
    }
    func startAudio() {
        if demo { notice = "Preview uses a sample waveform. Live system audio is never started in preview."; return }
        guard musicCaptureAllowed, !audioStarting, !audioRunning, !audioStopping else { return }
        clearAudioFailure()
        audioSession.requestStart()
    }
    func openAudioPrivacy() {
        NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
    func stopAudio() {
        musicResponse.reset()
        audioSession.requestStop()
        audioRunning = false; audioStarting = false
        requestFrame()
    }
    private func resumeAudioAfterInterruption() {
        guard audioSession.hasResumeIntent else { return }
        // Refresh sleep/lock/session policy before considering the saved intent.
        lastSourceSample = -Double.infinity
        tick()
        audioSession.resumeAfterInterruption(consented: audioConsent)
    }
    func setLidDuration(mode: LidDurationMode? = nil, amount: Int? = nil, unit: LidDurationUnit? = nil) {
        guard canEditLidDuration else { return }
        lidSessionDuration = LidSessionDuration(mode: mode ?? lidSessionDuration.mode,
            amount: amount ?? lidSessionDuration.amount, unit: unit ?? lidSessionDuration.unit)
    }
    func setLid(_ enabled: Bool) {
        // Off withdraws future resume intent even if a hardware operation is
        // currently pumping callbacks. Cleanup begins once that batch returns.
        if !enabled {
            cancelPendingAutomaticRecovery(includeConfirmed: true)
            savedLidRecoveryAllowed = false
            lidIntentController.disable(); lidRequested = false; lidPreferenceStatus = "Off"
            lidOffPending = true
            stopLid(); requestFrame(); return
        }
        guard !hardwareOperationInProgress, !isStopping else { notice = "Light recovery is still in progress."; return }
        guard !demo || hardwareApply != nil else { notice = "Closed-lid operation is unavailable in isolated preview."; return }
        if lidCleanupInProgress && lidStopPending {
            // Off starts asynchronous verified cleanup. A quick On changes
            // future intent only; the old helper still has to finish safely.
            // The existing completion path blocks this intent on any failure.
            do {
                try lidIntentController.enable(duration: lidSessionDuration, environment: currentLidIntentEnvironment())
                try clearAutomaticRecoveryAfterExplicitAction()
                savedLidRecoveryAllowed = true; lidRequested = true
                lidPreferenceStatus = "Cleaning up. Your choice is remembered."
            } catch {
                lidRequested = lidIntentController.intent != nil
                self.presentFailure(error)
                lidPreferenceStatus = "Paused after an error. Restore your light before retrying."
            }
            return
        }
        guard !lidCleanupInProgress, watcher == nil, !lidStopPending, !lidStopper.hasOutstandingFilesystemWork else {
            error = "Finish the previous closed-lid session cleanup before starting another."; return
        }
        do {
            savedLidRecoveryAllowed = true
            try lidIntentController.enable(duration: lidSessionDuration, environment: currentLidIntentEnvironment())
                try clearAutomaticRecoveryAfterExplicitAction()
            lidRequested = true
            // A saved fault can prevent startup ownership. After an explicit
            // Off/On retry clears that choice, do not wait forever for ownership
            // that this model never reacquires. Existing recovery and Off/Quit
            // gates must be clear before reconnecting the enabled light.
            if self.enabled, savedLidRecoveryAllowed, !controlWanted, !isStopping,
               !controlOffPending, hardwareFailure == nil, canReconnectLight {
                setControl(true)
            }
            synchronizeLidIntent(force: true)
        } catch {
            lidRequested = lidIntentController.intent != nil; self.presentFailure(error)
            lidPreferenceStatus = "Paused after an error. Restore your light before retrying."
        }
    }
    private var selectedAutomaticRecovery: AutomaticFadeRecovery? {
        if let environment = automaticRecoveryStartupEnvironment { return environment.recovery }
        return demo ? nil : device.automaticRecovery
    }
    private func cancelPendingAutomaticRecovery(includeConfirmed: Bool = false) {
        guard let recovery = selectedAutomaticRecovery else { return }
        do {
            if let record = try recovery.store.snapshot(), includeConfirmed || record.phase != .outputConfirmed {
                try recovery.store.cancelPending()
            }
        } catch { restorationUnconfirmed = true; self.presentFailure(error) }
    }
    private func clearAutomaticRecoveryAfterExplicitAction() throws {
        try selectedAutomaticRecovery?.clearAfterExplicitRecovery()
        automaticStartupChecked = true
        automaticStartupPending = false
    }

    /// Only new typed records can enter this path. Old generic hard faults
    /// remain manual; independent lid/power recovery must already be complete.
    private func recoverAutomaticStartupIfNeeded() -> Bool {
        guard !automaticStartupChecked else { return true }
        guard !automaticStartupInProgress, !hardwareOperationInProgress else { return false }
        if demo && automaticRecoveryStartupEnvironment == nil { automaticStartupChecked = true; return true }
        let recovery = automaticRecoveryStartupEnvironment?.recovery ?? device.automaticRecovery
        do {
            guard let savedRecovery = try recovery.store.snapshot() else { automaticStartupChecked = true; return true }
            if lidIntentController.intent == nil, savedRecovery.phase == .cancelled,
               !logoNeedsRecovery, !lidNeedsRecovery {
                automaticStartupInProgress = true
                defer { automaticStartupInProgress = false }
                try recovery.retireWithdrawal(savedRecovery)
                automaticStartupChecked = true
                return true
            }
            if savedRecovery.phase == .outputConfirmed && (logoNeedsRecovery || lidNeedsRecovery) {
                throw AutomaticRecoveryStore.Failure.unverified
            }
            // A confirmed session can have been quit with power Off. Only a
            // verified continuation may run its ordinary zero frame. Keep the
            // same timer, session, journal and reentrancy gates as saved On.
            let savedOff = !enabled && savedRecovery.phase == .outputConfirmed &&
                (controlWanted || automaticStartupPending) && canReconnectLight
            controlWanted = false
            guard enabled || savedOff, savedLidRecoveryAllowed, !isStopping, !controlOffPending,
                  !lidCleanupInProgress, !lidStopPending, !lidStopFailed,
                  !lidStopper.hasOutstandingFilesystemWork, watcher == nil,
                  let intent = lidIntentController.intent, !intent.blocked else { automaticStartupPending = false; return false }
            if !automaticStartupPending { automaticStartupPending = true }
            func eligible() -> Bool {
                guard self.enabled == !savedOff, self.savedLidRecoveryAllowed, !self.isStopping, !self.controlOffPending,
                      !self.systemSleeping, self.consoleActive, !self.lidNeedsRecovery,
                      self.lidIntentController.intent?.id == intent.id,
                      self.lidIntentController.intent?.blocked == false else { return false }
                if let environment = self.automaticRecoveryStartupEnvironment { return environment.eligible() }
                guard !RuntimeServices.locked, let clock = LidContinuousClock.live(),
                      let closed = RuntimeServices.physicalLidClosed else { return false }
                let checkpoint = self.currentLidIntentEnvironment().checkpoints.read(intent.id)
                if case .ready = LidIntentPolicy.timer(intent: intent, checkpoint: checkpoint, clock: clock, closed: closed) { return true }
                return false
            }
            guard eligible() else { return false }
            automaticStartupInProgress = true
            defer { automaticStartupInProgress = false }
            let ready = try recovery.prepareStartup(eligible: eligible) { token in
                if let environment = self.automaticRecoveryStartupEnvironment {
                    _ = try self.withHardwareRecovery { try environment.restore(token) }
                } else {
                    let fade = FadeRecoveryStore(directory: AgentBridge.directory)
                    guard !self.lidNeedsRecovery, try fade.permitsRecovery(of: token) else { throw AutomaticRecoveryStore.Failure.unverified }
                    _ = try self.withHardwareRecovery { try self.device.restore(expectedFadeToken: token) }
                    guard try fade.verifiedRetirement(token: token) else { throw AutomaticRecoveryStore.Failure.unverified }
                }
            }
            guard ready, eligible(), !logoNeedsRecovery, !recoveryBlocksAdmission else { return false }
            automaticStartupChecked = true
            automaticStartupPending = false
            controlWanted = true
            notice = "Previous light cleanup verified. Reconnecting automatically."
            return true
        } catch {
            automaticStartupChecked = true
            automaticStartupPending = false
            controlWanted = false; restorationUnconfirmed = true
            hardwareFailure = error.localizedDescription; self.presentFailure(error)
            return false
        }
    }

    private func recoverSavedLidPause() {
        // No production handback provider has been qualified. Journal absence
        // and stable native caches cannot rule out retained synthetic overrides
        // or late requests. Keep the choice/budget untouched, without probing.
        // Only isolated fixtures exercise the future bounded admission logic.
        guard let supplied = lidPauseRecoveryEnvironment,
              supplied.available(inPreview: demo) else { return }
        guard savedLidRecoveryAllowed, !savedLidCheckInProgress, enabled, !isStopping,
              !controlling, watcher == nil, !automaticRecoveryPending,
              !hardwareOperationInProgress, !lidCleanupInProgress, !lidStopPending,
              !lidStopFailed, !lidStopper.hasOutstandingFilesystemWork,
              lidIntentController.intent?.savedPause?.canRetry == true else { return }
        savedLidCheckInProgress = true
        defer { savedLidCheckInProgress = false }
        let environment = LidPauseRecoveryEnvironment(clock: supplied.clock, eligible: { [weak self] in
            guard let self, self.savedLidRecoveryAllowed, self.enabled, !self.isStopping,
                  !self.systemSleeping, self.consoleActive else { return false }
            return supplied.eligible()
        }, verify: supplied.verify, allowsAutomaticClearance: true)
        guard let clock = environment.clock(),
              let pause = lidIntentController.intent?.savedPause,
              pause.hasImpossibleBackoff(clock: clock) ||
                (pause.ready(clock: clock) && environment.eligible()) else { return }
        do {
            try withHardwareRecovery {
                if try lidIntentController.recoverSavedPause(environment: environment) {
                    controlWanted = true
                    lidPreferenceStatus = "Previous session verified. Reconnecting your remembered choice."
                }
            }
        } catch {
            lidIntentController.block(detail: "The saved safety check could not be recorded. Restore your light before retrying.")
            self.presentFailure(error)
        }
    }
    private func currentLidIntentEnvironment() -> LidIntentEnvironment {
        if let lidIntentEnvironment { return lidIntentEnvironment }
        return LidIntentEnvironment(clock: { LidContinuousClock.live() }, closed: { RuntimeServices.physicalLidClosed }, safety: { [weak self] in
            let power = RuntimeServices.batterySnapshot()
            let closed = RuntimeServices.physicalLidClosed
            return LidResumeSafety(preview: self?.demo != false, enabled: self?.enabled == true,
                owned: self?.controlWanted == true && self?.controlling == true && self?.device.available == true &&
                    (self?.watcher != nil || self?.lastHardwareResult == .applied || self?.lastHardwareResult == .paused),
                cleanupClear: self?.hardwareOperationInProgress == false && self?.lidCleanupInProgress == false &&
                    self?.lidStopPending == false && self?.lidStopFailed == false &&
                    (self?.watcher != nil || !LidWatcherStopper.journalNeedsRecovery(AgentBridge.directory.appendingPathComponent("lid-recovery.json"))),
                awake: self?.systemSleeping == false && self?.consoleActive == true && (closed == true || self?.screenSleeping == false),
                unlocked: LidResumeSafety.sessionUnlocked(), externalPower: power?.externalPower == true,
                battery: power?.level, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, thermal: ProcessInfo.processInfo.thermalState)
        }, checkpoints: .init(directory: AgentBridge.directory), start: { intent, lease in
            guard let parent = FadeProcessIdentity.read(getpid()), parent.seconds > 0,
                  parent.microseconds < 1_000_000 else {
                throw RuntimeServices.failure("The closed-lid parent process could not be verified.")
            }
            try FileManager.default.createDirectory(at: lease.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: lease, options: .atomic)
            let process = Process(); process.executableURL = Bundle.main.executableURL
            process.arguments = ["--watch-lid", String(parent.pid), lease.path, String(intent.durationSeconds), intent.id.uuidString,
                                 "--parent-start", String(parent.seconds), String(parent.microseconds)]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            do { try process.run(); return process }
            catch { try? FileManager.default.removeItem(at: lease); throw error }
        })
    }
    func synchronizeLidIntent(force: Bool = false, preflightOnly: Bool = false) {
        guard !hardwareOperationInProgress else { return }
        let intent = lidIntentController.intent
        if lidRequested && intent == nil { lidOffPending = true }
        if lidRequested != (intent != nil) { lidRequested = intent != nil }
        if intent == nil {
            if lidPreferenceStatus != "Off" { lidPreferenceStatus = "Off" }
            if lidOffPending { stopLid() }
            return
        }
        guard !demo || hardwareApply != nil else { lidPreferenceStatus = "Remembered. Preview never starts a closed-lid session."; return }
        guard !isStopping, !lidCleanupInProgress, !lidStopPending else { return }
        let environment = currentLidIntentEnvironment()
        let now = environment.clock()?.seconds ?? ProcessInfo.processInfo.systemUptime
        guard force || now < lastLidIntentCheck || now - lastLidIntentCheck >= 1 else { return }
        if let intent, watcher != nil {
            lastLidIntentCheck = now
            guard !intent.blocked else { lidPreferenceStatus = "Paused after an error. Turn “Keep logo on with lid closed” off and on after recovery."; stopLid(); return }
            guard environment.safety().eligible else {
                lidPreferenceStatus = "Remembered. Paused for your Mac’s safety settings."
                stopLid(); return
            }
            let closed = environment.closed()
            let checkpoint = environment.checkpoints.read(intent.id), clock = environment.clock()
            switch LidIntentPolicy.timer(intent: intent, checkpoint: checkpoint, clock: clock, closed: closed) {
            case .expired:
                lidPreferenceStatus = "Timer finished. Reopen the lid to begin another timed session."; stopLid()
            case .needsOpen:
                lidPreferenceStatus = "Remembered. Open the lid before starting another timed session."
                // An active helper may be between its observed open and first
                // closed poll. It must write the deadline before granting light.
                if !(clock.map { checkpoint?.valid(for: intent, clock: $0) == true && checkpoint?.closedAt == nil } ?? false) { stopLid() }
            case .unavailable:
                lidPreferenceStatus = "Remembered. Waiting for a verified lid and timer state."; stopLid()
            case .ready:
                lidPreferenceStatus = closed == false ? "Ready for the next lid closure." :
                    (ClosedEffectSession.permitted() ? "Active. Safety limits still apply." : "Waiting for closed-lid safety checks.")
            }
            return
        }
        guard !preflightOnly else { return }
        lastLidIntentCheck = now
        do {
            switch try lidIntentController.resume(environment: environment) {
            case .off: lidRequested = lidIntentController.intent != nil; lidPreferenceStatus = "Off"
            case let .paused(message): lidPreferenceStatus = message
            case let .started(started, process, lease):
                guard adoptLidWatcher(process, lease: lease) else { throw RuntimeServices.failure("The closed-lid helper could not be adopted.") }
                if lidIntentController.intent?.id != started.id { stopLid() }
                else { lidPreferenceStatus = "Starting closed-lid safety checks…" }
            }
        } catch { lidIntentController.block(); self.presentFailure(error); lidPreferenceStatus = "Paused after an error. Restore your light before retrying." }
    }
    func setPreviewLidSleep(_ sleeping: Bool) {
        guard demo else { return }
        screenSleeping = sleeping
    }
    /// Retain one owned helper until its exit and recovery record are checked.
    @discardableResult func adoptLidWatcher(_ process: any LidWatcherProcess, lease: URL) -> Bool {
        guard !hardwareOperationInProgress, watcher == nil, !lidStopPending, !lidStopper.hasOutstandingFilesystemWork else { return false }
        watcher = process; self.lease = lease; keepClosed = true; lidStopFailed = false
        return true
    }
    func stopLid() {
        guard !hardwareOperationInProgress else { return }
        lidOffPending = false
        keepClosed = false
        guard let watcher, !lidStopPending else { return }
        // Stop producing frames before revoking the helper's permission. The
        // fade watchdog and this process must not race ordinary animation.
        lidCleanupInProgress = true
        if lidRequested { lidPreferenceStatus = "Cleaning up. Your choice is remembered." }
        musicHardwareReady = false
        synchronizeTouch(); synchronizeTyping(); stopAudio(); timer?.invalidate()
        if lidStopper.requestStop(process: watcher, lease: lease,
            journal: AgentBridge.directory.appendingPathComponent("lid-recovery.json")) {
            lidStopPending = true; lidStopFailed = false
        } else {
            lidCleanupInProgress = false
            synchronizeTouch(); synchronizeTyping(); configureTimer(); requestFrame()
        }
    }
    /// Only an explicit successful power repair can retire a failed helper.
    /// The caller must successfully restore the power override, not merely delete a file.
    @discardableResult func completePowerRecovery(_ repair: () throws -> Void) rethrows -> Bool {
        guard !hardwareOperationInProgress else { return false }
        return try finishPowerRecovery(repair)
    }
    private func finishPowerRecovery(_ repair: () throws -> Void) rethrows -> Bool {
        guard !lidStopPending, !lidStopper.hasOutstandingFilesystemWork, watcher?.isRunning != true else { return false }
        try repair()
        // A successful call without fresh journal absence is not handback.
        guard !lidNeedsRecovery else { return false }
        watcher = nil; lease = nil; lidStopFailed = false
        return true
    }
    func setAmbient(_ enabled: Bool) {
        guard !ambientChangeInProgress, !hardwareOperationInProgress, !savedLidCheckInProgress, !isStopping else {
            notice = "Light recovery is still in progress."; return
        }
        // Fixtures must replace both hardware operations as well as authorization.
        let isolated = demo && ambientAuthorization != nil && hardwareRestore != nil && hardwareApply != nil
        guard isolated || (!demo && device.available) else { error = "A compatible live Mac is required."; return }
        if !isolated, let app = device.competingApp { presentError(.competingApp(app: app)); return }
        guard watcher == nil, !lidStopPending, !lidCleanupInProgress, !lidStopFailed,
              !lidStopper.hasOutstandingFilesystemWork else {
            notice = "Turn off closed-lid lighting and finish its cleanup before changing ambient limits."; return
        }
        let resume = controlWanted
        ambientChangeInProgress = true; ambientResumeAllowed = true
        defer { ambientChangeInProgress = false; ambientAuthorizationInProgress = false; requestFrame() }
        controlWanted = false
        releaseHardware()
        guard ambientCleanupSafe(isolated: isolated), ambientResumeAllowed else {
            if error == nil { error = "Restore your light before changing ambient limits." }
            return
        }
        // The authorization dialog pumps the run loop. Block frames, duplicate
        // prompts and recovery while it is open, but retain new Off/Quit intent.
        ambientAuthorizationInProgress = true
        var mayResume = false
        do {
            try (ambientAuthorization ?? RuntimeServices.authorizedAmbient)(enabled)
            ambientUnlocked = enabled; defaults.set(enabled,forKey:"ambientUnlocked")
            // The helper restarts corebrightnessd. The pre-dialog client belongs
            // to the old service and must not be reused for the next session.
            // Keep callbacks gated until a fresh read-only connection is ready.
            if isolated { try ambientReconnect?() }
            else { try device.reconnectAfterAmbientChange() }
            mayResume = true
        } catch AmbientAuthorizationFailure.cancelled {
            notice = "Ambient brightness limits were not changed."
            mayResume = true
        } catch {
            // A helper failure may follow a partial privileged write. Unlike
            // cancellation, it is not evidence that the old state is intact.
            self.presentFailure(error)
        }
        // Discard any ownership request made by a callback inside the dialog.
        // Only the captured intent and the cancellation/cleanup gates may resume.
        controlWanted = false
        ambientAuthorizationInProgress = false
        if mayResume && resume && ambientResumeAllowed && ambientCleanupSafe(isolated: isolated) {
            setControl(true)
        }
    }
    private func ambientCleanupSafe(isolated: Bool) -> Bool {
        !controlling && !recoveryBlocksAdmission && !ownedLidAwaitingCleanup && !hardwareRecoveryInProgress && !hardwareApplyInProgress &&
            !lidCleanupInProgress && !lidStopPending && !lidStopFailed && watcher == nil &&
            !lidStopper.hasOutstandingFilesystemWork && !automaticRecoveryPending &&
            !isStopping && !controlOffPending && hardwareFailure == nil &&
            lidIntentController.intent?.blocked != true && (isolated || !device.needsRecovery)
    }
    var loginEnabled: Bool { !demo && SMAppService.mainApp.status == .enabled }
    func setLogin(_ value: Bool) {
        guard !demo else { return }
        do { if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; objectWillChange.send() }
        catch { self.presentFailure(error) }
    }
    func connectAgent(_ agent: CodingAgent, _ enabled: Bool) {
        guard !demo else { notice = "Connections are disabled in isolated preview."; return }
        do { try AgentBridge.connect(agent,enabled:enabled); notice = enabled ? (agent == .codex ? "Hooks saved. Review and trust them in Codex Settings → Hooks, then start a new session." : "Hooks saved. Review your agent settings, then start a new Claude Code session.") : "Backlit's hooks were removed. Existing hooks were preserved."; objectWillChange.send() }
        catch { self.presentFailure(error) }
    }
    func chooseFolder(_ agent: CodingAgent) {
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let folder = panel.url { defaults.set(folder.path,forKey:"agent.folder."+agent.rawValue); objectWillChange.send() }
    }
    private func resumeSavedBridge() {
        guard !demo else { return }
        bridgeStartup.invalidate()
        let enabled = defaults.bool(forKey: "bridge.enabled")
        let lan = defaults.bool(forKey: "bridge.lan")
        let access = mcpAccess
        bridgeLAN = lan
        pendingHomeAssistantResume = enabled
        guard enabled || access != .off else { return }
        // An existing Keychain ACL may wait on Security after a signing change,
        // even with interaction disabled. Keep UI, lighting and Quit responsive.
        bridgeStartup.begin(enabled: enabled, access: access, lan: lan) { [weak self] result, latestLAN in
            guard let self else { return }
            self.applyBridgeSetup(result, lan: latestLAN)
            self.pendingHomeAssistantResume = false
        }
    }

    func configureBridgeLAN(_ lan: Bool) {
        guard !demo else { notice = "Network sharing is disabled in isolated preview."; return }
        if bridgeStartup.updateLAN(lan) {
            bridgeLAN = lan
            defaults.set(lan, forKey: "bridge.lan")
        } else {
            configureBridge(enabled: bridgeRequested, lan: lan)
        }
    }

    func configureBridge(enabled: Bool, lan: Bool, credentialIntent: BridgeCredentialIntent = .deliberateSetup) {
        guard !demo else { notice = "Network sharing is disabled in isolated preview."; return }
        if !enabled && bridgeStartup.isPending {
            // Explicit Off wins immediately. Any still-enabled MCP scope gets
            // a new noninteractive read; the old HA result can never bind.
            bridge.stop(); bridgeEnabled = false; bridgeStatus = "Not connected"
            defaults.set(false, forKey: "bridge.enabled"); defaults.set(lan, forKey: "bridge.lan")
            resumeSavedBridge()
            return
        }
        bridgeStartup.invalidate()
        pendingHomeAssistantResume = false
        bridge.stop(); bridgeEnabled = false; bridgeLAN = lan
        let setup = Result { try BridgeConnectionSetup.prepare(homeAssistantRequested: enabled,
            agentAccess: mcpAccess, intent: credentialIntent) }
        applyBridgeSetup(setup, lan: lan)
    }

    private func applyBridgeSetup(_ result: Result<BridgeConnectionSetup, Error>, lan: Bool) {
        do {
            let setup = try result.get()
            mcpAccess = setup.agentAccess
            if try !setup.start(lan: lan, using: { lan, home, agent, access in
                try bridge.start(lan: lan, token: home, agentToken: agent, agentAccess: access)
            }) { bridgeStatus = "Not connected" }
            bridgeEnabled = setup.homeAssistantEnabled
            defaults.set(bridgeEnabled, forKey: "bridge.enabled"); defaults.set(lan, forKey: "bridge.lan")
            defaults.set(mcpAccess.rawValue, forKey: "mcp.access")
            if !setup.errors.isEmpty { self.presentFailure(DisplayFailureGroup(failures: setup.errors.map(RuntimeServices.failure), separator: "\n")) }
        } catch {
            bridge.stop(); bridgeEnabled = false; mcpAccess = .off
            defaults.set(false,forKey:"bridge.enabled"); defaults.set("off",forKey:"mcp.access")
            self.presentFailure(error)
        }
    }
    func configureMCPAccess(_ access: MCPAccess) {
        guard !demo else { notice = "AI connections are disabled in isolated preview."; return }
        do {
            if access != .off { _ = try BridgeToken.value(account:BridgeToken.agentAccount) }
            mcpAccess = access; defaults.set(access.rawValue,forKey:"mcp.access")
            if bridgeStartup.isPending { resumeSavedBridge() }
            else { configureBridge(enabled:bridgeRequested,lan:bridgeLAN,credentialIntent:.automaticResume) }
        } catch { self.presentFailure(error) }
    }
    func regenerateMCPKey() {
        guard !demo else { return }
        let alert = NSAlert(); alert.messageText = l("Replace the AI connection key?")
        alert.informativeText = l("The previous key stops working. Your local assistants can reconnect while AI access stays enabled. The Home Assistant key stays the same.")
        alert.addButton(withTitle:l("Replace Key")); alert.addButton(withTitle:l("Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let priorAccess = mcpAccess
        configureMCPAccess(.off)
        do {
            _ = try BridgeToken.regenerate(account:BridgeToken.agentAccount)
            configureMCPAccess(priorAccess)
            notice = "The AI connection key was replaced. Turn AI access off to stop all assistant connections."
        } catch { self.presentError(.aiKeyReplacementFailed(detail: error.localizedDescription)) }
    }
    func copyMCPSetup(claude: Bool) {
        guard !demo, mcpAccess != .off else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MCPSetup.command(claude:claude),forType:.string)
        notice = "Setup command copied. Run it locally in your agent's terminal, then check its MCP connections."
    }
    func copyToggleLink() {
        guard !demo else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("backlit://toggle", forType: .string)
        notice = "Backlit link copied. Use it with a launcher that supports custom app links."
    }
    func copyPairingKey() {
        guard !demo else { return }
        do { let token = try BridgeToken.value(); NSPasteboard.general.clearContents(); NSPasteboard.general.setString(token,forType:.string); notice = "Pairing key copied. Paste it into Home Assistant; keep it private." }
        catch { self.presentFailure(error) }
    }
    /// The key travels over plain HTTP on the local network, so there must be
    /// a way to replace one that may have been seen. Explicit user action only.
    func regeneratePairingKey(confirm: (() -> Bool)? = nil) {
        guard !demo else { return }
        let approved: Bool
        if let confirm { approved = confirm() }
        else {
            let alert = NSAlert(); alert.messageText = l("Create a new pairing key?")
            alert.informativeText = l("The current key stops working immediately. Home Assistant will ask for the new key before it can control the light again.")
            alert.addButton(withTitle:l("Create New Key")); alert.addButton(withTitle:l("Cancel"))
            approved = alert.runModal() == .alertFirstButtonReturn
        }
        guard approved else { return }
        let lan = bridgeLAN
        switch PairingKeyRotation.run(wasSharing: bridgeRequested, stopSharing: {
            // From here the old key is refused, whatever happens next.
            bridgeStartup.invalidate(); pendingHomeAssistantResume = false
            bridge.stop(); bridgeEnabled = false; bridgeStatus = "Not connected"
        }, regenerate: { try BridgeToken.regenerate() }) {
        case .rotated(let restartSharing):
            if restartSharing || mcpAccess != .off { configureBridge(enabled: restartSharing, lan: lan, credentialIntent: .automaticResume) }
            notice = "A new pairing key was created. Copy it and update Home Assistant; the old key no longer works."
        case .failed(let reason):
            // Also remember Off, so a relaunch cannot bring the old key back.
            configureBridge(enabled: false, lan: lan, credentialIntent: .automaticResume)
            self.presentError(.pairingKeyReplacementFailed(detail: reason))
        }
    }
    func apiState() -> [String:Any] {
        let sessions = agentSessionStatus
        return ["id":id,"name":"Backlit","version":Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development","build":Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0","enabled":enabled,"brightness":Int(((mode.hasAutomaticBrightness ? output : Effects.clamp(brightness))*255).rounded()),
         "effect":mode.title,"effects":availableModes.map(\.title),"battery":Effects.percent(battery),
         "charging":charging,"actively_charging":activelyCharging,"agent_state":sessions.apiStateName,
         "agent_scan_limited":sessions.incomplete,"agent_sessions":sessions.observedCount,"hardware_supported":device.available,"controlling":controlling,
         "preview":!controlling,"paused":pausedReason ?? "","output":output,
         "battery_available":batteryAvailable,"charge_ready":chargeReady,"automation_enabled":automationsEnabled]
    }
    func resumeAfterUpdateFailure() {
        guard isStopping && terminationApproved else { return }
        isStopping = false; terminationApproved = false
        controlWanted = canReconnectLight
        startPowerMonitoring()
        resumeSavedBridge()
        if defaults.bool(forKey:"shortcut.shiftBrightness.enabled") {
            configureShiftBrightness(true, prompt:false)
        }
        configureTimer(); requestFrame()
        resumeAudioAfterInterruption()
    }
    func quit() {
        guard updater.allowsTermination() else { error = updater.message; return }
        quitRunLoop.request { NSApp.terminate(nil) }
    }
    func prepareQuit(reason: QuitReason = .userInitiated, confirmOff: (() -> NSApplication.ModalResponse)? = nil) -> Bool {
        cancelTerminalRecovery()
        freshAdmission = nil
        startupLogoProbe = nil
        cancelPendingAutomaticRecovery()
        repairResumeAllowed = false
        ambientResumeAllowed = false
        guard !hardwareOperationInProgress, !savedLidCheckInProgress else {
            // Withdraw automatic rearm, but do not schedule restoration here:
            // an Off logo may require the existing Restore-and-Quit consent.
            savedLidRecoveryAllowed = false; controlWanted = false
            pendingLifecycleRecovery = nil; reconnecting = false
            notice = "Light recovery is still in progress. Retry Quit when it finishes."
            return false
        }
        guard !recoveryBlocksAdmission else {
            controlWanted = false
            notice = "Restore your light before quitting; the previous lid session still needs recovery."
            return false
        }
        if terminationApproved { return true }
        if !isStopping {
            audioSession.retainResumeIntent(consented: audioConsent)
            isStopping = true
            resetActivity()
            synchronizeTouch(); synchronizeTyping(); powerMonitor.stop(); timer?.invalidate(); stopAudio()
            if controlling && !enabled && reason.requiresOffConfirmation {
                let result: NSApplication.ModalResponse
                if let confirmOff { result = confirmOff() }
                else {
                    let alert = NSAlert(); alert.messageText = l("Restore the logo and quit?"); alert.informativeText = l("Quitting restores the native logo settings saved before this Backlit session. The logo may turn on again.")
                    alert.addButton(withTitle:l("Restore and Quit")); alert.addButton(withTitle:l("Cancel"))
                    result = alert.runModal()
                }
                guard result == .alertFirstButtonReturn else { cancelStopping(); return false }
            }
        }
        // Cocoa's terminateLater path keeps the run loop responsive while the
        // owned helper restores power. No hardware/quit decision is discarded.
        if watcher != nil || lidStopPending {
            stopLid()
            if !lidStopPending { cancelStopping() }
            return false
        }
        stopLid(); releaseHardware()
        if controlling { cancelStopping(); return false }
        guard !recoveryBlocksAdmission else { cancelStopping(); return false }
        timer?.invalidate(); bridgeStartup.invalidate(); pendingHomeAssistantResume = false
        bridge.stop(); bridgeEnabled = false; bridgeStatus = "Not connected"
        stopAudio(); stopShiftBrightness(); terminationApproved = true; return true
    }
    private func cancelStopping() {
        guard isStopping else { return }
        isStopping = false
        startPowerMonitoring(); synchronizeTouch(forceRestart: true); synchronizeTyping(forceRestart: true)
        configureTimer(); requestFrame()
        resumeAudioAfterInterruption()
    }
}
