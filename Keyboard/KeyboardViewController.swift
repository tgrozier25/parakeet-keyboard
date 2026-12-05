// A minimal dictation keyboard: one Dictate button (tap to start, tap to
// stop), a status line, and globe / delete / return keys. All recording and
// transcription happen in this process (KeyboardASR.swift).

import UIKit

final class KeyboardViewController: UIInputViewController {
    private let asr = KeyboardASR.shared
    private let statusLabel = UILabel()
    private let statusDot = UIView()
    private var dictateButton: UIButton!
    private var globeKey: UIButton?
    private var ticker: Timer?
    private var idleTimer: Timer?
    private var lastPhase: KeyboardASR.Phase = .idle
    private var phaseStartedAt = Date()
    private var announcedCapture: Date?
    /// Holds a result or error message on screen before the idle prompt returns.
    private var holdStatusUntil = Date.distantPast
    private var startedThisPress = false
    private var backspaceTimer: Timer?
    private let tapHaptic = UIImpactFeedbackGenerator(style: .light)
    private let micOpenHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let resultHaptic = UINotificationFeedbackGenerator()

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        asr.onPhase = { [weak self] phase in self?.render(phase) }
        asr.onText = { [weak self] text in self?.insert(text) }
        asr.onStatus = { [weak self] message in
            guard let self, self.lastPhase == .idle else { return }
            self.show(message, for: 10)
        }
        asr.onMicUnavailable = { [weak self] in
            self?.resultHaptic.notificationOccurred(.error)
            self?.show("Mic didn't start. Tap to retry.", for: 10)
        }
        render(asr.phase)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        render(asr.phase)  // restarts the ticker if a recording is still going
        // Start loading as soon as the keyboard is visible, so the model is
        // ready (or nearly) by the time the user reaches for Dictate.
        if hasFullAccess { asr.preload(host: view) }
        refreshIdleStatus()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshIdleStatus()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        idleTimer?.invalidate()
        idleTimer = nil
        // A discarded view controller's ticker would otherwise fire forever.
        ticker?.invalidate()
        ticker = nil
        super.viewWillDisappear(animated)
    }

    /// needsInputModeSwitchKey isn't reliable until layout, and a missing
    /// globe key on a Home-button iPhone leaves no way to switch keyboards.
    override func viewWillLayoutSubviews() {
        globeKey?.isHidden = !needsInputModeSwitchKey
        super.viewWillLayoutSubviews()
    }

    // MARK: - Dictation

    // Recording starts on touch-down, which saves the length of the press.
    // That press's touch-up is ignored; the next tap stops.
    private func pressDown() {
        guard !asr.isBusy else { return }
        startedThisPress = true
        toggle()
    }

    private func pressUp() {
        if startedThisPress { startedThisPress = false; return }
        toggle()
    }

    private func toggle() {
        guard hasFullAccess else {
            resultHaptic.notificationOccurred(.warning)
            return
        }
        if asr.isRecording {
            tapHaptic.impactOccurred()
            asr.stop()  // the text arrives through onText
        } else if asr.isBusy {
            resultHaptic.notificationOccurred(.warning)  // loading or transcribing
        } else {
            tapHaptic.impactOccurred()
            asr.start(host: view)
        }
    }

    /// Inserts with a leading space when the text before the cursor ends
    /// mid-word, so consecutive dictations don't run together.
    private func insert(_ text: String) {
        guard !text.isEmpty else { return }
        if let before = textDocumentProxy.documentContextBeforeInput, let last = before.last, !last.isWhitespace {
            textDocumentProxy.insertText(" " + text)
        } else {
            textDocumentProxy.insertText(text)
        }
    }

    // MARK: - Status

    private func show(_ message: String, for seconds: TimeInterval) {
        statusLabel.text = message
        holdStatusUntil = Date().addingTimeInterval(seconds)
    }

    private func refreshIdleStatus() {
        guard hasFullAccess else {
            statusLabel.text = "Turn on Full Access in Settings to load the model"
            return
        }
        guard lastPhase == .idle, asr.preloadStartedAt == nil, Date() >= holdStatusUntil else { return }
        statusLabel.text = "Tap Dictate and speak"
    }

    private func render(_ phase: KeyboardASR.Phase) {
        var config = dictateButton.configuration ?? .filled()
        var dot: UIColor = .tertiaryLabel
        switch phase {
        case .idle:
            config.title = "Dictate"; config.image = UIImage(systemName: "mic.fill")
            config.baseBackgroundColor = .systemIndigo; config.showsActivityIndicator = false
        case .loading:
            config.title = "Loading model…"; config.image = nil
            config.baseBackgroundColor = .systemGray; config.showsActivityIndicator = true; dot = .systemOrange
        case .recording:
            config.title = "Listening, tap to stop"; config.image = UIImage(systemName: "stop.fill")
            config.baseBackgroundColor = .systemRed; config.showsActivityIndicator = false; dot = .systemRed
        case .transcribing:
            config.title = "Transcribing…"; config.image = nil
            config.baseBackgroundColor = .systemGray; config.showsActivityIndicator = true; dot = .systemOrange
        }
        // Never disabled: disabling mid-press (a tap starts .loading) can drop
        // the press's touch-up, leaving startedThisPress set. Busy taps get a
        // warning haptic in toggle() instead.
        dictateButton.configuration = config
        statusDot.backgroundColor = dot
        if phase != lastPhase {
            if lastPhase == .transcribing, phase == .idle {
                if let r = asr.lastResult {
                    resultHaptic.notificationOccurred(.success)
                    show(String(format: "Inserted %d words · %.1f s audio in %.0f ms", r.words, r.audioSeconds, r.ms), for: 10)
                } else {
                    resultHaptic.notificationOccurred(.error)
                }
            }
            lastPhase = phase
            phaseStartedAt = Date()
        }
        updateTicker()
    }

    /// While anything is in progress, the status line shows a live clock, so
    /// a tap always visibly does something.
    private func updateTicker() {
        let busy = lastPhase != .idle || asr.preloadStartedAt != nil
        if busy, ticker == nil {
            ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        } else if !busy {
            ticker?.invalidate()
            ticker = nil
        }
        tick()
    }

    private func tick() {
        let now = Date()
        switch lastPhase {
        case .idle:
            guard let started = asr.preloadStartedAt else { return }
            statusLabel.text = String(format: "Loading model… %.1f s", now.timeIntervalSince(started))
        case .loading:
            let started = asr.preloadStartedAt ?? phaseStartedAt
            statusLabel.text = String(format: "Loading model… %.1f s · will listen when ready", now.timeIntervalSince(started))
        case .recording:
            if let open = asr.captureStartedAt {
                if announcedCapture != open {  // the mic just opened: one firm pulse
                    announcedCapture = open
                    micOpenHaptic.impactOccurred()
                }
                let t = Int(now.timeIntervalSince(open))
                statusLabel.text = String(format: "● Listening %d:%02d", t / 60, t % 60)
            } else {
                let waited = now.timeIntervalSince(asr.micRequestedAt ?? phaseStartedAt)
                statusLabel.text = String(format: asr.micAttempt > 1 ? "Retrying mic… %.1f s" : "Starting mic… %.1f s", waited)
            }
        case .transcribing:
            statusLabel.text = String(format: "Transcribing… %.1f s", now.timeIntervalSince(phaseStartedAt))
        }
        holdStatusUntil = now.addingTimeInterval(2)
    }

    // MARK: - Layout

    private func buildUI() {
        // Keep the system-managed width; a height at priority 999 doesn't
        // fight the system's transient constraints.
        let height = view.heightAnchor.constraint(equalToConstant: 196)
        height.priority = UILayoutPriority(999)
        height.isActive = true

        statusDot.layer.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .preferredFont(forTextStyle: .footnote)
        statusLabel.textColor = .secondaryLabel
        statusLabel.lineBreakMode = .byTruncatingTail
        let statusRow = UIStackView(arrangedSubviews: [statusDot, statusLabel])
        statusRow.spacing = 6
        statusRow.alignment = .center
        let statusWrap = UIStackView(arrangedSubviews: [statusRow])
        statusWrap.alignment = .center

        var config = UIButton.Configuration.filled()
        config.cornerStyle = .large
        config.imagePadding = 8
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var out = attrs
            out.font = .preferredFont(forTextStyle: .headline)
            return out
        }
        dictateButton = UIButton(configuration: config)
        dictateButton.addAction(UIAction { [weak self] _ in self?.pressDown() }, for: .touchDown)
        dictateButton.addAction(UIAction { [weak self] _ in self?.pressUp() }, for: .touchUpInside)
        // A press that ends any other way (dragged off, cancelled) must clear
        // the flag too, or the next stop tap is swallowed.
        dictateButton.addAction(UIAction { [weak self] _ in self?.startedThisPress = false },
                                for: [.touchUpOutside, .touchCancel])

        // Always built; viewWillLayoutSubviews shows it only when needed.
        let globe = keyButton("globe")
        globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        globeKey = globe
        var bottom: [UIView] = [globe]
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let backspace = keyButton("delete.left")
        backspace.addAction(UIAction { [weak self] _ in self?.backspaceDown() }, for: .touchDown)
        backspace.addAction(UIAction { [weak self] _ in self?.backspaceUp() },
                            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
        let returnKey = keyButton("return")
        returnKey.addAction(UIAction { [weak self] _ in self?.textDocumentProxy.insertText("\n") }, for: .touchUpInside)
        bottom += [spacer, backspace, returnKey]
        let bottomRow = UIStackView(arrangedSubviews: bottom)
        bottomRow.spacing = 10

        let column = UIStackView(arrangedSubviews: [statusWrap, dictateButton, bottomRow])
        column.axis = .vertical
        column.spacing = 12
        column.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            column.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            column.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            column.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -8),
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
            statusWrap.heightAnchor.constraint(equalToConstant: 18),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor, constant: -20),
            dictateButton.heightAnchor.constraint(equalToConstant: 64),
            bottomRow.heightAnchor.constraint(equalToConstant: 52),
            backspace.widthAnchor.constraint(equalToConstant: 56),
            returnKey.widthAnchor.constraint(equalToConstant: 56),
        ])
    }

    private func keyButton(_ symbol: String) -> UIButton {
        var config = UIButton.Configuration.gray()
        config.image = UIImage(systemName: symbol)
        config.cornerStyle = .large
        config.baseForegroundColor = .label
        let button = UIButton(configuration: config)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true
        return button
    }

    // MARK: - Delete key: one delete on touch-down, repeats after 0.4 s

    private func backspaceDown() {
        textDocumentProxy.deleteBackward()
        backspaceTimer?.invalidate()
        backspaceTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.backspaceTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.textDocumentProxy.deleteBackward()
            }
        }
    }

    private func backspaceUp() {
        backspaceTimer?.invalidate()
        backspaceTimer = nil
    }
}
