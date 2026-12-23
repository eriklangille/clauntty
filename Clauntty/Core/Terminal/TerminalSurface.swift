import SwiftUI
import UIKit
import GhosttyKit
import Combine
import os.log

// MARK: - Font Size Preference

/// Manages the persisted font size preference for terminals
enum FontSizePreference {
    private static let key = "terminalFontSize"
    private static let defaultSize: Float = 9.0
    private static let minSize: Float = 6.0
    private static let maxSize: Float = 36.0

    /// Get the saved font size, or default if not set
    static var current: Float {
        let saved = UserDefaults.standard.float(forKey: key)
        // Return default if not set (0 means not set)
        return saved > 0 ? saved : defaultSize
    }

    /// Save a new font size preference
    static func save(_ size: Float) {
        let clamped = max(minSize, min(maxSize, size))
        UserDefaults.standard.set(clamped, forKey: key)
        Logger.clauntty.debugOnly("Font size preference saved: \(clamped)")
    }

    /// Reset to default
    static func reset() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

// MARK: - Notifications

extension Notification.Name {
    /// Posted to hide all terminal accessory bars (e.g., when showing web tab or tab selector)
    static let hideAllAccessoryBars = Notification.Name("com.clauntty.hideAllAccessoryBars")

    /// Posted when speech model state changes
    static let speechModelStateChanged = Notification.Name("com.clauntty.speechModelStateChanged")

    /// Posted to prompt user for speech model download (from mic button tap when model not ready)
    static let promptSpeechModelDownload = Notification.Name("com.clauntty.promptSpeechModelDownload")
}

/// SwiftUI wrapper for the Ghostty terminal surface
/// Based on: ~/Projects/ghostty/macos/Sources/Ghostty/SurfaceView_UIKit.swift
struct TerminalSurface: UIViewRepresentable {
    @ObservedObject var ghosttyApp: GhosttyApp

    /// Session ID for debugging (first 8 chars of UUID)
    var sessionId: String = "unknown"

    /// Whether this terminal is currently the active tab
    var isActive: Bool = true

    /// On screen without being the active tab (agent mode's switcher shows several):
    /// keeps rendering and streaming output, without the keyboard
    var isVisible: Bool = false

    /// Initial font size for this session (nil = use global default)
    var initialFontSize: Float?

    /// Callback for keyboard input - send this data to SSH
    var onTextInput: ((Data) -> Void)?

    /// Callback for image paste: uploads the image to the remote host and returns its
    /// path there, which is then pasted
    var onImagePaste: ((UIImage) async -> String?)?

    /// Callback when terminal grid size changes (rows, columns)
    var onTerminalSizeChanged: ((UInt16, UInt16) -> Void)?

    /// Callback when font size changes (for persisting per-session)
    var onFontSizeChanged: ((Float) -> Void)?

    /// Callback to provide SSH output writer to the view
    var onSurfaceReady: ((TerminalSurfaceView) -> Void)?

    func makeUIView(context: Context) -> TerminalSurfaceView {
        guard let app = ghosttyApp.app else {
            Logger.clauntty.error("Cannot create TerminalSurfaceView: GhosttyApp not initialized")
            return TerminalSurfaceView(frame: .zero, app: nil)
        }
        // Start with zero frame - SwiftUI will size it properly via layoutSubviews
        let view = TerminalSurfaceView(frame: .zero, app: app, initialFontSize: initialFontSize)
        view.sessionId = sessionId
        view.onTextInput = onTextInput
        view.onImagePaste = onImagePaste
        view.onTerminalSizeChanged = onTerminalSizeChanged
        view.onFontSizeChanged = onFontSizeChanged
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        // Store in coordinator so we can call onSurfaceReady in updateUIView
        // (calling it here doesn't work because SwiftUI @State updates don't
        // take effect from within makeUIView closures)
        context.coordinator.surfaceView = view

        return view
    }

    func updateUIView(_ uiView: TerminalSurfaceView, context: Context) {
        // Update callbacks if they changed
        uiView.onTextInput = onTextInput
        uiView.onImagePaste = onImagePaste
        uiView.onTerminalSizeChanged = onTerminalSizeChanged
        uiView.onFontSizeChanged = onFontSizeChanged

        // Handle focus changes when active state changes. updateUIView runs on every
        // SwiftUI update (e.g. each terminal title change), so only act on real changes.
        uiView.updateActiveFromSwiftUI(isActive)
        uiView.updateVisibleFromSwiftUI(isVisible)

        // Call onSurfaceReady on first update (when coordinator.surfaceView is set but not yet notified)
        // This ensures SwiftUI state updates work properly
        if let surface = context.coordinator.surfaceView {
            context.coordinator.surfaceView = nil  // Only call once
            onSurfaceReady?(surface)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject {
        var parent: TerminalSurface
        /// Store reference to surface view for passing back to SwiftUI
        var surfaceView: TerminalSurfaceView?

        init(_ parent: TerminalSurface) {
            self.parent = parent
        }
    }
}

/// UIKit view that hosts the Ghostty terminal
/// Uses CAMetalLayer for GPU-accelerated rendering
class TerminalSurfaceView: UIView, ObservableObject, UIKeyInput, UITextInputTraits {

    // MARK: - Surface Registry (for routing Ghostty callbacks)

    /// Registries to find a view from Ghostty callbacks: by surface pointer (app action
    /// callbacks) and by the surface's userdata ID (pty callbacks). Entries are weak so a
    /// closed tab's view, and with it the Ghostty surface, can be freed; they used to be
    /// strong and were only removed in deinit, which therefore never ran.
    /// Access must be synchronized via registryLock since Ghostty callbacks may come from any thread
    private final class WeakView {
        weak var view: TerminalSurfaceView?
        init(_ view: TerminalSurfaceView) { self.view = view }
    }
    private static var surfaceRegistry: [UnsafeRawPointer: WeakView] = [:]
    private static var idRegistry: [UInt: WeakView] = [:]
    private static var nextRegistryID: UInt = 1
    private static let registryLock = NSLock()

    /// Surface userdata: an ID rather than a pointer to the view, so a callback that
    /// fires while the view is being freed finds nothing instead of a dead object
    private var registryID: UInt = 0

    /// Look up surface view by Ghostty surface pointer (thread-safe)
    static func find(surface: ghostty_surface_t) -> TerminalSurfaceView? {
        let ptr = UnsafeRawPointer(surface)
        registryLock.lock()
        defer { registryLock.unlock() }
        return surfaceRegistry[ptr]?.view
    }

    /// Look up a surface view from a pty callback's userdata. Main thread only, so the
    /// strong reference it returns can't end up being the last one off the main thread.
    private static func find(userdata: UnsafeMutableRawPointer?) -> TerminalSurfaceView? {
        dispatchPrecondition(condition: .onQueue(.main))
        let id = UInt(bitPattern: userdata)
        registryLock.lock()
        defer { registryLock.unlock() }
        return idRegistry[id]?.view
    }

    #if DEBUG
    /// Live views, to spot leaks in the logs
    private static var liveCount = 0
    #endif

    // MARK: - Published Properties

    @Published var title: String = "Terminal"
    @Published var healthy: Bool = true
    @Published var error: Error? = nil

    // MARK: - Ghostty Surface

    /// Session ID for debugging (passed from TerminalSurface)
    var sessionId: String = "unknown"

    private(set) var surface: ghostty_surface_t?

    /// Returns true if a TUI app has enabled mouse tracking (DECSET 1000/1002/1003)
    /// When true, touch events should be forwarded to the app instead of handled locally
    var isMouseCaptured: Bool {
        guard let surface = self.surface else { return false }
        return ghostty_surface_mouse_captured(surface)
    }

    // MARK: - Terminal Size

    /// Current terminal grid size (rows, columns)
    private(set) var terminalSize: (rows: UInt16, columns: UInt16) = (24, 80)

    /// Size the terminal has actually resized to (from the pty resize callback); what the
    /// remote should see
    private var appliedTerminalSize: (rows: UInt16, columns: UInt16)?

    /// Callback when terminal grid size changes (for SSH window resize)
    var onTerminalSizeChanged: ((UInt16, UInt16) -> Void)?

    /// Callback when terminal sets title via OSC escape sequence
    var onTitleChanged: ((String) -> Void)?

    /// Callback when user scrolls near the top of scrollback (for lazy loading)
    /// Called with the current offset from top (0 = at top)
    var onScrollNearTop: ((UInt) -> Void)?

    /// Threshold in rows for triggering onScrollNearTop (default: 100 rows from top)
    var scrollNearTopThreshold: UInt = 100

    /// Callback when active state changes (for power management)
    /// Called with true when tab becomes active, false when inactive
    var onActiveStateChanged: ((Bool) -> Void)?

    // MARK: - Font Size

    /// Current font size in points (tracked for persistence)
    private var currentFontSize: Float = FontSizePreference.current

    /// Callback when font size changes (for per-session persistence)
    var onFontSizeChanged: ((Float) -> Void)?

    // MARK: - Power Management

    /// Subscription to power mode changes
    private var powerModeObserver: AnyCancellable?

    // MARK: - UITextInputTraits

    var keyboardType: UIKeyboardType = .asciiCapable
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    // MARK: - Software Keyboard Control

    /// Whether the software keyboard is manually hidden (keeps first responder for hardware keyboard)
    private var isSoftwareKeyboardHidden = false

    /// Flag to ignore spurious keyboardWillHide during show transition
    private var isShowingKeyboardTransition = false

    /// Flag to ignore spurious keyboard notifications during rotation
    private var isRotating = false

    /// Empty view to replace keyboard when hidden (zero height to avoid gray bar)
    /// Frame-sized, no Auto Layout: iOS re-hosts input views in the keyboard's own window
    /// when the keyboard resumes, and a view carrying its own constraints there is fragile.
    private let emptyInputView: UIView = {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 0))
        view.autoresizingMask = []
        return view
    }()

    /// Constraint for positioning accessory bar above keyboard
    private var accessoryBarBottomConstraint: NSLayoutConstraint?
    private lazy var accessoryBarHeightConstraint = accessoryBar.heightAnchor.constraint(equalToConstant: accessoryBar.height)

    /// Override inputView to control software keyboard visibility
    override var inputView: UIView? {
        if isSoftwareKeyboardHidden {
            return emptyInputView  // Empty view = no keyboard
        }
        return nil  // nil = default keyboard
    }

    /// Hide the software keyboard without resigning first responder
    func hideSoftwareKeyboard() {
        Logger.clauntty.debugOnly("[KB] hideSoftwareKeyboard() called, isSoftwareKeyboardHidden=\(self.isSoftwareKeyboardHidden)")
        guard !isSoftwareKeyboardHidden else { return }
        isSoftwareKeyboardHidden = true
        reloadInputViews()
        accessoryBar.setKeyboardVisible(false)
        keyboardHeight = 0
        updateSizeForKeyboard()
        updateAccessoryBarPosition(keyboardVisible: false, keyboardHeight: 0)
        Logger.clauntty.debugOnly("[KB] hideSoftwareKeyboard() - set flag=true, accessoryBar COLLAPSED")
    }

    /// Show the software keyboard
    func showSoftwareKeyboard() {
        Logger.clauntty.debugOnly("[KB] showSoftwareKeyboard() called, isSoftwareKeyboardHidden=\(self.isSoftwareKeyboardHidden), barShown=\(self.accessoryBar.isKeyboardShown)")

        // Allow show if keyboard was manually hidden OR if bar is collapsed (e.g., after Cmd+K)
        guard isSoftwareKeyboardHidden || !accessoryBar.isKeyboardShown else {
            Logger.clauntty.debugOnly("[KB] showSoftwareKeyboard() skipped - keyboard already shown")
            return
        }

        isSoftwareKeyboardHidden = false
        isShowingKeyboardTransition = true  // Ignore spurious hide notifications

        // Tell iOS to reload input views BEFORE becoming first responder
        // This ensures inputView returns nil (default keyboard) instead of emptyInputView
        reloadInputViews()

        // Force keyboard to appear by resigning and re-becoming first responder
        // This is necessary after Cmd+K or other external keyboard dismissal
        if isFirstResponder {
            Logger.clauntty.debugOnly("[KB] showSoftwareKeyboard() - resigning and re-becoming first responder")
            _ = resignFirstResponder()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                _ = self?.becomeFirstResponder()
                // Reload input views again after becoming first responder to be sure
                self?.reloadInputViews()
            }
        } else {
            // Not first responder - just become it
            _ = becomeFirstResponder()
            reloadInputViews()
        }
        Logger.clauntty.debugOnly("[KB] showSoftwareKeyboard() - waiting for keyboardWillShow")

