import Foundation
import AppKit
import IOKit
import Darwin

/// CoreBrightness is undocumented. Capability checks and recovery are mandatory.
/// Property names and the hardware path are interoperability facts documented in
/// docs/ATTRIBUTION.md; no third-party source is included in this app.
final class LogoDevice {
    enum AcquisitionNotReady: LocalizedError, CaseIterable {
        case mappingUnavailable
        case lidStateUnavailable

        var errorDescription: String? {
            switch self {
            case .mappingUnavailable: return "Could not read the original logo configuration."
            case .lidStateUnavailable: return "Logo state unavailable · not controlling hardware"
            }
        }
    }

    static let mappingKey = "LEPWMBrightnessNitsMapping"
    static let nodePath = "IODeviceTree:/arm-io/pwm1/bklb-backlight"
    private let reader = NSSelectorFromString("copyPropertyForKey:")
    private let writer = NSSelectorFromString("setProperty:forKey:")
    private var client: NSObject?
    private var saved: [[Double]]?
    private var lastWritten: [[Double]]?
    private var pendingWritten: [[Double]]?
    private var closedEffect: ClosedLidEffect?
    private lazy var fadeSession = FadeSessionCoordinator(physicalLid: {RuntimeServices.physicalLidClosed}, durableRecovery: automaticRecovery, makeSession: { [unowned self] in try FadeRuntime(closedLidRequested:$0, expectedMapping:self.saved) })
    private var lease: FileLease?
    private let recovery: URL
    private(set) var available = false
    private(set) var launchServiceMayBecomeReadable = false
    private(set) var explanation = "No compatible illuminated logo was detected."
    typealias Setter = @convention(c) (AnyObject, Selector, AnyObject, NSString) -> Bool

    let automaticRecovery: AutomaticFadeRecovery
    init(directory: URL, defaults: UserDefaults = .standard) {
        automaticRecovery = AutomaticFadeRecovery(store: AutomaticRecoveryStore(directory: directory),
            intent: { LidSessionIntent.load(defaults) }, verify: { try FadeRecoveryStore(directory: directory).verifiedRetirement(token: $0) })
        recovery = directory.appendingPathComponent("logo-recovery.json")
        probeStartupService()
    }

    /// Reopen a read-only client for hardware that is still becoming readable.
    /// A known incompatible interface or an owned session never retries here.
    func retryStartupService() -> Bool {
        guard launchServiceMayBecomeReadable, saved == nil, lease == nil, !needsRecovery else { return false }
        probeStartupService()
        return available
    }

