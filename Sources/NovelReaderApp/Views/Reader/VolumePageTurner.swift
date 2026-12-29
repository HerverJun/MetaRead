import SwiftUI

#if os(iOS)
import UIKit
import AVFoundation
import MediaPlayer

@MainActor
final class VolumePageTurner {
    var invertDirection: Bool = false
    var onTurn: ((Int) -> Void)?

    private var enabled: Bool = false
    private var active: Bool = false
    private var isInWindow: Bool = false
    private var isAppActive: Bool = true
    private var originalVolume: Float?
    private var anchorVolume: Float = 0.5
    private var isResettingVolume: Bool = false
    private var cooldownUntil: TimeInterval = 0

    private let volumeView: MPVolumeView
    private var anchorRetryTask: Task<Void, Never>?
    private var resetUnlockTask: Task<Void, Never>?
    private nonisolated(unsafe) var volumeObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

    init() {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.clipsToBounds = true
        self.volumeView = view
        registerLifecycleObservers()
    }

    deinit {
        volumeObservation?.invalidate()
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func attach(to host: UIView) {
        if volumeView.superview !== host {
            volumeView.removeFromSuperview()
            volumeView.frame = CGRect(x: -1000, y: -1000, width: 1, height: 1)
            host.addSubview(volumeView)
        }
        isInWindow = host.window != nil
        syncState()
    }

    func setInWindow(_ inWindow: Bool) {
        guard isInWindow != inWindow else { return }
        isInWindow = inWindow
        syncState()
    }

    func configure(enabled: Bool, invertDirection: Bool, onTurn: @escaping (Int) -> Void) {
        self.invertDirection = invertDirection
        self.onTurn = onTurn
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        syncState()
    }

    func stop() {
        enabled = false
        isInWindow = false
        deactivate(restoreOriginalVolume: true)
        volumeView.removeFromSuperview()
    }

    private func registerLifecycleObservers() {
        let resign = Self.observeNotification(name: UIApplication.willResignActiveNotification) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAppActive = false
                self.deactivate(restoreOriginalVolume: true)
            }
        }
        let become = Self.observeNotification(name: UIApplication.didBecomeActiveNotification) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAppActive = true
                self.syncState()
            }
        }
        lifecycleObservers = [resign, become]
    }

    private nonisolated static func observeNotification(
        name: Notification.Name,
        handler: @escaping @Sendable () -> Void
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            handler()
        }
    }

    private nonisolated static func observeOutputVolume(
        on session: AVAudioSession,
        handler: @escaping @Sendable (Float) -> Void
    ) -> NSKeyValueObservation {
        session.observe(\.outputVolume, options: [.new]) { _, change in
            guard let newValue = change.newValue else { return }
            handler(newValue)
        }
    }

    private func syncState() {
        if enabled && isInWindow && isAppActive {
            activate()
        } else {
            deactivate(restoreOriginalVolume: true)
        }
    }

    private func activate() {
        guard !active else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.ambient, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            return
        }

        active = true
        let current = session.outputVolume
        if originalVolume == nil {
            originalVolume = current
        }

        let targetAnchor: Float
        if current <= 0.01 {
            targetAnchor = 0.0625
        } else if current >= 0.99 {
            targetAnchor = 0.9375
        } else {
            targetAnchor = current
        }
        anchorVolume = targetAnchor

        if abs(targetAnchor - current) > 0.005 {
            // Defer slightly so MPVolumeView's internal UISlider is ready after attachment.
            cooldownUntil = ProcessInfo.processInfo.systemUptime + 0.16
            setSystemVolume(targetAnchor)
            anchorRetryTask?.cancel()
            anchorRetryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled, let self, self.active else { return }
                let nowVolume = AVAudioSession.sharedInstance().outputVolume
                if abs(nowVolume - self.anchorVolume) > 0.005 {
                    self.setSystemVolume(self.anchorVolume)
                }
            }
        } else {
            cooldownUntil = ProcessInfo.processInfo.systemUptime + 0.08
        }

        volumeObservation?.invalidate()
        volumeObservation = Self.observeOutputVolume(on: session) { [weak self] newVolume in
            Task { @MainActor [weak self] in
                self?.handleObservedVolume(newVolume)
            }
        }
    }

    private func deactivate(restoreOriginalVolume: Bool) {
        anchorRetryTask?.cancel()
        anchorRetryTask = nil
        resetUnlockTask?.cancel()
        resetUnlockTask = nil
        isResettingVolume = false
        volumeObservation?.invalidate()
        volumeObservation = nil
        guard active || originalVolume != nil else { return }
        active = false
        if restoreOriginalVolume, let original = originalVolume {
            originalVolume = nil
            let current = AVAudioSession.sharedInstance().outputVolume
            if abs(current - original) > 0.005 {
                setSystemVolume(original)
            }
        }
    }

    private func handleObservedVolume(_ newVolume: Float) {
        guard active, enabled, isAppActive else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if isResettingVolume || now < cooldownUntil {
            return
        }
        let delta = newVolume - anchorVolume
        guard abs(delta) >= 0.005 else { return }

        // Default: volume up (> 0) goes to previous page (-1); volume down (< 0) goes to next page (+1).
        let baseStep = delta > 0 ? -1 : 1
        let step = invertDirection ? -baseStep : baseStep

        cooldownUntil = now + 0.085
        setSystemVolume(anchorVolume)
        onTurn?(step)
    }

    private var volumeSlider: UISlider? {
        volumeView.subviews.first { $0 is UISlider } as? UISlider
    }

    private func setSystemVolume(_ value: Float) {
        guard let slider = volumeSlider else { return }
        let clamped = min(max(value, 0.0), 1.0)
        isResettingVolume = true
        cooldownUntil = max(cooldownUntil, ProcessInfo.processInfo.systemUptime + 0.085)
        slider.setValue(clamped, animated: false)
        slider.sendActions(for: .touchUpInside)
        resetUnlockTask?.cancel()
        resetUnlockTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            self.isResettingVolume = false
        }
    }
}