        // Timeout: if keyboard doesn't show within 0.5s, reset state
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            if self.isShowingKeyboardTransition {
                Logger.clauntty.debugOnly("[KB] showSoftwareKeyboard timeout - keyboard didn't appear, resetting state")
                self.isShowingKeyboardTransition = false
                self.isSoftwareKeyboardHidden = true
                self.accessoryBar.setKeyboardVisible(false)
                self.updateAccessoryBarPosition(keyboardVisible: false, keyboardHeight: 0)
            }
        }
    }

    /// Set up accessory bar in the window (so it appears above keyboard)
    /// Called from didMoveToWindow when we have a window
    private func setupAccessoryBarInWindow() {
        guard let window = window else { return }

        // Only set up once
        guard accessoryBar.superview == nil else { return }

        accessoryBar.translatesAutoresizingMaskIntoConstraints = false
        // Above every SwiftUI view, the launch animation too: invisible until that's over
        accessoryBar.alpha = MonitorLaunch.isPlaying ? 0 : 1
        window.addSubview(accessoryBar)

        accessoryBarBottomConstraint = accessoryBar.bottomAnchor.constraint(equalTo: window.bottomAnchor, constant: -8)
        // topPadding + barHeight + bottomPadding; shorter in landscape
        accessoryBarHeightConstraint.constant = accessoryBar.height

        NSLayoutConstraint.activate([
            // Full width spanning the window (minus safe area handled inside the view)
            accessoryBar.leadingAnchor.constraint(equalTo: window.leadingAnchor),
            accessoryBar.trailingAnchor.constraint(equalTo: window.trailingAnchor),
            accessoryBarHeightConstraint,
            accessoryBarBottomConstraint!
        ])
        Logger.clauntty.debugOnly("[KB] Added accessory bar to window")
    }

    /// Update accessory bar position based on keyboard state
    private func updateAccessoryBarPosition(keyboardVisible: Bool, keyboardHeight: CGFloat) {
        // Position bar above keyboard when visible, at bottom when hidden
        let bottomOffset: CGFloat
        if keyboardVisible && keyboardHeight > 0 {
            // Above keyboard (keyboard height from bottom of window)
            bottomOffset = -keyboardHeight
        } else {
            // At bottom of screen (above safe area)
            let safeBottom = window?.safeAreaInsets.bottom ?? 0
            bottomOffset = -safeBottom - 8
        }

        accessoryBarBottomConstraint?.constant = bottomOffset
        Logger.clauntty.verbose("[KB] updateAccessoryBarPosition: keyboardVisible=\(keyboardVisible), kbHeight=\(Int(keyboardHeight)), bottomOffset=\(Int(bottomOffset))")
    }

    // MARK: - SSH Data Flow

    /// Callback for keyboard input - send this data to SSH
    var onTextInput: ((Data) -> Void)? {
        didSet {
            // Also wire up the accessory bar
            accessoryBar.onKeyInput = { [weak self] data in
                self?.onTyped?()
                self?.onTextInput?(data)
            }
        }
    }

    /// The user typed or pasted (not the terminal answering a query): the pane's time
    var onTyped: (() -> Void)?

    /// Callback for image paste: uploads the image to the remote host and returns its
    /// path there, which is then pasted
    var onImagePaste: ((UIImage) async -> String?)?

    /// Keyboard accessory bar with terminal keys
    private let accessoryBar: KeyboardAccessoryView = {
        let bar = KeyboardAccessoryView(frame: CGRect(x: 0, y: 0, width: 0, height: 74))
        return bar
    }()

    /// Set up accessory bar keyboard callbacks
    private func setupAccessoryBarCallbacks() {
        accessoryBar.onModifiedEnter = { [weak self] ctrl, option in
            var mods = GHOSTTY_MODS_NONE.rawValue
            if ctrl { mods |= GHOSTTY_MODS_CTRL.rawValue }
            if option { mods |= GHOSTTY_MODS_ALT.rawValue }
            self?.sendEnterKey(mods: ghostty_input_mods_e(rawValue: mods))
        }
        accessoryBar.onDismissKeyboard = { [weak self] in
            self?.hideSoftwareKeyboard()
        }
        accessoryBar.onShowKeyboard = { [weak self] in
            self?.showSoftwareKeyboard()
        }
        // Rotated: the bar is shorter in landscape, and the terminal keeps that much less
        accessoryBar.onHeightChange = { [weak self] in
            guard let self else { return }
            self.accessoryBarHeightConstraint.constant = self.accessoryBar.height
            // After the layout pass that noticed
            DispatchQueue.main.async { self.updateSizeForKeyboard() }
        }

        // Wire up voice input - send transcribed text to terminal
        accessoryBar.onVoiceInput = { [weak self] text in
            guard let self = self, let data = text.data(using: .utf8) else { return }
            self.onTyped?()
            self.onTextInput?(data)
        }

        // Wire up model download prompt
        accessoryBar.onPromptModelDownload = { [weak self] in
            self?.promptSpeechModelDownload()
        }

        // Wire up recording callbacks
        accessoryBar.onStartRecording = {
            SpeechManager.shared.startRecording()
        }

        accessoryBar.onStopRecording = { [weak self] in
            Task { @MainActor in
                if let text = await SpeechManager.shared.stopRecording() {
                    self?.accessoryBar.onVoiceInput?(text)
                }
            }
        }

        accessoryBar.onCancelRecording = {
            SpeechManager.shared.stopRecordingWithoutTranscription()
        }

        // Update accessory bar with initial speech model state
        updateSpeechModelState()

        // Observe speech model state changes
        speechModelObserver = NotificationCenter.default.addObserver(
            forName: .speechModelStateChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateSpeechModelState()
        }

        NotificationCenter.default.addObserver(
            forName: .launchAnimationFinished,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            UIView.animate(withDuration: 0.2) { self?.accessoryBar.alpha = 1 }
        }

        // Listen for global hide notification (when switching to web tab or tab selector)
        NotificationCenter.default.addObserver(
            forName: .hideAllAccessoryBars,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            Logger.clauntty.debugOnly("[TAB_SELECTOR] hideAllAccessoryBars received by \(self.sessionId), isFirstResponder=\(self.isFirstResponder), isActiveTab=\(self.isActiveTab)")

            // Mark as inactive to prevent delayed becomeFirstResponder calls
            self.isActiveTab = false
            self.clearWindowSelection()

            self.accessoryBar.isHidden = true
            self.accessoryBar.isUserInteractionEnabled = false
            if self.isFirstResponder {
                Logger.clauntty.debugOnly("[TAB_SELECTOR] \(self.sessionId) resigning first responder")
                let result = self.resignFirstResponder()
                Logger.clauntty.debugOnly("[TAB_SELECTOR] \(self.sessionId) resignFirstResponder result=\(result)")
            }
        }
    }

    private var speechModelObserver: NSObjectProtocol?

    private func updateSpeechModelState() {
        let state = SpeechManager.shared.modelState

        switch state {
        case .ready:
            accessoryBar.setSpeechModelReady(true)
            accessoryBar.setSpeechModelDownloading(false)
        case .downloading(let progress):
            accessoryBar.setSpeechModelReady(false)
            accessoryBar.setSpeechModelDownloading(true)
            accessoryBar.setDownloadProgress(progress)
        case .notDownloaded, .failed:
            accessoryBar.setSpeechModelReady(false)
            accessoryBar.setSpeechModelDownloading(false)
        }
    }

    private func promptSpeechModelDownload() {
        // Post notification to show download confirmation
        // This will be handled by the view hierarchy (e.g., TerminalView or ContentView)
        NotificationCenter.default.post(name: .promptSpeechModelDownload, object: nil)
    }

    // We don't use inputAccessoryView - we manage the accessory bar as our own subview
    // This gives us full control over positioning and avoids iOS ownership issues

    // MARK: - Initialization

    init(frame: CGRect, app: ghostty_app_t?, initialFontSize: Float? = nil) {
        super.init(frame: frame)

        // Set font size from session preference, or fall back to global default
        let fontSize = initialFontSize ?? FontSizePreference.current
        self.currentFontSize = fontSize

        setupView()
        setupAccessoryBarCallbacks()
        // Accessory bar setup happens in didMoveToWindow when we have a window

        guard let app = app else {
            Logger.clauntty.error("TerminalSurfaceView: No app provided")
            return
        }

        // Create surface configuration for iOS
        Self.registryLock.lock()
        registryID = Self.nextRegistryID
        Self.nextRegistryID += 1
        Self.idRegistry[registryID] = WeakView(self)
        Self.registryLock.unlock()

        var config = ghostty_surface_config_new()
        config.userdata = UnsafeMutableRawPointer(bitPattern: registryID)
        config.platform_tag = GHOSTTY_PLATFORM_IOS
        config.platform = ghostty_platform_u(ios: ghostty_platform_ios_s(
            uiview: Unmanaged.passUnretained(self).toOpaque()
        ))
        config.scale_factor = UIScreen.main.scale
        // Use session's font size
        config.font_size = fontSize

        // Create the surface
        guard let surface = ghostty_surface_new(app, &config) else {
            Logger.clauntty.error("ghostty_surface_new failed")
            return
        }

        self.surface = surface

        // The size is the user's (a pinch, remembered), not the config's: set it as a pinch
        // does, so Ghostty keeps it when the app's config changes (a new theme). Created at
        // it, Ghostty took it for the config's and reset it to the default.
        let fontAction = "set_font_size:\(fontSize)"
        terminalIOQueue.async {
            _ = ghostty_surface_binding_action(surface, fontAction, UInt(fontAction.utf8.count))
        }

        // Ghostty's Metal renderer adds its IOSurfaceLayer to our layer during
        // ghostty_surface_new. Track it so we can size it (see sizeDidChange).
        adoptGhosttySublayer()

        // Set up the PTY input callback for iOS
        // This routes mouse events and other PTY input through to SSH
        // IMPORTANT: This callback is called from Ghostty's internal thread,
        // so we must dispatch to main thread for Session (which is @MainActor)
        ghostty_surface_set_pty_input_callback(surface) { (userdata, data, len) in
            guard len > 0, let data = data else { return }
            let inputData = Data(bytes: data, count: Int(len))
            // Log PTY input - show first 50 bytes hex for debugging paste
            let hexPreview = inputData.prefix(50).map { String(format: "%02X", $0) }.joined(separator: " ")
            Logger.clauntty.verbose("[PTY_INPUT] \(inputData.count) bytes, first 50: \(hexPreview)")
            // Forward to SSH via the same callback as keyboard input
            // Must dispatch to main thread since Session is @MainActor
            DispatchQueue.main.async {
                TerminalSurfaceView.find(userdata: userdata)?.onTextInput?(inputData)
            }
        }

        // Resize the remote (SSH window change) only once the terminal itself has resized.
        // ghostty_surface_set_size applies the resize later on the termio thread (after a
        // 25ms coalescing delay); telling the remote earlier let a full-screen app's redraw
        // for the new size land in the old one (Claude Code's 29-row frame clamped to 8
        // rows after rotating to portrait). Called on the termio thread.
        ghostty_surface_set_pty_resize_callback(surface) { (userdata, columns, rows, _, _) in
            DispatchQueue.main.async {
                guard let view = TerminalSurfaceView.find(userdata: userdata) else { return }
                Logger.clauntty.debugOnly("TAB_SWITCH[\(view.sessionId)]: terminal resized to \(columns)x\(rows), notifying SSH")
                view.appliedTerminalSize = (rows, columns)
                view.onTerminalSizeChanged?(rows, columns)
                view.releaseHeldOutput(resizedTo: (rows, columns))
            }
        }

        // Register in static registry for Ghostty callback routing (thread-safe)
        let ptr = UnsafeRawPointer(surface)
        Self.registryLock.lock()
        Self.surfaceRegistry[ptr] = WeakView(self)
        Self.registryLock.unlock()

        #if DEBUG
        Self.liveCount += 1
        Logger.clauntty.debugOnly("TerminalSurfaceView created [\(self.sessionId)], live=\(Self.liveCount)")
        #endif

        // Set initial power mode
        updatePowerMode(PowerManager.shared.currentMode)

        Logger.clauntty.debugOnly("Terminal surface created successfully")
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupView()
        setupAccessoryBarCallbacks()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
        setupAccessoryBarCallbacks()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        powerModeObserver?.cancel()

        // Remove accessory bar from window
        accessoryBar.removeFromSuperview()

        Self.registryLock.lock()
        Self.idRegistry.removeValue(forKey: registryID)
        if let surface = self.surface {
            Self.surfaceRegistry.removeValue(forKey: UnsafeRawPointer(surface))
        }
        Self.registryLock.unlock()

        if let surface = self.surface {
            #if DEBUG
            Self.liveCount -= 1
            Logger.clauntty.debugOnly("TerminalSurfaceView freed [\(self.sessionId)], live=\(Self.liveCount)")
            #endif
            // Free after work already queued on terminalIOQueue, which captured the raw
            // surface (output writes, font changes), then on the main thread like the rest
            // of UIKit/CoreAnimation teardown. Ghostty only used this view at creation (to
            // add its layer), so the surface can outlive it briefly.
            let surfaceToFree = SendableSurface(surface)
            terminalIOQueue.async {
                DispatchQueue.main.async {
                    ghostty_surface_free(surfaceToFree.surface)
                }
            }
        }
    }

    // MARK: - Keyboard Handling

    /// Current keyboard height (0 when hidden)
    private var keyboardHeight: CGFloat = 0

    private func setupKeyboardNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardWillShow(_:)),
            name: UIResponder.keyboardWillShowNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardWillHide(_:)),
            name: UIResponder.keyboardWillHideNotification,
            object: nil
        )
    }

    @objc private func keyboardWillShow(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let keyboardFrame = userInfo[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
            return
        }

        // Track keyboard frame height for accessory bar positioning
        // Note: We don't use this to subtract from terminal size because the terminal view
        // doesn't extend to the keyboard area (SwiftUI handles the layout)
        let keyboardFrameHeight = keyboardFrame.height

        Logger.clauntty.verbose("[KB] keyboardWillShow: kbFrame=\(Int(keyboardFrame.width))x\(Int(keyboardFrame.height)), bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height)), isSoftwareKeyboardHidden=\(self.isSoftwareKeyboardHidden)")

        // Only treat as "real" keyboard if the keyboard height is substantial (>100 = actual keyboard, not just accessory bar)
        let isRealKeyboard = keyboardFrameHeight > 100

        // Track if keyboard is visible (for accessory bar state) - don't use for terminal size
        let wasKeyboardVisible = keyboardHeight > 0
        if isRealKeyboard {
            keyboardHeight = keyboardFrameHeight  // Store for accessory bar positioning
        }

        // Update terminal size if keyboard visibility changed (affects accessory bar reserve)
        if wasKeyboardVisible != isRealKeyboard {
            Logger.clauntty.verbose("[KB] Keyboard visibility changed: \(wasKeyboardVisible) -> \(isRealKeyboard)")
            updateSizeForKeyboard()
        }

        // Only expand accessory bar for real keyboard, not just accessory bar height changes
        if isRealKeyboard {
            // Clear the transition flag - keyboard successfully shown
            isShowingKeyboardTransition = false

            // If user had manually hidden keyboard (via button), but iOS is now showing
            // a real keyboard (via Cmd+K or other), respect that and clear our flag
            if isSoftwareKeyboardHidden {
                Logger.clauntty.verbose("[KB] Real keyboard appeared while flag=hidden, clearing flag (Cmd+K case)")
                isSoftwareKeyboardHidden = false
            }

            accessoryBar.setKeyboardVisible(true)
            updateAccessoryBarPosition(keyboardVisible: true, keyboardHeight: keyboardFrame.height)
            Logger.clauntty.verbose("[KB] accessoryBar.setKeyboardVisible(true) - EXPANDED")
        } else {
            Logger.clauntty.verbose("[KB] Skipping expand - not real keyboard (height=\(Int(keyboardFrameHeight)))")
        }
    }

    @objc private func keyboardWillHide(_ notification: Notification) {
        Logger.clauntty.verbose("[KB] keyboardWillHide: bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height)), isSoftwareKeyboardHidden=\(self.isSoftwareKeyboardHidden), isShowingTransition=\(self.isShowingKeyboardTransition), isRotating=\(self.isRotating)")

        // Ignore spurious hide notifications during show transition
        if isShowingKeyboardTransition {
            Logger.clauntty.verbose("[KB] keyboardWillHide IGNORED - in show transition")
            return
        }

        // Ignore spurious hide notifications during rotation
        if isRotating {
            Logger.clauntty.verbose("[KB] keyboardWillHide IGNORED - during rotation")
            return
        }

        // Ignore if we've manually hidden the keyboard (we already handled it)
        if isSoftwareKeyboardHidden {
            Logger.clauntty.verbose("[KB] keyboardWillHide IGNORED - already manually hidden")
            return
        }

        // Keyboard was hidden externally (e.g., Cmd+K)
        // Only collapse bar if it's currently expanded
        if accessoryBar.isKeyboardShown {
            if keyboardHeight != 0 {
                keyboardHeight = 0
                Logger.clauntty.verbose("[KB] Keyboard height changed: 0")
                updateSizeForKeyboard()
            }
            accessoryBar.setKeyboardVisible(false)
            updateAccessoryBarPosition(keyboardVisible: false, keyboardHeight: 0)
            Logger.clauntty.verbose("[KB] accessoryBar.setKeyboardVisible(false) - COLLAPSED (external hide)")
        } else {
            Logger.clauntty.verbose("[KB] keyboardWillHide IGNORED - bar already collapsed")
        }
    }

    /// Height to reserve for accessory bar when keyboard is visible (expanded bar)
    /// The bar is positioned above the keyboard but still within our view bounds
    private var expandedAccessoryBarHeight: CGFloat { accessoryBar.height }  // topPadding + barHeight + bottomPadding

    /// Height to reserve for accessory bar when keyboard is hidden (collapsed bar)
    /// Includes safe area margin since bar is at bottom of screen
    private var collapsedAccessoryBarHeight: CGFloat { accessoryBar.height + 8 }  // the bar + 8pt margin for safe area

    private func updateSizeForKeyboard() {
        // Recalculate size accounting for accessory bar position
        //
        // The accessory bar is ALWAYS within our view bounds (it's a window subview
        // positioned above the keyboard or at the bottom of screen).
        // We must ALWAYS reserve space for it, just different amounts:
        //
        // When keyboard is VISIBLE:
        //   - SwiftUI adjusts our bounds to be the space ABOVE the keyboard
        //   - The accessory bar is positioned just above the keyboard, within our bounds
        //   - Reserve space for the expanded bar
        //
        // When keyboard is HIDDEN:
        //   - Our bounds are nearly full screen
        //   - The accessory bar is at the bottom of screen, within our bounds
        //   - Reserve space for the collapsed bar (includes safe area margin)
        let accessoryBarReserve: CGFloat = keyboardHeight > 0 ? expandedAccessoryBarHeight : collapsedAccessoryBarHeight
        let effectiveSize = CGSize(
            width: bounds.width,
            height: bounds.height - accessoryBarReserve
        )
        let safeInsets = safeAreaInsets
        Logger.clauntty.verbose("[KB] updateSizeForKeyboard: bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height)), kbVisible=\(self.keyboardHeight > 0), barReserve=\(Int(accessoryBarReserve)), effectiveSize=\(Int(effectiveSize.width))x\(Int(effectiveSize.height)), safeArea=(t:\(Int(safeInsets.top)),b:\(Int(safeInsets.bottom)),l:\(Int(safeInsets.left)),r:\(Int(safeInsets.right)))")
        sizeDidChange(effectiveSize)
    }

    private func setupView() {
        // Set background color from current theme
        updateBackgroundColor()

        // Enable user interaction for keyboard
        isUserInteractionEnabled = true

        // Listen for keyboard show/hide to resize terminal
        setupKeyboardNotifications()

        // Listen for app lifecycle to stop rendering when backgrounded
        setupAppLifecycleNotifications()

        // Listen for theme changes to update background color
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(themeDidChange(_:)),
            name: .themeDidChange,
            object: nil
        )

        // Add tap gesture for keyboard and paste menu
        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tapGesture)

        // Add scroll gesture (one-finger drag to scroll terminal history)
        let scrollGesture = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
        scrollGesture.minimumNumberOfTouches = 1
        scrollGesture.maximumNumberOfTouches = 1
        addGestureRecognizer(scrollGesture)

        // Add long press gesture for text selection
        let longPressGesture = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPressGesture.minimumPressDuration = 0.3
        addGestureRecognizer(longPressGesture)

        // Allow scroll and long press to work together
        scrollGesture.require(toFail: longPressGesture)
        tapGesture.require(toFail: longPressGesture)

        // Add pinch gesture for font resizing
        let pinchGesture = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinchGesture)

        // Add two-finger tap gesture for right-click (TUI context menus)
        let twoFingerTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTapGesture.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerTapGesture)
        // Single tap waits for two-finger tap to fail
        tapGesture.require(toFail: twoFingerTapGesture)

        // Subscribe to power mode changes for battery optimization
        setupPowerModeObserver()

        // Setup selection handles for adjusting text selection
        setupSelectionHandles()
    }

    // MARK: - App Lifecycle (Background/Foreground)

    private func setupAppLifecycleNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func appDidEnterBackground() {
        isAppBackgrounded = true
        guard let surface = self.surface else { return }
        // Tell Ghostty the surface is not visible - stops the renderer
        // This prevents the renderer from holding mutex when iOS suspends threads
        ghostty_surface_set_occlusion(surface, false)
        Logger.clauntty.debugOnly("Surface occluded (app backgrounded)")
    }

    @objc private func appWillEnterForeground() {
        isAppBackgrounded = false
        guard let surface = self.surface else { return }
        // Only resume rendering if this is the active tab
        // Inactive tabs stay occluded to prevent mutex contention
        if isActiveTab {
            ghostty_surface_set_occlusion(surface, true)
            Logger.clauntty.debugOnly("Surface visible (app foregrounded, active tab)")

            // Force a redraw once the app is active again (appDidBecomeActive). This fixes
            // frozen TUI apps (Claude Code spinner/timer) that stopped updating. Not done here:
            // UIKit re-activates the keyboard during willEnterForeground, and touching the
            // first responder's view mid-resume has crashed Auto Layout.
            needsRedrawAfterForeground = true
        } else {
            Logger.clauntty.debugOnly("Surface stays occluded (app foregrounded, inactive tab)")
        }
    }

    // MARK: - Power Mode

    private func setupPowerModeObserver() {
        // Subscribe to power mode changes on main thread
        powerModeObserver = PowerManager.shared.$currentMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                self?.updatePowerMode(mode)
            }
    }

    /// Update the Ghostty surface's power mode for battery optimization
    private func updatePowerMode(_ mode: PowerMode) {
        guard let surface = self.surface else { return }
        let ghosttyMode = ghostty_power_mode_e(rawValue: UInt32(mode.rawValue))
        ghostty_surface_set_power_mode(surface, ghosttyMode)
        Logger.clauntty.debugOnly("Terminal power mode updated: \(String(describing: mode))")
    }

    // MARK: - Theme

    /// Update background color to match current theme
    private func updateBackgroundColor() {
        if let theme = ThemeManager.shared.theme(withId: UserDefaults.standard.string(forKey: "selectedThemeId") ?? "") {
            backgroundColor = UIColor(theme.backgroundColor)
        } else if let defaultTheme = ThemeManager.shared.defaultTheme(for: UITraitCollection.current.userInterfaceStyle) {
            backgroundColor = UIColor(defaultTheme.backgroundColor)
        } else {
            // Fallback to Ghostty's default background color (#282C34)
            backgroundColor = UIColor(red: 40/255.0, green: 44/255.0, blue: 52/255.0, alpha: 1.0)
        }
    }

    @objc private func themeDidChange(_ notification: Notification) {
        if let theme = notification.object as? Theme {
            backgroundColor = UIColor(theme.backgroundColor)
            Logger.clauntty.debugOnly("Terminal background updated for theme: \(theme.name)")
        }
    }

    // MARK: - Pinch to Zoom (Font Resize)

    /// Accumulated scale for pinch gesture
    private var pinchAccumulatedScale: CGFloat = 1.0

    /// Threshold for triggering a font size change
    private let pinchScaleThreshold: CGFloat = 0.15

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        // At another device's grid the terminal is scaled to fit: bigger cells would only
        // be scaled down more
        guard let surface = self.surface, otherDeviceGrid == nil else { return }

        switch gesture.state {
        case .began:
            pinchAccumulatedScale = 1.0

        case .changed:
            let scale = gesture.scale
            gesture.scale = 1.0  // Reset for incremental tracking

            pinchAccumulatedScale *= scale

            // Check if we've crossed a threshold
            if pinchAccumulatedScale > 1.0 + pinchScaleThreshold {
                // Increase font size
                increaseFontSize(surface: surface)
                pinchAccumulatedScale = 1.0
            } else if pinchAccumulatedScale < 1.0 - pinchScaleThreshold {
                // Decrease font size
                decreaseFontSize(surface: surface)
                pinchAccumulatedScale = 1.0
            }

        case .ended, .cancelled:
            pinchAccumulatedScale = 1.0

        default:
            break
        }
    }

    private func increaseFontSize(surface: ghostty_surface_t) {
        let action = "increase_font_size:1"
        // Dispatch to background queue to avoid potential main thread blocking
        terminalIOQueue.async { [weak self] in
            let success = ghostty_surface_binding_action(surface, action, UInt(action.utf8.count))
            if success {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.currentFontSize = min(self.currentFontSize + 1, 36)
                    FontSizePreference.save(self.currentFontSize)
                    self.onFontSizeChanged?(self.currentFontSize)
                    Logger.clauntty.debugOnly("Font size increased to \(self.currentFontSize)")
                    // Notify SSH of new terminal size after font change
                    self.notifyTerminalSizeChanged(surface: surface)
                    // Update selection handles after font change (positions change)
                    self.scheduleSelectionHandleUpdate()
                }
            }
        }
    }

    private func decreaseFontSize(surface: ghostty_surface_t) {
        let action = "decrease_font_size:1"
        // Dispatch to background queue to avoid potential main thread blocking
        terminalIOQueue.async { [weak self] in
            let success = ghostty_surface_binding_action(surface, action, UInt(action.utf8.count))
            if success {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.currentFontSize = max(self.currentFontSize - 1, 6)
                    FontSizePreference.save(self.currentFontSize)
                    self.onFontSizeChanged?(self.currentFontSize)
                    Logger.clauntty.debugOnly("Font size decreased to \(self.currentFontSize)")
                    // Notify SSH of new terminal size after font change
                    self.notifyTerminalSizeChanged(surface: surface)
                    // Update selection handles after font change (positions change)
                    self.scheduleSelectionHandleUpdate()
                }
            }
        }
    }

    /// Reset font size to default (9pt)
    func resetFontSize() {
        guard let surface = self.surface else { return }
        let action = "reset_font_size"
        // Dispatch to background queue to avoid potential main thread blocking
        terminalIOQueue.async { [weak self] in
            let success = ghostty_surface_binding_action(surface, action, UInt(action.utf8.count))
            if success {
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.currentFontSize = 9.0  // Use actual default
                    FontSizePreference.reset()
                    self.onFontSizeChanged?(self.currentFontSize)
                    Logger.clauntty.debugOnly("Font size reset to default")
                    // Notify SSH of new terminal size after font change
                    self.notifyTerminalSizeChanged(surface: surface)
                }
            }
        }
    }

    /// Query new terminal size and notify callback if changed
    private func notifyTerminalSizeChanged(surface: ghostty_surface_t) {
        // Small delay to let Ghostty recalculate after font change
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self else { return }

            let surfaceSize = ghostty_surface_size(surface)
            let newRows = surfaceSize.rows
            let newCols = surfaceSize.columns

            if newRows != self.terminalSize.rows || newCols != self.terminalSize.columns {
                // The remote is told from the pty resize callback
                self.terminalSize = (newRows, newCols)
                Logger.clauntty.debugOnly("Font change: terminal now \(newCols)x\(newRows)")
            }
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: self)

        // Another device has the pane: a tap takes it back (its size, then the keyboard).
        // Not a click: the terminal is scaled, so the point would land elsewhere.
        if otherDeviceGrid != nil {
            onUseHere?()
            if !isFirstResponder {
                _ = becomeFirstResponder()
            }
            return
        }

        // Clear any existing selection
        clearSelection()

        // If edit menu is visible, dismiss it and don't show a new one
        if isEditMenuVisible {
            dismissEditMenu()
            return
        }

        // If TUI app has mouse tracking enabled, send left-click to app
        let captured = isMouseCaptured
        Logger.clauntty.verbose("[MOUSE] handleTap: isMouseCaptured=\(captured), location=(\(Int(location.x)), \(Int(location.y)))")

        if captured {
            guard let surface = self.surface else { return }
            Logger.clauntty.verbose("[MOUSE] sending left-click to TUI app")
            ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), GHOSTTY_MODS_NONE)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
            // Ensure keyboard is shown for TUI input
            if !isFirstResponder {
                _ = becomeFirstResponder()
            }
            return
        }

        // Become first responder to show keyboard
        if !isFirstResponder {
            _ = becomeFirstResponder()
        }

        // Show paste menu if clipboard has content (tap anywhere to paste)
        let hasContent = UIPasteboard.general.hasStrings || UIPasteboard.general.hasImages
        if hasContent {
            showEditMenu(at: location)
        }
    }

    /// Handle two-finger tap for right-click (TUI context menus)
    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        guard let surface = self.surface else { return }
        let location = gesture.location(in: self)

        // Send right-click (for TUI context menus like lazygit)
        ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), GHOSTTY_MODS_NONE)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, GHOSTTY_MODS_NONE)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, GHOSTTY_MODS_NONE)
    }

    /// Check if a point is near the cursor position
    private func isNearCursor(_ point: CGPoint) -> Bool {
        guard let surface = self.surface else { return false }

        // Get cursor position from Ghostty (IME point = cursor location)
        var x: Double = 0
        var y: Double = 0
        var width: Double = 0
        var height: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)

        // Define a hit area around the cursor (generous for touch)
        let hitRadius: CGFloat = 50.0
        let cursorRect = CGRect(
            x: CGFloat(x) - hitRadius,
            y: CGFloat(y) - hitRadius,
            width: CGFloat(width) + hitRadius * 2,
            height: CGFloat(height) + hitRadius * 2
        )

        return cursorRect.contains(point)
    }

    /// Clear the current selection. Not with a click: a TUI that takes the mouse would get
    /// it, and with Shift Ghostty extends the selection instead.
    private func clearSelection() {
        guard let surface = self.surface else { return }
        ghostty_surface_clear_selection(surface)
        hideSelectionHandles()
    }

    // MARK: - Selection & Copy/Paste

    /// Track if we're in selection mode
    private var isSelecting = false

    /// Track if edit menu is currently visible
    private var isEditMenuVisible = false
    /// The menu was opened for a selection (Copy), and closes when it goes
    private var menuHasSelection = false

    /// Selection handle views for adjusting selection bounds
    private lazy var startHandle: SelectionHandleView = {
        let handle = SelectionHandleView(type: .start)
        handle.isHidden = true
        handle.onDragBegan = { [weak self] in
            self?.handleSelectionHandleDragBegan()
        }
        handle.onDrag = { [weak self] point in
            self?.handleStartHandleDrag(to: point)
        }
        handle.onDragEnded = { [weak self] in
            self?.handleSelectionHandleDragEnded()
        }
        return handle
    }()

    private lazy var endHandle: SelectionHandleView = {
        let handle = SelectionHandleView(type: .end)
        handle.isHidden = true
        handle.onDragBegan = { [weak self] in
            self?.handleSelectionHandleDragBegan()
        }
        handle.onDrag = { [weak self] point in
            self?.handleEndHandleDrag(to: point)
        }
        handle.onDragEnded = { [weak self] in
            self?.handleSelectionHandleDragEnded()
        }
        return handle
    }()

    /// Track selection bounds for handle dragging
    private var selectionStartPoint: CGPoint = .zero
    private var selectionEndPoint: CGPoint = .zero

    /// Track which handle is being dragged (for continuous drag)
    private enum DraggingHandle { case none, start, end }
    private var draggingHandle: DraggingHandle = .none

    /// Last drag position for final update
    private var lastDragPoint: CGPoint = .zero

    private func setupSelectionHandles() {
        addSubview(startHandle)
        addSubview(endHandle)
    }

    private func showSelectionHandles() {
        guard let surface = self.surface else { return }
        guard ghostty_surface_has_selection(surface) else {
            hideSelectionHandles()
            return
        }

        // Get selection pixel bounds from Ghostty
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else {
            hideSelectionHandles()
            return
        }
        defer { ghostty_surface_free_text(surface, &text) }

        // Check if selection is visible (valid pixel coordinates)
        guard text.tl_px_x >= 0 && text.tl_px_y >= 0 &&
              text.br_px_x >= 0 && text.br_px_y >= 0 else {
            hideSelectionHandles()
            return
        }

        // Store positions for drag handling
        selectionStartPoint = CGPoint(x: text.tl_px_x, y: text.tl_px_y)
        selectionEndPoint = CGPoint(x: text.br_px_x, y: text.br_px_y)

        // Position and show handles
        startHandle.positionAt(selectionStartPoint)
        endHandle.positionAt(selectionEndPoint)

        startHandle.isHidden = false
        endHandle.isHidden = false

        // Bring handles to front (above Metal layer)
        bringSubviewToFront(startHandle)
        bringSubviewToFront(endHandle)

        // Animate appearance
        startHandle.alpha = 0
        endHandle.alpha = 0
        UIView.animate(withDuration: 0.15) {
            self.startHandle.alpha = 1
            self.endHandle.alpha = 1
        }
        startSelectionHandleSync()
    }

    private func hideSelectionHandles() {
        stopSelectionHandleSync()
        startHandle.isHidden = true
        endHandle.isHidden = true
    }

    /// Follows the selection while the handles are up. Ghostty drops a selection on its
    /// own (typing, a paste, a program redrawing the screen, e.g. after switching tabs)
    /// and moves it as output scrolls, and nothing tells the handles, which then stayed
    /// on screen with nothing selected.
    private var selectionHandleSyncTimer: Timer?

    private func startSelectionHandleSync() {
        guard selectionHandleSyncTimer == nil else { return }
        selectionHandleSyncTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncSelectionHandles()
            }
        }
    }

    private func stopSelectionHandleSync() {
        selectionHandleSyncTimer?.invalidate()
        selectionHandleSyncTimer = nil
    }

    private func syncSelectionHandles() {
        // A handle drag owns the positions until it ends
        guard draggingHandle == .none, let surface = self.surface else { return }
        guard ghostty_surface_has_selection(surface) else {
            hideSelectionHandles()
            if isEditMenuVisible && menuHasSelection { dismissEditMenu() }
            return
        }

        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else {
            hideSelectionHandles()
            return
        }
        defer { ghostty_surface_free_text(surface, &text) }

        // Scrolled out of view: hide the handles but keep following, it may come back
        let visible = text.tl_px_x >= 0 && text.tl_px_y >= 0 && text.br_px_x >= 0 && text.br_px_y >= 0
        startHandle.isHidden = !visible
        endHandle.isHidden = !visible
        guard visible else { return }

        selectionStartPoint = CGPoint(x: text.tl_px_x, y: text.tl_px_y)
        selectionEndPoint = CGPoint(x: text.br_px_x, y: text.br_px_y)
        startHandle.positionAt(selectionStartPoint)
        endHandle.positionAt(selectionEndPoint)
    }

    /// Work item for debounced handle updates
    private var handleUpdateWorkItem: DispatchWorkItem?

    /// Schedule a debounced selection handle update (for rapid zoom events)
    private func scheduleSelectionHandleUpdate() {
        // Cancel any pending update
        handleUpdateWorkItem?.cancel()

        // Schedule new update with short delay
        let workItem = DispatchWorkItem { [weak self] in
            self?.updateSelectionHandlePositions()
        }
        handleUpdateWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: workItem)
    }

    /// Update handle positions from current selection bounds (e.g., after font size change)
    private func updateSelectionHandlePositions() {
        guard selectionHandleSyncTimer != nil else { return }  // Only while handles are up
        syncSelectionHandles()
    }

    private func handleSelectionHandleDragBegan() {
        // Dismiss edit menu while dragging
        dismissEditMenu()
    }

    private func handleStartHandleDrag(to point: CGPoint) {
        guard let surface = self.surface else { return }

        // Always update handle position visually (smooth)
        startHandle.positionAt(point)
        lastDragPoint = point

        // On first drag event, start the selection from anchor point
        if draggingHandle != .start {
            draggingHandle = .start
            longPressMods = isMouseCaptured ? GHOSTTY_MODS_SHIFT : GHOSTTY_MODS_NONE
            // A press with Shift while there's a selection extends it from where it began
            ghostty_surface_clear_selection(surface)
            // Press at anchor (end point) to start continuous drag
            ghostty_surface_mouse_pos(surface, Double(selectionEndPoint.x), Double(selectionEndPoint.y), longPressMods)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, longPressMods)
        }

        // Move to current drag position (button still held)
        ghostty_surface_mouse_pos(surface, Double(point.x), Double(point.y), longPressMods)
    }

    private func handleEndHandleDrag(to point: CGPoint) {
        guard let surface = self.surface else { return }

        // Always update handle position visually (smooth)
        endHandle.positionAt(point)
        lastDragPoint = point

        // On first drag event, start the selection from anchor point
        if draggingHandle != .end {
            draggingHandle = .end
            longPressMods = isMouseCaptured ? GHOSTTY_MODS_SHIFT : GHOSTTY_MODS_NONE
            // A press with Shift while there's a selection extends it from where it began
            ghostty_surface_clear_selection(surface)
            // Press at anchor (start point) to start continuous drag
            ghostty_surface_mouse_pos(surface, Double(selectionStartPoint.x), Double(selectionStartPoint.y), longPressMods)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, longPressMods)
        }

        // Move to current drag position (button still held)
        ghostty_surface_mouse_pos(surface, Double(point.x), Double(point.y), longPressMods)
    }

    private func handleSelectionHandleDragEnded() {
        guard let surface = self.surface else { return }

        // Release mouse button to finalize selection
        if draggingHandle != .none {
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, longPressMods)
        }

        draggingHandle = .none

        // Update handle positions from actual selection bounds
        var text = ghostty_text_s()
        if ghostty_surface_read_selection(surface, &text) {
            if text.tl_px_x >= 0 && text.br_px_x >= 0 {
                selectionStartPoint = CGPoint(x: text.tl_px_x, y: text.tl_px_y)
                selectionEndPoint = CGPoint(x: text.br_px_x, y: text.br_px_y)
                startHandle.positionAt(selectionStartPoint)
                endHandle.positionAt(selectionEndPoint)
            }
            ghostty_surface_free_text(surface, &text)
        }

        // Show edit menu at end handle position
        if ghostty_surface_has_selection(surface) {
            showEditMenu(at: selectionEndPoint)
        }
    }

    /// Modifiers for the current long press or handle drag, fixed when it begins
    private var longPressMods = GHOSTTY_MODS_NONE

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard let surface = self.surface else { return }

        let location = gesture.location(in: self)

        switch gesture.state {
        case .began:
            // Selecting now, as a long press on iOS text
            Haptic.selectStart.play()

            // A program that takes drags (Claude Code, Codex, Herdr) selects and copies
            // itself, across its own scrolling, as a desktop terminal leaves a drag to it.
            // The press waits for the finger to move: held still, it's the menu, not a click.
            if ghostty_surface_mouse_captures_drag(surface) {
                ghostty_surface_clear_selection(surface)
                programDrag = .waiting(location)
                return
            }

            // With mouse reporting for clicks, a plain press goes to the program as a click.
            // Holding Shift makes Ghostty select instead, like a desktop terminal.
            longPressMods = isMouseCaptured ? GHOSTTY_MODS_SHIFT : GHOSTTY_MODS_NONE

            // Start selection with mouse press at location. A new one: with Shift, a press
            // extends the one there.
            isSelecting = true
            ghostty_surface_clear_selection(surface)
            ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), longPressMods)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, longPressMods)

        case .changed:
            if programDrag != nil { return dragInProgram(to: location) }
            // Update selection as finger moves
            ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), longPressMods)

        case .ended where programDrag != nil:
            if endProgramDrag(at: location) == false {
                showEditMenu(at: location, offeringSelect: true)
            }

        case .cancelled where programDrag != nil:
            endProgramDrag(at: location)

        case .ended:
            // End selection
            ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), longPressMods)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, longPressMods)
            isSelecting = false

            if ghostty_surface_has_selection(surface) {
                showSelectionHandles()
            }
            // Show the menu even without a selection so Paste is always reachable
            showEditMenu(at: location)

        case .cancelled:
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, longPressMods)
            isSelecting = false
            hideSelectionHandles()

        default:
            break
        }
    }

    // MARK: - Drags for the Program

    /// A long press in a program that takes drags: waiting for the finger to move, then
    /// the drag, the left button held
    private enum ProgramDrag {
        case waiting(CGPoint)
        case dragging
    }
    private var programDrag: ProgramDrag?

    /// Where the finger is in a program's drag, past the view's edges too
    private var programDragPoint: CGPoint = .zero

    private var dragEdgeScrollTimer: Timer?
    private var dragEdgeScrollAccumulator: CGFloat = 0

    /// How close to the top or bottom a drag has to be to scroll the program
    private let dragEdgeZone: CGFloat = 44

    private func dragInProgram(to location: CGPoint) {
        guard let surface else { return }
        if case .waiting(let start) = programDrag {
            // The press goes where the hold began, once the finger has moved off it
            guard hypot(location.x - start.x, location.y - start.y) > 8 else { return }
            ghostty_surface_mouse_pos(surface, Double(start.x), Double(start.y), GHOSTTY_MODS_NONE)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
            programDrag = .dragging
        }
        programDragPoint = location
        moveProgramDrag()
        updateDragEdgeScroll()
    }

    /// The button held at the finger, kept in the view (a cell off the grid isn't reported)
    private func moveProgramDrag() {
        guard let surface else { return }
        let x = min(max(programDragPoint.x, 0), bounds.width - 1)
        let y = min(max(programDragPoint.y, 0), bounds.height - 1)
        ghostty_surface_mouse_pos(surface, Double(x), Double(y), GHOSTTY_MODS_NONE)
    }

    /// Ends a program's drag; false when the finger never moved (no press was sent)
    @discardableResult
    private func endProgramDrag(at location: CGPoint) -> Bool {
        defer { programDrag = nil }
        stopDragEdgeScroll()
        guard case .dragging = programDrag, let surface else { return false }
        programDragPoint = location
        moveProgramDrag()
        // The program copies its selection on release (OSC 52, to the clipboard)
        _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
        return true
    }

    /// How far into the top (positive: back through the history) or bottom zone the
    /// finger is, -1...1; 0 outside them
    private var dragEdgeDepth: CGFloat {
        let y = programDragPoint.y
        let depth: CGFloat
        if y < dragEdgeZone {
            depth = (dragEdgeZone - y) / dragEdgeZone
        } else if y > bounds.height - dragEdgeZone {
            depth = -(y - (bounds.height - dragEdgeZone)) / dragEdgeZone
        } else {
            depth = 0
        }
        return min(max(depth, -1), 1)
    }

    /// A drag held near the top or bottom scrolls the program, so its selection grows
    /// past the screen
    private func updateDragEdgeScroll() {
        guard dragEdgeDepth != 0 else {
            // Out of the edge: a soft tap as the scrolling stops
            if dragEdgeScrollTimer != nil { Haptic.edgeScrollStop.play() }
            return stopDragEdgeScroll()
        }
        guard dragEdgeScrollTimer == nil else { return }
        // Into the edge: a firm one as it starts
        Haptic.edgeScrollStart.play()
        dragEdgeScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dragEdgeScrollTick()
            }
        }
    }

    private func stopDragEdgeScroll() {
        dragEdgeScrollTimer?.invalidate()
        dragEdgeScrollTimer = nil
        dragEdgeScrollAccumulator = 0
    }

    /// Up to 12 wheel notches a second at the edge (Claude Code moves a few lines a
    /// notch), slow enough to aim with further in
    private func dragEdgeScrollTick() {
        guard let surface else { return stopDragEdgeScroll() }
        let depth = dragEdgeDepth
        dragEdgeScrollAccumulator += depth * abs(depth) * 0.4
        guard abs(dragEdgeScrollAccumulator) >= 1 else { return }
        let notches = dragEdgeScrollAccumulator.rounded(.towardZero)
        dragEdgeScrollAccumulator -= notches
        Logger.clauntty.verbose("[MOUSE] drag edge scroll: \(Int(notches)) at depth \(String(format: "%.2f", depth)), y=\(Int(self.programDragPoint.y)) of \(Int(self.bounds.height))")
        ghostty_surface_mouse_scroll(surface, 0, Double(notches), 0)
    }

    /// The menu's Select, in a program that takes drags: the terminal's own selection, as
    /// Shift-drag is on a desktop. A word to start from, its handles to grow it.
    private func selectWord(at point: CGPoint) {
        guard let surface else { return }
        let mods = isMouseCaptured ? GHOSTTY_MODS_SHIFT : GHOSTTY_MODS_NONE
        ghostty_surface_clear_selection(surface)
        ghostty_surface_mouse_pos(surface, Double(point.x), Double(point.y), mods)
        for _ in 0..<2 {
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, mods)
        }
        guard ghostty_surface_has_selection(surface) else { return }
        showSelectionHandles()
        showEditMenu(at: selectionEndPoint)
    }

    /// A tap on agent mode's window, whose terminal doesn't take touches: a click when a
    /// TUI takes the mouse, else the paste menu at the cursor
    func windowTap(at location: CGPoint) {
        if otherDeviceGrid != nil {
            onUseHere?()
            return
        }
        if isEditMenuVisible {
            dismissEditMenu()
            return
        }
        if let surface, isMouseCaptured {
            ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), GHOSTTY_MODS_NONE)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
            _ = ghostty_surface_mouse_button(surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, GHOSTTY_MODS_NONE)
            return
        }
        showPasteMenuAtCursor()
    }

    /// Typing drops the selection, as in a desktop terminal. Keys go to SSH, not through
    /// Ghostty, which would drop it itself.
    private func dropSelectionForTyping() {
        guard let surface, ghostty_surface_has_selection(surface) else { return }
        clearSelection()
        if isEditMenuVisible && menuHasSelection { dismissEditMenu() }
    }

    /// Agent mode, leaving fullscreen: the window doesn't take touches, so its selection's
    /// handles couldn't be dragged, and stayed. Also when the terminal stops being active.
    func clearWindowSelection() {
        if isEditMenuVisible { dismissEditMenu() }
        guard let surface, ghostty_surface_has_selection(surface) else { return hideSelectionHandles() }
        clearSelection()
    }

    /// A press and hold on agent mode's window: the menu there, as a long press shows it
    /// (Paste even when a TUI takes the mouse)
    func windowHold(at location: CGPoint) {
        showEditMenu(at: location)
    }

    /// The paste menu at the cursor (agent mode: a tap on the focused window)
    func showPasteMenuAtCursor() {
        guard UIPasteboard.general.hasStrings || UIPasteboard.general.hasImages,
              let row = cursorRow() else { return }
        var x: Double = 0, y: Double = 0, w: Double = 0, h: Double = 0
        if let surface { ghostty_surface_ime_point(surface, &x, &y, &w, &h) }
        showEditMenu(at: CGPoint(x: x, y: row.top))
    }

    /// Where the menu's Select starts the terminal's own selection; nil when it has none
    private var menuSelectPoint: CGPoint?

    private func showEditMenu(at location: CGPoint, offeringSelect: Bool = false) {
        menuHasSelection = surface.map { ghostty_surface_has_selection($0) } ?? false
        menuSelectPoint = offeringSelect ? location : nil
        // Use UIEditMenuInteraction (iOS 16+)
        let menuConfig = UIEditMenuConfiguration(identifier: nil, sourcePoint: location)
        if let interaction = interactions.first(where: { $0 is UIEditMenuInteraction }) as? UIEditMenuInteraction {
            interaction.presentEditMenu(with: menuConfig)
        } else {
            let editInteraction = UIEditMenuInteraction(delegate: self)
            addInteraction(editInteraction)
            editInteraction.presentEditMenu(with: menuConfig)
        }
        isEditMenuVisible = true
    }

    private func dismissEditMenu() {
        if let interaction = interactions.first(where: { $0 is UIEditMenuInteraction }) as? UIEditMenuInteraction {
            interaction.dismissMenu()
        }
        isEditMenuVisible = false
    }

    // MARK: - UIResponder Copy/Paste

    override var canBecomeFirstResponder: Bool {
        return true
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(copy(_:)) {
            return surface != nil && ghostty_surface_has_selection(surface!)
        }
        if action == #selector(paste(_:)) {
            return UIPasteboard.general.hasStrings || UIPasteboard.general.hasImages
        }
        if action == #selector(selectAll(_:)) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc override func copy(_ sender: Any?) {
        guard let surface = self.surface else { return }

        var text = ghostty_text_s()
        if ghostty_surface_read_selection(surface, &text) {
            if let ptr = text.text, text.text_len > 0 {
                let string = String(cString: ptr)
                UIPasteboard.general.string = string
                Logger.clauntty.debugOnly("Copied \(text.text_len) characters to clipboard")
            }
            ghostty_surface_free_text(surface, &text)
        }

        // Clear selection after copying
        clearSelection()
    }

    @objc override func paste(_ sender: Any?) {
        Logger.clauntty.debugOnly("[PASTE] paste() called")
        onTyped?()

        if let string = UIPasteboard.general.string {
            Logger.clauntty.debugOnly("[PASTE] clipboard has string: \(string.count) chars, \(string.utf8.count) bytes")
            pasteText(string)
            return
        }

        // Images are uploaded to the remote host and their path is pasted. As a paste
        // (not typed input) Claude Code turns the path into an image attachment.
        if let image = UIPasteboard.general.image, let upload = onImagePaste {
            Logger.clauntty.debugOnly("[PASTE] pasting image from clipboard")
            Task { @MainActor [weak self] in
                guard let path = await upload(image) else { return }
                self?.pasteText(path)
            }
        } else {
            Logger.clauntty.debugOnly("[PASTE] clipboard has no string or image")
        }
    }

    /// Paste text through Ghostty, which wraps it in bracketed paste (ESC[200~ … ESC[201~)
    /// when the program enabled that mode and converts newlines. Programs rely on the
    /// markers to tell a paste from typing. The bytes come back through the pty input
    /// callback and go to SSH.
    private func pasteText(_ text: String) {
        guard let surface else { return }
        text.withCString { ptr in
            ghostty_surface_text(surface, ptr, UInt(strlen(ptr)))
        }
    }

    @objc override func selectAll(_ sender: Any?) {
        guard let surface else { return }
        let action = "select_all"
        guard ghostty_surface_binding_action(surface, action, UInt(action.utf8.count)) else { return }
        // Copy next: the menu again, mid-screen (the selection's ends can be in the
        // scrollback)
        showSelectionHandles()
        showEditMenu(at: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    // MARK: - Scroll Handling

    /// Accumulated scroll delta for smoother scrolling
    private var scrollAccumulator: CGFloat = 0
    private let scrollThreshold: CGFloat = 10.0  // Points per "line" of scroll

    @objc private func handleScroll(_ gesture: UIPanGestureRecognizer) {
        let location = gesture.location(in: self)
        switch gesture.state {
        case .began:
            Logger.clauntty.verbose("[MOUSE] handleScroll began: isMouseCaptured=\(self.isMouseCaptured), location=(\(Int(location.x)), \(Int(location.y)))")
            beginScroll(at: location)
        case .changed:
            scroll(by: gesture.translation(in: self).y, at: location)
            // Reset translation for incremental tracking
            gesture.setTranslation(.zero, in: self)
        case .ended, .cancelled:
            scrollAccumulator = 0
        default:
            break
        }
    }

    /// Start a one-finger scroll at `location`
    func beginScroll(at location: CGPoint) {
        scrollAccumulator = 0
        guard let surface, isMouseCaptured else { return }
        // Send initial position so TUI knows which pane we're over
        ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), GHOSTTY_MODS_NONE)
    }

    /// One step of a one-finger scroll: the finger moved `dy` points (down: back through
    /// the history) at `location`. The terminal's own pan scrolls through here, and so do
    /// agent mode's windows, which don't take the touches themselves.
    func scroll(by dy: CGFloat, at location: CGPoint) {
        guard let surface else { return }

        // When TUI app has mouse tracking enabled, send scroll events instead of scrollback
        if isMouseCaptured {
            // Send scroll events with position (like desktop mouse wheel over a pane)
            // This allows scrolling inactive TUI panes by position, not just the focused one
            ghostty_surface_mouse_pos(surface, Double(location.x), Double(location.y), GHOSTTY_MODS_NONE)

            // Accumulate scroll and send wheel events
            scrollAccumulator += dy
            let scrollLines = scrollAccumulator / scrollThreshold
            if abs(scrollLines) >= 1 {
                Logger.clauntty.verbose("[MOUSE] TUI scroll: \(Int(scrollLines)) lines at (\(Int(location.x)), \(Int(location.y)))")
                ghostty_surface_mouse_scroll(surface, 0, Double(scrollLines), 0)
                scrollAccumulator = scrollAccumulator.truncatingRemainder(dividingBy: scrollThreshold)
            }
            return
        }

        // Normal scroll behavior (scrollback history)
        // Accumulate vertical scroll (negative = scroll up to see history)
        scrollAccumulator += dy

        // Convert to scroll "lines" - Ghostty expects scroll delta in lines
        // Positive y in gesture = finger moving down = scroll up in history
        let scrollLines = scrollAccumulator / scrollThreshold

        if abs(scrollLines) >= 1 {
            // Send scroll to Ghostty (y positive = scroll up/back in history)
            Logger.clauntty.verbose("[SCROLL] calling ghostty_surface_mouse_scroll with y=\(scrollLines)")
            ghostty_surface_mouse_scroll(surface, 0, Double(scrollLines), 0)
            scrollAccumulator = scrollAccumulator.truncatingRemainder(dividingBy: scrollThreshold)

            // Update selection handles after scroll (positions change)
            updateSelectionHandlePositions()

            // Check if we're near the top of scrollback (for lazy loading)
            // Skip this when on alternate screen - no scrollback there
            if let callback = onScrollNearTop, !isAlternateScreen {
                let offset = scrollbackOffset
                if offset < scrollNearTopThreshold {
                    callback(offset)
                }
            }
        }
    }

    // MARK: - Layer

    // NOTE: We do NOT override layerClass to CAMetalLayer because Ghostty
    // adds its own IOSurfaceLayer as a sublayer. Using default CALayer.

    /// Pick up the IOSurfaceLayer Ghostty's Metal renderer added to our layer and size
    /// it. Ghostty adds it directly to `view.layer` (older GhosttyKit builds sent
    /// `addSublayer:` to the view, which we used to intercept).
    private func adoptGhosttySublayer() {
        guard ghosttySublayer == nil, let sublayer = layer.sublayers?.last else {
            Logger.clauntty.warning("adoptGhosttySublayer: no Ghostty sublayer found")
            return
        }
        ghosttySublayer = sublayer
        Logger.clauntty.debugOnly("adoptGhosttySublayer: \(type(of: sublayer)), layer.bounds=\(NSCoder.string(for: self.layer.bounds))")

        // Immediately trigger size update with current bounds
        // This ensures the sublayer gets the correct size even if layoutSubviews hasn't run yet
        // Always reserve space - different amounts for expanded vs collapsed bar
        let accessoryBarReserve: CGFloat = keyboardHeight > 0 ? expandedAccessoryBarHeight : collapsedAccessoryBarHeight
        let effectiveSize = CGSize(
            width: bounds.width,
            height: bounds.height - accessoryBarReserve
        )
        sizeDidChange(effectiveSize)
    }

    /// Reference to Ghostty's IOSurfaceLayer for frame updates
    private var ghosttySublayer: CALayer?

    /// Track previous bounds to detect rotation
    private var lastBounds: CGRect = .zero

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()

        Logger.clauntty.verbose("layoutSubviews: bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height)), lastBounds=\(Int(self.lastBounds.width))x\(Int(self.lastBounds.height)), keyboardHeight=\(Int(self.keyboardHeight))")

        // Detect rotation (aspect ratio flip)
        let rotated = detectRotation(from: lastBounds, to: bounds)
        lastBounds = bounds

        // Account for accessory bar when calculating effective size
        // Always reserve space - different amounts for expanded vs collapsed bar
        let accessoryBarReserve: CGFloat = keyboardHeight > 0 ? expandedAccessoryBarHeight : collapsedAccessoryBarHeight
        let effectiveSize = CGSize(
            width: bounds.width,
            height: bounds.height - accessoryBarReserve
        )
        Logger.clauntty.verbose("layoutSubviews: effectiveSize=\(Int(effectiveSize.width))x\(Int(effectiveSize.height)), rotated=\(rotated)")
        sizeDidChange(effectiveSize)

        // Update selection handles after layout change
        updateSelectionHandlePositions()

        // After rotation, force aggressive refresh to fix viewport position
        if rotated {
            let safeInsets = safeAreaInsets
            Logger.clauntty.debugOnly("[ROTATE] Rotation detected! bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height)), kbHeight=\(Int(self.keyboardHeight)), isSoftwareKeyboardHidden=\(self.isSoftwareKeyboardHidden), safeArea=(t:\(Int(safeInsets.top)),b:\(Int(safeInsets.bottom)),l:\(Int(safeInsets.left)),r:\(Int(safeInsets.right)))")

            // Set rotation flag to ignore spurious keyboard notifications
            isRotating = true

            // Re-enforce keyboard hidden state during rotation
            // iOS may send spurious keyboard notifications during rotation
            if isSoftwareKeyboardHidden {
                Logger.clauntty.debugOnly("[ROTATE] Re-enforcing keyboard hidden state via reloadInputViews()")
                reloadInputViews()
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.handleRotationComplete()
            }
        }
    }

    /// Detect rotation by checking if aspect ratio flipped (portrait ↔ landscape)
    private func detectRotation(from oldBounds: CGRect, to newBounds: CGRect) -> Bool {
        guard oldBounds.width > 0 && oldBounds.height > 0 else { return false }
        guard newBounds.width > 0 && newBounds.height > 0 else { return false }
        let wasPortrait = oldBounds.height > oldBounds.width
        let isPortrait = newBounds.height > newBounds.width
        return wasPortrait != isPortrait
    }

    /// Handle rotation completion - reset viewport and force redraw
    private func handleRotationComplete() {
        guard let surface = self.surface else { return }

        // Clear rotation flag
        isRotating = false
        Logger.clauntty.debugOnly("[ROTATE] Rotation complete, cleared isRotating flag")

        let gridSize = ghostty_surface_size(surface)
        let scrollOffset = ghostty_surface_scrollback_offset(surface)
        Logger.clauntty.debugOnly("handleRotationComplete: grid=\(gridSize.columns)x\(gridSize.rows), scrollOffset=\(scrollOffset), isAltScreen=\(self.isAlternateScreen), bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height))")

        // No scrolling on the alternate screen: it has no scrollback, and Ghostty turns wheel
        // events there into arrow keys (alternate scroll mode), which sent the remote app
        // hundreds of arrow presses per rotation.

        // Force complete redraw
        Logger.clauntty.debugOnly("handleRotationComplete: calling forceRedraw")
        forceRedraw()

        // Send SIGWINCH to remote app to trigger repaint
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self else { return }
            Logger.clauntty.debugOnly("handleRotationComplete: sending SIGWINCH \(self.terminalSize.columns)x\(self.terminalSize.rows)")
            if let size = self.appliedTerminalSize {
                self.onTerminalSizeChanged?(size.rows, size.columns)
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            // Set up accessory bar in window (so it appears above keyboard)
            setupAccessoryBarInWindow()

            let scale = window!.screen.scale
            Logger.clauntty.debugOnly("didMoveToWindow: window scale=\(scale), bounds=\(NSCoder.string(for: self.bounds))")

            // Account for accessory bar when calculating effective size
            // Always reserve space - different amounts for expanded vs collapsed bar
            let accessoryBarReserve: CGFloat = keyboardHeight > 0 ? expandedAccessoryBarHeight : collapsedAccessoryBarHeight
            let effectiveSize = CGSize(
                width: bounds.width,
                height: bounds.height - accessoryBarReserve
            )
            sizeDidChange(effectiveSize)

            // Auto-show keyboard when terminal appears (only if this is the active tab)
            // Delay slightly to ensure view hierarchy is ready
            if isActiveTab {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self = self, self.isActiveTab else { return }
                    _ = self.becomeFirstResponder()
                }
            }
        } else {
            // View removed from window - clean up accessory bar
            accessoryBar.removeFromSuperview()
            Logger.clauntty.debugOnly("didMoveToWindow: removed from window, cleaned up accessory bar")
        }
    }

    func sizeDidChange(_ size: CGSize) {
        guard let surface = self.surface else { return }

        // Skip invalid sizes (too small to be useful)
        guard size.width > 50 && size.height > 50 else {
            Logger.clauntty.debugOnly("Skipping invalid size: \(Int(size.width))x\(Int(size.height))")
            return
        }

        // Use window's screen scale, or fall back to main screen
        let scale = window?.screen.scale ?? UIScreen.main.scale
        let pixelWidth = UInt32(size.width * scale)
        let pixelHeight = UInt32(size.height * scale)

        Logger.clauntty.verbose("sizeDidChange: \(Int(size.width))x\(Int(size.height))pt @\(scale)x = \(pixelWidth)x\(pixelHeight)px")

        ghostty_surface_set_content_scale(surface, scale, scale)
        var (width, height, fit) = surfacePixelSize(surface, fitting: pixelWidth, pixelHeight)
        ghostty_surface_set_size(surface, width, height)
        // From a size whose grid was clamped (a 1x1 surface not laid out yet), the
        // estimate misses: size again from the one just set, which isn't
        if let grid = otherDeviceGrid {
            let set = ghostty_surface_size(surface)
            if set.columns != grid.columns || set.rows != grid.rows {
                (width, height, fit) = surfacePixelSize(surface, fitting: pixelWidth, pixelHeight)
                ghostty_surface_set_size(surface, width, height)
            }
        }

        // Update sublayer frame and scale to match. Its bounds times contentsScale must be
        // the surface's pixel size exactly, or Ghostty discards every frame (half a pixel
        // over, since that's truncated). Scaled down from the top left for another
        // device's grid.
        if let sublayer = ghosttySublayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sublayer.anchorPoint = .zero
            sublayer.position = .zero
            sublayer.bounds = CGRect(x: 0, y: 0, width: (CGFloat(width) + 0.5) / scale, height: (CGFloat(height) + 0.5) / scale)
            sublayer.transform = CATransform3DMakeScale(fit, fit, 1)
            sublayer.contentsScale = scale
            CATransaction.commit()
        }
        layoutOtherDevicePill(below: CGFloat(height) / scale * fit, in: size)

        // Query terminal grid size and notify if changed
        let surfaceSize = ghostty_surface_size(surface)
        let newRows = surfaceSize.rows
        let newCols = surfaceSize.columns

        Logger.clauntty.verbose("Terminal grid: \(newCols) cols x \(newRows) rows")

        if newRows != terminalSize.rows || newCols != terminalSize.columns {
            terminalSize = (newRows, newCols)
            // The remote is told from the pty resize callback, once the terminal has resized
            Logger.clauntty.debugOnly("Terminal size changed: \(newCols)x\(newRows)")

            // Force re-render after size change with slight delay
            // Skip if already in forceRedraw (to avoid infinite loop)
            if !isForceRedrawing {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.forceRedraw()
                }
            }
        }
    }

    /// Flag to prevent recursive forceRedraw calls during size changes
    private var isForceRedrawing = false

    /// Force Ghostty to completely re-render the terminal.
    /// This works by briefly changing the size, which forces Ghostty to
    /// recalculate and redraw everything. Useful after tab switches or
    /// reconnections where the Metal layer may have stale content.
    /// Set on foreground for the active tab; consumed by appDidBecomeActive
    private var needsRedrawAfterForeground = false

    @objc private func appDidBecomeActive() {
        guard needsRedrawAfterForeground else { return }
        needsRedrawAfterForeground = false
        guard isActiveTab else { return }
        forceRedraw()
    }

    func forceRedraw() {
        Logger.clauntty.debugOnly("TAB_SWITCH[\(self.sessionId)]: forceRedraw called, isRedrawing=\(self.isForceRedrawing), surface=\(self.surface != nil)")
        guard !isForceRedrawing else {
            Logger.clauntty.debugOnly("TAB_SWITCH: forceRedraw SKIPPED (already redrawing)")
            return
        }
        guard let surface = self.surface else {
            Logger.clauntty.debugOnly("TAB_SWITCH: forceRedraw SKIPPED (no surface)")
            return
        }
        guard bounds.width > 50 && bounds.height > 50 else {
            Logger.clauntty.debugOnly("TAB_SWITCH: forceRedraw SKIPPED (bounds too small: \(Int(self.bounds.width))x\(Int(self.bounds.height)))")
            return
        }

        isForceRedrawing = true
        defer { isForceRedrawing = false }

        let scale = window?.screen.scale ?? UIScreen.main.scale
        // Always reserve space for accessory bar - different amounts for expanded vs collapsed
        let accessoryBarReserve: CGFloat = keyboardHeight > 0 ? expandedAccessoryBarHeight : collapsedAccessoryBarHeight
        let effectiveHeight = bounds.height - accessoryBarReserve
        let w = UInt32(bounds.width * scale)
        let h = UInt32(effectiveHeight * scale)

        // Log state before redraw
        let gridBefore = ghostty_surface_size(surface)
        Logger.clauntty.debugOnly("forceRedraw: BEFORE grid=\(gridBefore.columns)x\(gridBefore.rows), effectiveSize=\(Int(self.bounds.width))x\(Int(effectiveHeight))")

        // Hide and show Ghostty's drawing layers to force a new drawable. Don't toggle the
        // view's own isHidden: this view is the keyboard's first responder, and hiding it
        // while the keyboard is (re)activating leaves UIKit's keyboard/layout state broken.
        // Not the subviews' layers: that showed hidden selection handles, where they last
        // were, after every switch back to the terminal.
        let drawing = layer.sublayers?.filter { sublayer in !subviews.contains { $0.layer === sublayer } } ?? []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drawing.forEach { $0.isHidden = true }
        drawing.forEach { $0.isHidden = false }
        CATransaction.commit()

        // Also do size toggle
        let (width, height, _) = surfacePixelSize(surface, fitting: w, h)
        ghostty_surface_set_size(surface, width, height - 40)
        ghostty_surface_set_size(surface, width, height)
        ghostty_surface_refresh(surface)

        Logger.clauntty.debugOnly("TAB_SWITCH[\(self.sessionId)]: hide/show + size toggle completed")

        // Log state after redraw
        let gridAfter = ghostty_surface_size(surface)
        Logger.clauntty.debugOnly("forceRedraw: AFTER grid=\(gridAfter.columns)x\(gridAfter.rows)")
    }

    // MARK: - Focus & Active State

    /// Whether this surface is the active tab
    private var isActiveTab: Bool = true

    /// Whether the app is currently backgrounded
    private var isAppBackgrounded: Bool = false

    /// Serial queue for terminal I/O operations
    /// CRITICAL: ghostty_surface_write_pty_output MUST NOT be called from main thread
    /// because it can block forever waiting for surface mailbox space, and the main
    /// thread is the consumer of that mailbox. Calling from main = self-deadlock.
    private let terminalIOQueue = DispatchQueue(label: "com.clauntty.terminal-io", qos: .userInteractive)

    /// Set whether this terminal surface is the active tab
    /// Inactive surfaces don't render their cursor and lose keyboard focus
    /// Whether setActive has run at least once (isActiveTab defaults to true, so the
    /// first activation can't be detected as a change)
    private var hasAppliedActiveState = false

    /// Called from SwiftUI's updateUIView, which runs on every state update (title changes
    /// included). setActive(true) reorders window subviews, toggles focus, resizes, redraws
    /// and sends SIGWINCH, and the SIGWINCH makes TUIs like Claude Code repaint and retitle,
    /// which updates SwiftUI again: a loop of UI churn several times a second. Only apply
    /// the first call and real changes.
    func updateActiveFromSwiftUI(_ active: Bool) {
        scheduleSetActive(active, force: false)
    }

    /// Shown without being the active tab: render and stream, no keyboard
    private var isVisibleOnly = false

    /// On screen in agent mode's switcher: stays streaming when it stops being active
    var isShownInSwitcher: Bool { isVisibleOnly }

    /// Called when a visible-but-inactive terminal starts or stops needing output
    var onVisibleStateChanged: ((Bool) -> Void)?

    func updateVisibleFromSwiftUI(_ visible: Bool) {
        guard visible != isVisibleOnly else { return }
        isVisibleOnly = visible
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isActiveTab || !self.hasAppliedActiveState else { return }
            self.applyVisible()
        }
    }

    /// Rendering and output for an inactive terminal, from isVisibleOnly
    private func applyVisible() {
        if let surface = self.surface {
            ghostty_surface_set_occlusion(surface, isVisibleOnly && !isAppBackgrounded)
        }
        onVisibleStateChanged?(isVisibleOnly)
        if isVisibleOnly {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.forceRedraw() }
        }
    }

    /// Latest requested active state waiting to be applied after the current SwiftUI update
    private var pendingActive: (active: Bool, force: Bool)?

    /// Apply setActive after the current SwiftUI update, never inside it. setActive changes
    /// the first responder, and UIKit then asks the SwiftUI hosting view whether it can become
    /// first responder, which re-enters SwiftUI's graph mid-update: an AttributeGraph cycle
    /// (hundreds per session on the phone), leaving keyboard/responder state inconsistent.
    /// Calls within one update coalesce to the latest state. `force` applies even without a
    /// change (explicit tab switches).
    func scheduleSetActive(_ active: Bool, force: Bool) {
        let alreadyScheduled = pendingActive != nil
        pendingActive = (active, force || (pendingActive?.force ?? false))
        guard !alreadyScheduled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let pending = self.pendingActive else { return }
            self.pendingActive = nil
            guard pending.force || !self.hasAppliedActiveState || pending.active != self.isActiveTab else { return }
            self.setActive(pending.active)
        }
    }

    func setActive(_ active: Bool) {
        let isFirstApply = !hasAppliedActiveState
        hasAppliedActiveState = true
        let surfaceExists = self.surface != nil
        Logger.clauntty.debugOnly("TAB_SWITCH[\(self.sessionId)]: setActive(\(active)) starting, wasActive=\(self.isActiveTab), appBg=\(self.isAppBackgrounded), surface=\(surfaceExists)")
        let stateChanged = active != isActiveTab
        isActiveTab = active
        if !active {
            // A selection doesn't outlive switching away, as in a text view
            clearWindowSelection()
        }

        // Notify about active state change (for power management) - only if state changed.
        // Always notify the first time: isActiveTab starts true but the session starts
        // inactive, so the tab restored as active on launch never told its session and
        // never claimed active with rtach, which then dropped open-browser/forward commands.
        if stateChanged || isFirstApply {
            onActiveStateChanged?(active)
        }

        if active {
            // Always refresh rendering when becoming visible, even if already "active"
            // This fixes frozen rendering when state gets out of sync
            // Becoming active - gain focus and show keyboard
            Logger.clauntty.debugOnly("Surface becoming active")

            // Re-setup accessory bar in window (in case it was removed)
            setupAccessoryBarInWindow()

            // Show this tab's accessory bar and bring to front
            accessoryBar.isHidden = givesKeyboardAway
            accessoryBar.isUserInteractionEnabled = !givesKeyboardAway
            window?.bringSubviewToFront(accessoryBar)

            if !isFirstResponder {
                _ = becomeFirstResponder()
            }
            focusDidChange(true)

            // Resume rendering for this tab FIRST (before redraw attempts)
            // Must un-occlude before forceRedraw() or the render won't happen
            if let surface = self.surface, !isAppBackgrounded {
                ghostty_surface_set_occlusion(surface, true)
                // Toggle focus to wake up the renderer
                ghostty_surface_set_focus(surface, false)
                ghostty_surface_set_focus(surface, true)
                Logger.clauntty.debugOnly("TAB_SWITCH[\(self.sessionId)]: un-occluded + focus toggled")
            } else {
                Logger.clauntty.debugOnly("TAB_SWITCH: skipped un-occlude (surface=\(self.surface != nil), appBg=\(self.isAppBackgrounded))")
            }

            // Force size update to ensure Metal layer frame is correct after tab switch
            // Always reserve space - different amounts for expanded vs collapsed bar
            let accessoryBarReserve: CGFloat = keyboardHeight > 0 ? expandedAccessoryBarHeight : collapsedAccessoryBarHeight
            let effectiveSize = CGSize(
                width: bounds.width,
                height: bounds.height - accessoryBarReserve
            )
            sizeDidChange(effectiveSize)

            // Delay forceRedraw to let the un-occlude message propagate to renderer thread
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self else { return }
                Logger.clauntty.debugOnly("TAB_SWITCH: about to forceRedraw (delayed)")
                self.forceRedraw()
                Logger.clauntty.debugOnly("TAB_SWITCH: forceRedraw completed")
            }

            // Force the remote shell to redraw by sending a SIGWINCH
            // This triggers the shell/app (like Claude Code) to repaint
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self = self else { return }
                Logger.clauntty.debugOnly("TAB_SWITCH: onTerminalSizeChanged callback is \(self.onTerminalSizeChanged == nil ? "nil" : "set")")
                if let size = self.appliedTerminalSize {
                    self.onTerminalSizeChanged?(size.rows, size.columns)
                }
                Logger.clauntty.debugOnly("TAB_SWITCH: SIGWINCH sent \(self.terminalSize.columns)x\(self.terminalSize.rows)")
            }
        } else {
            // Becoming inactive - lose focus to hide cursor and accessory bar
            Logger.clauntty.debugOnly("Surface becoming inactive")

            // Stop rendering for inactive tabs to prevent mutex contention
            if let surface = self.surface {
                ghostty_surface_set_occlusion(surface, false)
                Logger.clauntty.debugOnly("Tab inactive: surface occluded")
            }

            // Hide this tab's accessory bar (the active tab's bar will show)
            accessoryBar.isHidden = true
            accessoryBar.isUserInteractionEnabled = false

            focusDidChange(false)
            // A turn later: the tab taking over becomes first responder in the same turn
            // and takes the keyboard from this one directly. Resigning first would leave
            // nobody, and the keyboard would start to drop between the two.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isActiveTab, self.isFirstResponder else { return }
                _ = self.resignFirstResponder()
            }

            // Still on screen (agent mode): keep rendering and streaming
            if isVisibleOnly {
                applyVisible()
            }
        }
    }

    /// A chat pane: the chat over this terminal has the keyboard (its own text box), so
    /// the terminal never takes it and its key bar stays hidden
    var givesKeyboardAway = false {
        didSet {
            guard givesKeyboardAway != oldValue else { return }
            accessoryBar.isHidden = givesKeyboardAway || !isActiveTab
            accessoryBar.isUserInteractionEnabled = !accessoryBar.isHidden
            if givesKeyboardAway, isFirstResponder { _ = resignFirstResponder() }
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard !givesKeyboardAway else { return false }
        // Only allow becoming first responder if this is the active tab
        guard isActiveTab else {
            Logger.clauntty.debugOnly("becomeFirstResponder: rejected - not active tab")
            return false
        }

        let result = super.becomeFirstResponder()
        Logger.clauntty.debugOnly("becomeFirstResponder: result=\(result), isFirstResponder=\(self.isFirstResponder)")
        if result {
            focusDidChange(true)
        }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            focusDidChange(false)
        }
        return result
    }

    func focusDidChange(_ focused: Bool) {
        guard let surface = self.surface else { return }
        Logger.clauntty.verbose("[CURSOR] focusDidChange(\(focused)) BEFORE: \(self.getCursorInfo(surface))")
        ghostty_surface_set_focus(surface, focused)
        Logger.clauntty.verbose("[CURSOR] focusDidChange(\(focused)) AFTER: \(self.getCursorInfo(surface))")
    }

    /// Get cursor position and terminal state for debugging
    private func getCursorInfo(_ surface: ghostty_surface_t) -> String {
        var x: Double = 0
        var y: Double = 0
        var width: Double = 0
        var height: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        let altScreen = ghostty_surface_is_alternate_screen(surface)
        let size = ghostty_surface_size(surface)
        return "cursor=(\(Int(x)),\(Int(y))) altScreen=\(altScreen) grid=\(size.columns)x\(size.rows)"
    }

    // MARK: - Another Device's Size

    /// The grid another device attached to this pane gave it (a laptop that's being typed
    /// on), or nil while it's this phone's. The terminal is then drawn at that grid and
    /// scaled down to fit, instead of piling the other device's long lines into this
    /// view's last column.
    private(set) var otherDeviceGrid: (rows: UInt16, columns: UInt16)?

    /// Take the pane back from the other device (a tap while it has it)
    var onUseHere: (() -> Void)?

    /// Output that arrived while the terminal resizes for a grid change from rtach, and
    /// the grid it waits for. The size message comes before the program's redraw for the
    /// new size, but the terminal resizes about 25ms after set_size, on the termio thread:
    /// written meanwhile, the redraw would land in the old grid.
    private var heldOutput: [Data]?
    private var heldOutputGrid: (rows: UInt16, columns: UInt16)?

    /// Draw the terminal at another device's grid (nil: this view's own again)
    func setOtherDeviceGrid(_ grid: (rows: UInt16, columns: UInt16)?) {
        guard grid?.rows != otherDeviceGrid?.rows || grid?.columns != otherDeviceGrid?.columns else { return }
        Logger.clauntty.debugOnly("TAB_SWITCH[\(self.sessionId)]: other device's grid \(grid.map { "\($0.columns)x\($0.rows)" } ?? "none")")
        otherDeviceGrid = grid
        // Selection and right-click points would land elsewhere in the scaled terminal
        for recognizer in gestureRecognizers ?? [] {
            if recognizer is UILongPressGestureRecognizer {
                recognizer.isEnabled = grid == nil
            } else if let tap = recognizer as? UITapGestureRecognizer, tap.numberOfTouchesRequired == 2 {
                tap.isEnabled = grid == nil
            }
        }
        if grid != nil { clearSelection() }
        otherDevicePill.isHidden = grid == nil

        let accessoryBarReserve: CGFloat = keyboardHeight > 0 ? expandedAccessoryBarHeight : collapsedAccessoryBarHeight
        sizeDidChange(CGSize(width: bounds.width, height: bounds.height - accessoryBarReserve))

        // Hold output until the terminal has the new grid (if it changes at all)
        let target = terminalSize
        if let applied = appliedTerminalSize, applied == target { return }
        heldOutputGrid = target
        if heldOutput == nil { heldOutput = [] }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let held = self.heldOutputGrid, held == target else { return }
            Logger.clauntty.debugOnly("TAB_SWITCH[\(self.sessionId)]: resize to \(target.columns)x\(target.rows) not seen, writing held output")
            self.releaseHeldOutput(resizedTo: nil)
        }
    }

    /// Write the output held for a resize, once the terminal has the grid it waited for
    /// (nil: write it anyway)
    fileprivate func releaseHeldOutput(resizedTo grid: (rows: UInt16, columns: UInt16)?) {
        guard let held = heldOutput, let expected = heldOutputGrid else { return }
        if let grid, grid != expected { return }
        heldOutput = nil
        heldOutputGrid = nil
        held.forEach(writeSSHOutput)
    }

    /// Says another device has the pane, under the terminal scaled down for it. Touches go
    /// through to the terminal, where a tap takes the pane back.
    private lazy var otherDevicePill: UIView = {
        let pill = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
        pill.layer.cornerRadius = 16
        pill.clipsToBounds = true
        pill.isUserInteractionEnabled = false
        pill.isHidden = true

        let icon = UIImageView(image: UIImage(systemName: "laptopcomputer"))
        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        let label = UILabel()
        label.text = "In use on another device"
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .white
        let hint = UILabel()
        hint.text = "Tap to use here"
        hint.font = .systemFont(ofSize: 14)
        hint.textColor = UIColor.white.withAlphaComponent(0.6)

        let stack = UIStackView(arrangedSubviews: [icon, label, hint])
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        pill.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: pill.contentView.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: pill.contentView.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: pill.contentView.topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: pill.contentView.bottomAnchor, constant: -7),
        ])
        addSubview(pill)
        return pill
    }()

    /// Put the pill under the terminal's scaled content (`contentHeight` points tall),
    /// inside the view's terminal area (`size`)
    private func layoutOtherDevicePill(below contentHeight: CGFloat, in size: CGSize) {
        guard otherDeviceGrid != nil else { return }
        let pill = otherDevicePill
        let fitting = pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let width = min(fitting.width, size.width - 24)
        let y = min(contentHeight + 16, size.height - fitting.height - 12)
        pill.frame = CGRect(x: (size.width - width) / 2, y: max(12, y), width: width, height: fitting.height)
        bringSubviewToFront(pill)
    }

    /// The surface's pixel size for a view of the given pixels: the view's, or for another
    /// device's grid that grid's cells plus this view's padding. Plus how much to scale it
    /// down to fit the view.
    private func surfacePixelSize(_ surface: ghostty_surface_t, fitting width: UInt32, _ height: UInt32) -> (UInt32, UInt32, CGFloat) {
        guard let grid = otherDeviceGrid else { return (width, height, 1) }
        let current = ghostty_surface_size(surface)
        guard current.cell_width_px > 0, current.cell_height_px > 0 else { return (width, height, 1) }
        // What the current size has around its cells: the padding, plus less than a cell
        // left over. The same around the new grid gives exactly that grid.
        let extraWidth = Int(current.width_px) - Int(current.columns) * Int(current.cell_width_px)
        let extraHeight = Int(current.height_px) - Int(current.rows) * Int(current.cell_height_px)
        let gridWidth = UInt32(Int(grid.columns) * Int(current.cell_width_px) + max(0, extraWidth))
        let gridHeight = UInt32(Int(grid.rows) * Int(current.cell_height_px) + max(0, extraHeight))
        let fit = min(1, CGFloat(width) / CGFloat(gridWidth), CGFloat(height) / CGFloat(gridHeight))
        return (gridWidth, gridHeight, fit)
    }

    // MARK: - SSH Data Flow

    /// Write SSH output to the terminal for display
    /// This feeds data directly to Ghostty's terminal processor
    ///
    /// IMPORTANT: This dispatches to a background queue because ghostty_surface_write_pty_output
    /// can block indefinitely waiting for the surface mailbox. Since the main thread consumes
    /// that mailbox, calling from main thread would deadlock.
    func writeSSHOutput(_ data: Data) {
        Logger.clauntty.verbose("DATA_FLOW[\(self.sessionId)]: writeSSHOutput called with \(data.count) bytes")
        if heldOutput != nil {
            heldOutput?.append(data)
            return
        }
        guard let surface = self.surface else {
            Logger.clauntty.warning("DATA_FLOW[\(self.sessionId)]: writeSSHOutput FAILED - no surface")
            return
        }

        // Dispatch to background queue to avoid main thread deadlock
        // The surface mailbox is consumed by the main thread, so calling
        // ghostty_surface_write_pty_output from main = self-deadlock when queue fills
        // Captures the surface, not the view: holding the view here could make this queue
        // drop the last reference, freeing a UIView off the main thread. deinit frees the
        // surface only after this queue's pending work.
        let sessionId = self.sessionId
        terminalIOQueue.async {
            Logger.clauntty.verbose("DATA_FLOW[\(sessionId)]: ghostty_surface_write_pty_output \(data.count) bytes")

            data.withUnsafeBytes { buffer in
                guard let ptr = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                ghostty_surface_write_pty_output(surface, ptr, UInt(data.count))
            }

            Logger.clauntty.verbose("DATA_FLOW[\(sessionId)]: ghostty_surface_write_pty_output completed")
        }
    }

    /// Start over with a longer replay (Session.onReplayReceived)
    func startOver(with data: Data) {
        if heldOutput != nil {
            heldOutput = [TerminalReplay.reset + data]
            return
        }
        guard let surface = self.surface else { return }
        terminalIOQueue.async { TerminalReplay.startOver(surface, with: data) }
    }

    /// Prepend scrollback data to the beginning of the terminal's scrollback buffer.
    /// This is used for lazy-loading older scrollback history after the current screen
    /// has been displayed.
    /// - Parameter data: Raw terminal data to parse and prepend
    /// - Returns: true if successful, false otherwise
    @discardableResult
    func prependScrollback(_ data: Data) -> Bool {
        guard let surface = self.surface else {
            Logger.clauntty.warning("Cannot prepend scrollback: no surface")
            return false
        }

        // An empty page (all alternate-screen output) adds nothing; not a failure
        guard !data.isEmpty else { return true }

        Logger.clauntty.debugOnly("prependScrollback: starting with \(data.count) bytes")

        // Copy to contiguous array to ensure proper alignment
        let bytes = [UInt8](data)
        Logger.clauntty.debugOnly("prependScrollback: copied to array, calling ghostty")

        let success = bytes.withUnsafeBufferPointer { buffer -> Bool in
            guard let ptr = buffer.baseAddress else {
                Logger.clauntty.error("prependScrollback: buffer has no base address")
                return false
            }
            // Cast UInt8 pointer to CChar pointer (both are 1-byte aligned)
            return ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { charPtr in
                return ghostty_surface_prepend_scrollback(surface, charPtr, UInt(bytes.count))
            }
        }

        Logger.clauntty.debugOnly("prependScrollback: ghostty returned \(success)")

        if success {
            Logger.clauntty.debugOnly("Prepended \(data.count) bytes of scrollback")
        } else {
            Logger.clauntty.warning("Failed to prepend scrollback")
        }
        return success
    }

    /// Get the current scrollback offset (distance from top of scrollback buffer).
    /// Returns 0 when viewport is at the very top, increases as user scrolls down.
    /// This can be used to detect when to lazy-load additional scrollback.
    var scrollbackOffset: UInt {
        guard let surface = self.surface else { return 0 }
        return ghostty_surface_scrollback_offset(surface)
    }

    /// Returns true if the terminal is on the alternate screen (vim, less, htop, etc.)
    /// When on the alternate screen, there is no scrollback and scroll events go to the app.
    var isAlternateScreen: Bool {
        guard let surface = self.surface else { return false }
        return ghostty_surface_is_alternate_screen(surface)
    }

    // MARK: - Text Capture (for testing)

    /// Capture all visible text in the terminal viewport.
    /// Used for automated testing to verify rendering is correct.
    /// - Returns: The visible terminal text as a string, or nil if capture failed
    /// - Parameter wholeScreen: include the scrollback, not just the viewport
    /// - Parameter styled: keep the styling as VT (SGR) sequences, lines unwrapped
    /// The cursor's row: its top, in points from the top of this view, and its height
    func cursorRow() -> Session.CursorRow? {
        guard let surface = self.surface else { return nil }
        var x: Double = 0, y: Double = 0, w: Double = 0, h: Double = 0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        guard h > 0 else { return nil }
        // The IME point is the cursor's bottom-left
        return Session.CursorRow(top: CGFloat(y - h), height: CGFloat(h))
    }

    func captureVisibleText(wholeScreen: Bool = false, styled: Bool = false) -> String? {
        guard let surface = self.surface else {
            Logger.clauntty.warning("captureVisibleText: no surface")
            return nil
        }

        // Log terminal state for debugging
        let gridSize = ghostty_surface_size(surface)
        let scrollOffset = ghostty_surface_scrollback_offset(surface)
        let isAltScreen = ghostty_surface_is_alternate_screen(surface)

        // Get cursor position
        var cursorX: Double = 0
        var cursorY: Double = 0
        var cursorW: Double = 0
        var cursorH: Double = 0
        ghostty_surface_ime_point(surface, &cursorX, &cursorY, &cursorW, &cursorH)

        Logger.clauntty.verbose("captureVisibleText: grid=\(gridSize.columns)x\(gridSize.rows), scrollOffset=\(scrollOffset), altScreen=\(isAltScreen), cursor=(\(Int(cursorX)),\(Int(cursorY))), bounds=\(Int(self.bounds.width))x\(Int(self.bounds.height))")

        // Create selection spanning entire visible viewport
        var sel = ghostty_selection_s()
        let tag = wholeScreen ? GHOSTTY_POINT_SCREEN : GHOSTTY_POINT_VIEWPORT
        sel.top_left.tag = tag
        sel.top_left.coord = GHOSTTY_POINT_COORD_TOP_LEFT
        sel.top_left.x = 0
        sel.top_left.y = 0
        sel.bottom_right.tag = tag
        sel.bottom_right.coord = GHOSTTY_POINT_COORD_BOTTOM_RIGHT
        sel.bottom_right.x = 0
        sel.bottom_right.y = 0
        sel.rectangle = false

        var text = ghostty_text_s()
        let read = styled ? ghostty_surface_read_text_vt(surface, sel, &text) : ghostty_surface_read_text(surface, sel, &text)
        guard read else {
            Logger.clauntty.warning("captureVisibleText: ghostty_surface_read_text failed")
            return nil
        }
        defer { ghostty_surface_free_text(surface, &text) }

        guard let ptr = text.text, text.text_len > 0 else {
            Logger.clauntty.verbose("captureVisibleText: empty text")
            return ""
        }

        let result = String(cString: ptr)
        Logger.clauntty.verbose("captureVisibleText: captured \(result.count) chars, lines=\(result.components(separatedBy: "\n").count)")

        return result
    }

    // MARK: - UIKeyInput

    var hasText: Bool {
        return true
    }

    func insertText(_ text: String) {
        Logger.clauntty.verbose("insertText called: '\(text)' (\(text.count) chars)")
        dropSelectionForTyping()
        onTyped?()

        // Return with the Ctrl or Option toggle on
        if text == "\n" {
            let ctrl = accessoryBar.consumeCtrlModifier()
            let option = accessoryBar.consumeOptionModifier()
            if ctrl || option {
                var mods = GHOSTTY_MODS_NONE.rawValue
                if ctrl { mods |= GHOSTTY_MODS_CTRL.rawValue }
                if option { mods |= GHOSTTY_MODS_ALT.rawValue }
                sendEnterKey(mods: ghostty_input_mods_e(rawValue: mods))
                return
            }
        }

        // Check if Ctrl modifier is active from accessory bar
        if accessoryBar.consumeCtrlModifier() {
            // Convert character to control character (Ctrl+A = 0x01, Ctrl+C = 0x03, etc.)
            if let char = text.lowercased().first,
               let asciiValue = char.asciiValue,
               asciiValue >= 97 && asciiValue <= 122 {  // a-z
                let ctrlChar = UInt8(asciiValue - 96)  // a=1, b=2, ..., z=26
                onTextInput?(Data([ctrlChar]))
                Logger.clauntty.debugOnly("Ctrl+\(char) sent as 0x\(String(format: "%02X", ctrlChar))")
                return
            }
        }

        // Check if Option modifier is active from accessory bar
        if accessoryBar.consumeOptionModifier() {
            // Option+key sends ESC + key (meta key behavior)
            if let data = text.data(using: .utf8) {
                var escapedData = Data([0x1B])  // ESC
                escapedData.append(data)
                onTextInput?(escapedData)
                Logger.clauntty.debugOnly("Option+'\(text)' sent as ESC + key")
                return
            }
        }

        // Convert newline (LF) to carriage return (CR) for terminal compatibility
        // iOS keyboard sends \n but terminals expect \r for Enter
        let terminalText = text.replacingOccurrences(of: "\n", with: "\r")

        // Send text input to SSH (not directly to Ghostty)
        // SSH server will echo it back if needed, and we'll display via writeSSHOutput
        if let data = terminalText.data(using: .utf8) {
            onTextInput?(data)
        }
    }

    func deleteBackward() {
        Logger.clauntty.verbose("deleteBackward called")
        dropSelectionForTyping()
        onTyped?()
        // Send backspace (ASCII DEL 0x7F or BS 0x08) to SSH
        let backspace = Data([0x7F])  // DEL character
        onTextInput?(backspace)
    }

    // MARK: - Hardware Keyboard Support

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false

        for press in presses {
            guard let key = press.key else { continue }

            if key.keyCode == .keyboardReturnOrEnter {
                let mods = ghosttyMods(key.modifierFlags)
                if mods != GHOSTTY_MODS_NONE {
                    sendEnterKey(mods: mods)
                    handled = true
                    continue
                }
            }

            if let data = dataForKey(key) {
                onTyped?()
                onTextInput?(data)
                handled = true
            }
        }

        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    /// Send Enter with modifiers through Ghostty's key encoder. Keys are otherwise sent
    /// as raw bytes, and Enter's (CR) can't carry a modifier, so Ctrl+Enter arrived as
    /// plain Enter. Ghostty encodes it for the keyboard protocol the program enabled
    /// (kitty: ESC[13;5u, modifyOtherKeys: ESC[27;5;13~; legacy programs still get CR).
    /// The bytes come back through the pty input callback and go to SSH.
    func sendEnterKey(mods: ghostty_input_mods_e) {
        guard let surface else { return }
        for action in [GHOSTTY_ACTION_PRESS, GHOSTTY_ACTION_RELEASE] {
            var key = ghostty_input_key_s()
            key.action = action
            key.mods = mods
            key.consumed_mods = GHOSTTY_MODS_NONE
            key.keycode = 0x24  // Return; Ghostty uses Mac keycodes on iOS
            key.text = nil
            key.unshifted_codepoint = 0x0D
            key.composing = false
            _ = ghostty_surface_key(surface, key)
        }
        Logger.clauntty.debugOnly("Enter sent through Ghostty with mods \(mods.rawValue)")
    }

    private func ghosttyMods(_ flags: UIKeyModifierFlags) -> ghostty_input_mods_e {
        var mods = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { mods |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { mods |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.alternate) { mods |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { mods |= GHOSTTY_MODS_SUPER.rawValue }
        return ghostty_input_mods_e(rawValue: mods)
    }

    /// Convert UIKey to terminal escape sequence data
    private func dataForKey(_ key: UIKey) -> Data? {
        switch key.keyCode {
        // Escape key
        case .keyboardEscape:
            return Data([0x1B])  // ESC

        // Arrow keys (send ANSI escape sequences)
        case .keyboardUpArrow:
            return Data([0x1B, 0x5B, 0x41])  // ESC [ A
        case .keyboardDownArrow:
            return Data([0x1B, 0x5B, 0x42])  // ESC [ B
        case .keyboardRightArrow:
            return Data([0x1B, 0x5B, 0x43])  // ESC [ C
        case .keyboardLeftArrow:
            return Data([0x1B, 0x5B, 0x44])  // ESC [ D

        // Tab
        case .keyboardTab:
            return Data([0x09])  // TAB

        // Enter/Return (with modifiers it goes through sendEnterKey, see pressesBegan)
        case .keyboardReturnOrEnter:
            return Data([0x0D])  // CR

        // Function keys
        case .keyboardF1:
            return Data([0x1B, 0x4F, 0x50])  // ESC O P
        case .keyboardF2:
            return Data([0x1B, 0x4F, 0x51])  // ESC O Q
        case .keyboardF3:
            return Data([0x1B, 0x4F, 0x52])  // ESC O R
        case .keyboardF4:
            return Data([0x1B, 0x4F, 0x53])  // ESC O S

        // Home/End/PageUp/PageDown
        case .keyboardHome:
            return Data([0x1B, 0x5B, 0x48])  // ESC [ H
        case .keyboardEnd:
            return Data([0x1B, 0x5B, 0x46])  // ESC [ F
        case .keyboardPageUp:
            return Data([0x1B, 0x5B, 0x35, 0x7E])  // ESC [ 5 ~
        case .keyboardPageDown:
            return Data([0x1B, 0x5B, 0x36, 0x7E])  // ESC [ 6 ~

        // Delete (forward delete)
        case .keyboardDeleteForward:
            return Data([0x1B, 0x5B, 0x33, 0x7E])  // ESC [ 3 ~

        default:
            // Check for Ctrl+key combinations
            if key.modifierFlags.contains(.control), let char = key.charactersIgnoringModifiers.first {
                let asciiValue = char.asciiValue ?? 0
                // Ctrl+A through Ctrl+Z = 0x01 through 0x1A
                if asciiValue >= 97 && asciiValue <= 122 {  // a-z
                    return Data([UInt8(asciiValue - 96)])
                }
            }
            return nil
        }
    }
}

// MARK: - UIEditMenuInteractionDelegate

extension TerminalSurfaceView: UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]) -> UIMenu? {
        // Return default menu with Copy/Paste
        guard let point = menuSelectPoint else { return UIMenu(children: suggestedActions) }
        let select = UIAction(title: "Select") { [weak self] _ in
            // Once this menu has gone, for the one with Copy
            DispatchQueue.main.async { self?.selectWord(at: point) }
        }
        return UIMenu(children: [select] + suggestedActions)
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration, animator: any UIEditMenuInteractionAnimating) {
        animator.addCompletion {
            self.isEditMenuVisible = false
        }
    }
}

// MARK: - Preview

#Preview {
    TerminalSurface(ghosttyApp: GhosttyApp())
        .ignoresSafeArea()
}

/// A surface pointer handed to the queues that free it after its view is gone
private struct SendableSurface: @unchecked Sendable {
    let surface: ghostty_surface_t
    init(_ surface: ghostty_surface_t) { self.surface = surface }
}
