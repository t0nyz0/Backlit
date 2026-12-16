import Foundation
import Combine
#if BACKLIT_CONTROL_CENTER
import WidgetKit

struct BacklitControlPublication {
    private var last: BacklitControlSnapshot?
    private var forceReloadPending = false

    mutating func publish(_ sample: BacklitControlSnapshot, forceReload: Bool = false,
                          heartbeat: Bool = false, write: (BacklitControlSnapshot) throws -> Void) rethrows -> Bool {
        forceReloadPending = forceReloadPending || forceReload
        let changed = last?.requestedEnabled != sample.requestedEnabled ||
            last?.effectiveOutput != sample.effectiveOutput || last?.available != sample.available
        let reload = forceReloadPending || changed
        guard reload || heartbeat else { return false }
        try write(sample)
        last = sample
        forceReloadPending = false
        return reload
    }
}

/// The standard ad-hoc build excludes this publisher and the extension.
@available(macOS 26.0, *)
@MainActor final class BacklitControlHost {
    static let shared = BacklitControlHost(snapshotURL: {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: BacklitControlState.groupIdentifier)?
            .appendingPathComponent(BacklitControlState.filename)
    }, reload: { ControlCenter.shared.reloadControls(ofKind: BacklitControlState.kind) })

    private let snapshotURL: () -> URL?
    private let reload: () -> Void
    private weak var model: AppModel?
    private var timer: Timer?
    private var observation: AnyCancellable?
    private var publication = BacklitControlPublication()

    init(snapshotURL: @escaping () -> URL?, reload: @escaping () -> Void) {
        self.snapshotURL = snapshotURL
        self.reload = reload
    }

    func start(model: AppModel) {
        guard !model.demo else { return }
        self.model = model
        BacklitControlBridge.setPower = { [weak self, weak model] value in
            guard let self, let model else { throw AutomationError.unavailable }
            _ = try BacklitControlState.currentValue()
            // The native intent never skips existing recovery/lifecycle gates.
            try model.performControlCenterPower(value)
            self.publish()
        }
        observation = model.objectWillChange
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { @MainActor in self?.publish() } }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publish(heartbeat: true) }
        }
        publish()
    }

    func stop() {
        // Only a registered host owns cleanup. Preview processes never subscribe.
        guard observation != nil else { return }
        observation = nil
        timer?.invalidate(); timer = nil
        BacklitControlBridge.setPower = nil
        model = nil; publication = BacklitControlPublication()
        if let file = snapshotURL() { try? FileManager.default.removeItem(at: file) }
        reload()
    }

    func publish(forceReload: Bool = false, heartbeat: Bool = false) {
        guard let model else { return }
        let value = model.controlCenterObservation()
        let sample = BacklitControlSnapshot(requestedEnabled: value.requested,
            effectiveOutput: value.effective, available: value.available, observedAt: Date())
        do {
            let needsReload = try publication.publish(sample, forceReload: forceReload, heartbeat: heartbeat) { snapshot in
                guard let file = snapshotURL() else { throw BacklitControlError.unavailable }
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: file, options: .atomic)
            }
            if needsReload { reload() }
        } catch {
            // Do not publish successful-looking fallback state. Existing sample
            // is rejected after 60s when queried. WidgetKit may retain a cached
            // display until its next reload; freshness is not a display timer.
        }
    }
}
#endif