    private func probeStartupService() {
        available = false
        client = nil
        launchServiceMayBecomeReadable = false
        explanation = "No compatible illuminated logo was detected."
        let node = IORegistryEntryFromPath(kIOMainPortDefault, Self.nodePath)
        guard node != 0 else {
            // The registry entry may be published after a login item starts.
            launchServiceMayBecomeReadable = true
            return
        }
        IOObjectRelease(node)
        if NSClassFromString("BrightnessSystemClient") == nil {
            _ = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY | RTLD_LOCAL)
        }
        guard let kind = NSClassFromString("BrightnessSystemClient") as? NSObject.Type else {
            explanation = "The logo control service is unavailable on this version of macOS."
            return
        }
        let object = kind.init()
        guard PrivateInterface.matches(object, reader, PrivateInterface.copyProperty),
              PrivateInterface.matches(object, writer, PrivateInterface.setProperty) else {
            explanation = "The logo control service has an unsupported interface on this version of macOS."
            return
        }
        client = object
        guard let mapping = read(Self.mappingKey) else {
            client = nil
            launchServiceMayBecomeReadable = true
            return
        }
        guard Self.validatedMapping(mapping) != nil else {
            client = nil
            return
        }
        available = true
        explanation = "Compatible logo hardware detected."
    }

    /// Ambient-limit changes restart the service, invalidating this client's
    /// connection. Only replace it after verified session cleanup. Readiness
    /// checks are read-only and bounded; failure never resumes hardware writes.
    func reconnectAfterAmbientChange() throws {
        guard saved == nil, lease == nil, !needsRecovery else {
            throw failure("Restore the current logo session before reconnecting its service.")
        }
        guard let kind = NSClassFromString("BrightnessSystemClient") as? NSObject.Type else {
            throw failure("The logo control service is unavailable.")
        }
        client = nil
        // The helper verified the old daemon's exit. Wait only for a readable
        // replacement; callbacks remain guarded by ambient authorization.
        if let ready = Self.readableServiceClient(attempt: { () -> NSObject? in
            let candidate = kind.init()
            guard PrivateInterface.matches(candidate, reader, PrivateInterface.copyProperty),
                  PrivateInterface.matches(candidate, writer, PrivateInterface.setProperty),
                  let rows = candidate.perform(reader, with: Self.mappingKey)?.takeRetainedValue() as? [[NSNumber]],
                  Self.valid(rows.map { $0.map(\.doubleValue) }) else { return nil }
            return candidate
        }, wait: { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }) {
            client = ready
            return
        }
        throw failure("The logo service has not reconnected after changing ambient limits. Restore Light before retrying.")
    }

    static func readableServiceClient<Client>(attempt: () -> Client?, wait: () -> Void) -> Client? {
        for index in 0..<20 {
            if let client = attempt() { return client }
            if index < 19 { wait() }
        }
        return nil
    }

    var ownedFadeRecoveryToken: UUID? { fadeSession.recoveryToken }
    var competingApp:String? {ControllerMonitor.shared.competingApp}

    var needsRecovery: Bool { FileManager.default.fileExists(atPath: recovery.path) || FileManager.default.fileExists(atPath: AgentBridge.directory.appendingPathComponent("fade-recovery.json").path) }

    /// An interrupted open-lid session can leave only its saved brightness curve.
    /// Retire that record only when the hardware already confirms the saved curve.
    static func retireRestoredJournal(in directory: URL, sessionIsSafe: () -> Bool,
                                      readMapping: () -> [[Double]]?) throws -> Bool {
        let journal = directory.appendingPathComponent("logo-recovery.json")
        guard LidWatcherStopper.journalNeedsRecovery(journal), sessionIsSafe(),
              let owner = try? FileLease(url: directory.appendingPathComponent("logo.lock")) else { return false }
        return try withExtendedLifetime(owner) {
            try ClosedEffectSession.locked(directory: directory, wait: false) {
                let otherJournals = ["fade-recovery.json", "lid-recovery.json", "automatic-recovery.json"]
                guard !otherJournals.contains(where: {
                    LidWatcherStopper.journalNeedsRecovery(directory.appendingPathComponent($0))
                }), sessionIsSafe(),
                let attributes = try? FileManager.default.attributesOfItem(atPath: journal.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                let size = attributes[.size] as? NSNumber, (1...65_536).contains(size.intValue),
                let data = try? Data(contentsOf: journal),
                let saved = try? JSONDecoder().decode([[Double]].self, from: data), valid(saved),
                let live = readMapping(), valid(live), equivalent(live, saved), sessionIsSafe() else { return false }
                try FileManager.default.removeItem(at: journal)
                return true
            } ?? false
        }
    }

    /// Continue only an interrupted open-lid owner. The ordinary restore
    /// command can issue native writes, so retries never call that command.
    func finishTerminalRecovery(token: UUID, eligible: () -> Bool) throws -> Bool {
        let directory = recovery.deletingLastPathComponent()
        guard available, client != nil, competingApp == nil, lease != nil,
              let saved, closedEffect == nil, pendingWritten == nil, lastWritten == nil,
              fadeSession.recoveryToken == token, fadeSession.ownsIndependentSource,
              eligible(), let hardware = try? LiveFadeHardware.makeLive() else { return false }
        let finished = try fadeSession.finishVerifiedRetirement(token: token) {
            try Self.finishCompletedJournal(in: directory, token: token, original: saved,
                hardware: hardware, eligible: {
                    eligible() && self.competingApp == nil && self.lease != nil &&
                        self.fadeSession.recoveryToken == token
                })
        }
        guard finished else { return false }
        self.saved = nil
        lease = nil
        return true
    }

    /// Requires the caller's still-held logo lease. The helper must have
    /// completed the same token. Journal absence alone proves nothing.
    static func finishCompletedJournal(in directory: URL, token: UUID, original: [[Double]],
                                       hardware: LiveFadeHardware, eligible: () -> Bool) throws -> Bool {
        let store = FadeRecoveryStore(directory: directory)
        let journal = directory.appendingPathComponent("logo-recovery.json")
        func verified() -> Bool {
            guard store.completed(token: token, requireUsed: true),
                !["fade-recovery.json", "lid-recovery.json", "automatic-recovery.json"]
                .contains(where: { LidWatcherStopper.journalNeedsRecovery(directory.appendingPathComponent($0)) }),
                let attributes = try? FileManager.default.attributesOfItem(atPath: journal.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                let size = attributes[.size] as? NSNumber, (1...65_536).contains(size.intValue),
                let data = try? Data(contentsOf: journal),
                let curve = try? JSONDecoder().decode([[Double]].self, from: data),
                valid(curve), curve == original else { return false }
            return true
        }
        return try ClosedEffectSession.locked(directory: directory, wait: false) {
            guard verified(), hardware.stableOpenEndpoint(original: original, eligible: eligible),
                  verified(), eligible() else { return false }
            let sidecar = directory.appendingPathComponent("fade-lease-\(token.uuidString)")
            if LidWatcherStopper.journalNeedsRecovery(sidecar) {
                let info = try FileManager.default.attributesOfItem(atPath: sidecar.path)
                guard info[.type] as? FileAttributeType == .typeRegular,
                      (info[.size] as? NSNumber)?.intValue == 0 else { return false }
                try FileManager.default.removeItem(at: sidecar)
            }
            try FileManager.default.removeItem(at: journal)
            return true
        } ?? false
    }

    func read(_ key: String) -> Any? {
        client?.perform(reader, with: key)?.takeRetainedValue()
    }

    /// The cached client may predate a sleep or a service restart. Refresh
    /// only after the previous owner and all its journals have retired.
    func refreshOpenEndpoint() -> Bool {
        guard lease == nil, saved == nil, !needsRecovery, competingApp == nil else { return false }
        probeStartupService()
        guard available, let factor = try? NativeLightSample.factor(read("LEPWMState")) else { return false }
        return (factor == 0 || factor == 1) && Self.enabledState() == (factor == 1)
    }

    func mapping() -> [[Double]]? {
        Self.validatedMapping(read(Self.mappingKey))
    }

    private static func validatedMapping(_ value: Any?) -> [[Double]]? {
        guard let rows = value as? [[NSNumber]] else { return nil }
        let result = rows.map { $0.map(\.doubleValue) }
        return valid(result) ? result : nil
    }

    static func valid(_ rows: [[Double]]) -> Bool {
        (2...512).contains(rows.count) && rows.allSatisfy { $0.count == 2 && $0.allSatisfy { $0.isFinite && $0 >= 0 } }
    }

    private func set(_ value: AnyObject, key: String) -> Bool {
        guard let client, let method = client.method(for: writer) else { return false }
        return unsafeBitCast(method, to: Setter.self)(client, writer, value, key as NSString)
    }

    func begin() throws {
        guard available else { throw failure(explanation) }
        if let app = competingApp { throw failure("Quit \(app) before giving Backlit the logo.") }
        let acquired = try FileLease(url:AgentBridge.directory.appendingPathComponent("logo.lock"))
        guard !needsRecovery else { throw failure("A previous session needs restoration. Choose Restore Logo Settings first.") }
        // A temporary readiness failure must leave ownership and the journal untouched.
        guard RuntimeServices.physicalLidClosed != nil else { throw AcquisitionNotReady.lidStateUnavailable }
        guard let mapping = read(Self.mappingKey) else {
            client = nil
            available = false
            launchServiceMayBecomeReadable = true
            throw AcquisitionNotReady.mappingUnavailable
        }
        guard let original = Self.validatedMapping(mapping) else {
            throw failure("Could not read the original logo configuration.")
        }
        // Keep the exact pre-session curve, including a pre-existing manual value.
        try FileManager.default.createDirectory(at: recovery.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(original).write(to: recovery, options: .atomic)
        saved = original
        lease = acquired
    }

    static func requiresWrite(from previous: Double, to next: Double) -> Bool {
        // The exact off endpoint must not be swallowed by normal coalescing.
        (next == 0 && previous != 0) || abs(previous - next) >= 0.5
    }
    func apply(_ brightness: Double, closedLid: Bool = false, frameInterval: Double = 0.05,
               stableSourceLevel: Double? = nil) throws -> FadeApplyResult {
        guard saved != nil else {throw failure("Logo control has not been enabled.")}
        guard brightness.isFinite else {throw failure("Invalid brightness.")}
        let sampled = mapping()
        if sampled == nil, !closedLid, fadeSession.verifiedDisplayPause { throw NativeDisplayPause() }
        guard let current=sampled,let original=saved,
              Self.equivalent(current,original) || (fadeSession.ownsIndependentSource && LogoSourceRecovery.isBoundedCurve(current)) else {
            throw failure("The native logo brightness source changed. Logo control was stopped.")
        }
        // Open-lid source ownership is checked again under the fade lock.
        // Closed-lid sessions retain their original native source.
        return try fadeSession.apply(brightness, closedLidRequested: closedLid, frameInterval: frameInterval,
                                     stableSourceLevel: stableSourceLevel)
    }

    /// Explicit diagnostic only. Normal app behavior uses the owned fade path.
    func applyLegacyMapping(_ brightness: Double, closedLid: Bool = false) throws {
        guard saved != nil else { throw failure("Logo control has not been enabled.") }
        guard brightness.isFinite else { throw failure("Invalid brightness.") }
        guard !closedLid, RuntimeServices.physicalLidClosed == false else {
            throw failure("Legacy mapping verification is available only with the physical lid open.")
        }
        try restoreClosedEffect()
        let nits = Effects.clamp(brightness) * 1000
        let rows: [[Double]] = [[0, nits], [Double(Float.greatestFiniteMagnitude), nits]]
        if let lastWritten {
            guard let current = mapping(), Self.equivalent(current,lastWritten) else { throw failure("Another controller changed the logo. Backlit stopped writing; recovery is retained.") }
            if !Self.requiresWrite(from: lastWritten[0][1], to: nits) { return }
        }
        pendingWritten = rows
        guard set(rows as NSArray, key: Self.mappingKey), set(NSNumber(value: 1), key: "DisplayPowerStateEvent") else {
            throw failure("macOS rejected the logo brightness change. Restore Logo Settings before retrying.")
        }
        guard let actual = mapping(), Self.equivalent(actual, rows) else { throw failure("The logo service did not confirm the requested brightness.") }
        lastWritten = rows; pendingWritten = nil
    }

    var ownsIndependentSource: Bool { fadeSession.ownsIndependentSource }
    var automaticRecoveryPending: Bool { fadeSession.automaticRecoveryPending }
    var closedEffectNeedsAnimation: Bool { fadeSession.needsAnimation || closedEffect?.needsAnimation == true }
    private func restoreClosedEffect() throws {
        guard closedEffect?.active == true else { return }
        _ = try ClosedEffectSession.locked(wait: true) {
            if ClosedEffectSession.permitted() { try closedEffect?.restore() }
            else { closedEffect?.relinquish() }
        }
    }
    func restore(expectedFadeToken: UUID? = nil) throws {
        guard available else { throw failure(explanation) }
        if let app = competingApp { throw failure("Quit \(app) before restoring a previous Backlit session.") }
        // Explicit recovery may retry a failed service reconnect. Do this only
        // in restoration, never inside begin/apply where pumped Off intent
        // could otherwise be followed by an unconditional output write.
        if client == nil { try reconnectAfterAmbientChange() }
        guard needsRecovery || saved != nil else { return }
        if lease == nil { lease = try FileLease(url:AgentBridge.directory.appendingPathComponent("logo.lock")) }
        if let expectedFadeToken {
            guard try FadeRecoveryStore(directory: AgentBridge.directory).permitsRecovery(of: expectedFadeToken) else {
                throw failure("Automatic recovery no longer owns the recorded fade session.")
            }
        }
        // Acquire global ownership before touching a prior process's recovery.
        try fadeSession.restore(recoverPending: FadeRuntime.recoverPending)
        try restoreClosedEffect()
        let original: [[Double]]
        if let saved { original = saved }
        else { original = try JSONDecoder().decode([[Double]].self, from: Data(contentsOf: recovery)) }
        guard Self.valid(original) else { throw failure("The recovery configuration is invalid; it was left untouched.") }
        if saved != nil {
            guard Self.matchesOwnedMapping(mapping(), confirmed: lastWritten ?? saved, pending: pendingWritten) else {
                throw failure("Another controller changed the logo or its state is unavailable. Recovery was retained.")
            }
        }
        guard let current=mapping() else {throw failure("Logo mapping is unavailable; recovery was retained.")}
        if !Self.equivalent(current,original) {
            pendingWritten = original
            guard set(original as NSArray, key: Self.mappingKey), set(NSNumber(value: 1), key: "DisplayPowerStateEvent"),
                  let actual = mapping(), Self.equivalent(actual, original) else { throw failure("macOS did not confirm restoration. The recovery file is retained.") }
        }
        if FileManager.default.fileExists(atPath:recovery.path) { try FileManager.default.removeItem(at: recovery) }
        saved = nil
        lastWritten = nil
        pendingWritten = nil
        lease = nil
    }

    /// A mapping write can succeed before its wake/readback step fails. Retain
    /// both confirmed and intended ownership so cleanup does not mistake our
    /// own partial write for a competing controller. Unknown state fails closed.
    static func matchesOwnedMapping(_ current: [[Double]]?, confirmed: [[Double]]?, pending: [[Double]]?) -> Bool {
        guard let current else { return false }
        return confirmed.map { equivalent(current,$0) } == true || pending.map { equivalent(current,$0) } == true
    }

    static func equivalent(_ lhs: [[Double]], _ rhs: [[Double]]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { a, b in
            a.count == b.count && zip(a,b).allSatisfy { abs($0 - $1) <= max(0.001, abs($1) * 0.000001) }
        }
    }
    /// The PWM enable flag is separate from the requested CoreBrightness curve.
    /// Missing telemetry is unknown, never proof that the logo is off.
    static func enabledState() -> Bool? {
        let node = IORegistryEntryFromPath(kIOMainPortDefault, nodePath)
        guard node != 0 else { return nil }
        defer { IOObjectRelease(node) }
        return (IORegistryEntryCreateCFProperty(node, "enabled" as CFString,
                    kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.boolValue
    }

    static func telemetry() -> [String:Any] {
        var values: [String:Any] = [:]
        let node = IORegistryEntryFromPath(kIOMainPortDefault,nodePath)
        if node != 0 {
            func number(_ key:String)->NSNumber? {IORegistryEntryCreateCFProperty(node,key as CFString,kCFAllocatorDefault,0)?.takeRetainedValue() as? NSNumber}
            if let high=number("high-period")?.doubleValue,let low=number("low-period")?.doubleValue,high+low>0 {
                values["logo_pwm_duty"]=high/(high+low)
            }
            // Missing telemetry is unknown; omit it rather than report "off".
            if let enabled=number("enabled")?.boolValue {values["logo_enabled"]=enabled}
            IOObjectRelease(node)
        }
        let screen=IOServiceGetMatchingService(kIOMainPortDefault,IOServiceMatching("AppleARMBacklight"))
        if screen != 0 {
            if let params=IORegistryEntryCreateCFProperty(screen,"IODisplayParameters" as CFString,kCFAllocatorDefault,0)?.takeRetainedValue() as? [String:Any],
               let brightness=params["brightness"] as? [String:Any],let value=brightness["value"] {values["screen_brightness_register"]=value}
            IOObjectRelease(screen)
        }
        return values
    }
    private func failure(_ message: String) -> NSError { NSError(domain: "Backlit.Logo", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}

/// Process-scoped nonblocking ownership; a second Backlit cannot overwrite a
/// live session's recovery curve. The OS releases this lock on process exit.
final class FileLease {
    private let descriptor: Int32
    init(url:URL) throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        let fd = open(url.path,O_CREAT | O_RDWR | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw RuntimeServices.failure("Could not open the logo session lock.") }
        guard flock(fd,LOCK_EX | LOCK_NB) == 0 else { close(fd); throw RuntimeServices.failure("Backlit is already running in another window. Use the installed copy.") }
        descriptor = fd
    }
    deinit { _ = flock(descriptor,LOCK_UN); close(descriptor) }
}