private final class VolumeHostContainerView: UIView {
    var onWindowChange: ((Bool) -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window != nil)
    }
}

private struct VolumePageTurnerHost: UIViewRepresentable {
    let enabled: Bool
    let invertDirection: Bool
    let onTurn: (Int) -> Void

    func makeCoordinator() -> VolumePageTurner {
        VolumePageTurner()
    }

    func makeUIView(context: Context) -> VolumeHostContainerView {
        let host = VolumeHostContainerView(frame: .zero)
        host.isUserInteractionEnabled = false
        host.backgroundColor = .clear
        let turner = context.coordinator
        host.onWindowChange = { [weak turner] inWindow in
            turner?.setInWindow(inWindow)
        }
        turner.attach(to: host)
        turner.configure(enabled: enabled, invertDirection: invertDirection, onTurn: onTurn)
        return host
    }

    func updateUIView(_ uiView: VolumeHostContainerView, context: Context) {
        let turner = context.coordinator
        turner.attach(to: uiView)
        turner.configure(enabled: enabled, invertDirection: invertDirection, onTurn: onTurn)
    }

    static func dismantleUIView(_ uiView: VolumeHostContainerView, coordinator: VolumePageTurner) {
        uiView.onWindowChange = nil
        coordinator.stop()
    }
}

private struct ReaderKeepScreenAwakeModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { apply(active: scenePhase == .active) }
            .onChange(of: enabled) { _, _ in apply(active: scenePhase == .active) }
            .onChange(of: scenePhase) { _, phase in apply(active: phase == .active) }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private func apply(active: Bool) {
        UIApplication.shared.isIdleTimerDisabled = enabled && active
    }
}
#endif

extension View {
    func volumeKeyPageTurn(enabled: Bool, invertDirection: Bool, onTurn: @escaping (Int) -> Void) -> some View {
        #if os(iOS)
        background {
            VolumePageTurnerHost(enabled: enabled, invertDirection: invertDirection, onTurn: onTurn)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        #else
        self
        #endif
    }

    func readerKeepScreenAwake(_ enabled: Bool) -> some View {
        #if os(iOS)
        modifier(ReaderKeepScreenAwakeModifier(enabled: enabled))
        #else
        self
        #endif
    }
}
