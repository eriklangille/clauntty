import Foundation
import NIOCore
import NIOSSH
import os.log
import SwiftUI

/// Manages all terminal sessions, web tabs, and connection pooling
/// Reuses SSH connections when opening multiple tabs to the same server
@MainActor
class SessionManager: ObservableObject {
    // MARK: - Published State

    /// All active terminal sessions
    @Published var sessions: [Session] = []

    /// All active web tabs
    @Published var webTabs: [WebTab] = []

    /// Ports being forwarded without a web tab (background forwarding)
    @Published var forwardedPorts: [ForwardedPort] = []

    /// Images sent with `clauntty show`, presented full screen while non-nil (the tab
    /// bar; agent mode keeps them with their windows)
    @Published var imageViewer: ImageViewerContent?

    /// Agent mode: each window's images (by its tab id), shown in its corner until cleared.
    /// The Mac always keeps them here, by workspace. Kept on disk until cleared
    /// (`WaitingImages`), so a restart doesn't lose them.
    @Published var windowImages: [UUID: ImageViewerContent] = [:] {
        didSet {
            guard !restoringImages else { return }
            keepClosedImages(from: oldValue)
            WaitingImages.save(open: windowImages, recent: recentImages)
        }
    }
    /// Each window's images that were closed, oldest first, to reopen (Pane > Reopen
    /// Images): the last `recentImagesKept`, for as long as the host keeps an inbox entry
    @Published private(set) var recentImages: [UUID: ImageViewerContent] = [:] {
        didSet { if !restoringImages { WaitingImages.save(open: windowImages, recent: recentImages) } }
    }
    /// Both are being set from disk: a save between them would drop the other's files
    private var restoringImages = false
    static let recentImagesKept = 20
    /// Windows with images, open or closed
    var imageWindows: Set<UUID> { Set(windowImages.keys).union(recentImages.keys) }
    /// A window whose images should open (a notification for them was tapped)
    @Published var openImagesWindow: UUID?
    /// A session whose window should open, from the overview too (a notification for its
    /// pane was tapped)
    @Published var openPaneSession: UUID?
    /// A tapped notification's pane that isn't in a workspace here yet (made while the app
    /// was away): shown when the host lists it, if that's before `until`
    var paneToShow: (id: String, until: Date)?

    /// A Mac host to offer spawnd for, so code signing works in its sessions (asked
    /// while non-nil)
    @Published var spawndOffer: SpawndOffer?
    /// What installing spawnd reported, when the user should see it
    @Published var spawndMessage: String?
    /// Macs offered spawnd this run, by their own name. "Not now" isn't saved, so the
    /// offer comes back the next time the app connects to the Mac.
    private var spawndOffered: Set<String> = []

    struct SpawndOffer: Identifiable {
        /// The Mac's own name, or the connection's pool key
        let id: String
        let config: SavedConnection
        var hostName: String { config.displayName }
    }

    /// `clauntty show a.png b.png` sends one command per file; collect them into one viewer
    private var pendingImagePaths: [PendingImage] = []

    private struct PendingImage {
        let session: Session
        let path: String
        let inboxId: String?
        let pane: String?
    }
    private var pendingImageTask: Task<Void, Never>?

    /// Inbox entries shown or being shown this run. The live command and the inbox check
    /// on connect can both bring the same entry.
    private var inboxIdsSeen: Set<String> = []

    /// Reviews from `clauntty review`, oldest first; the first is shown while there's one
    /// (SessionManager+Reviews.swift)
    @Published var reviews: [Review] = []
    /// Reviews closed for now: they wait, unanswered (the Mac's sidebar badge opens them)
    @Published var hiddenReviews: Set<String> = []
    /// The phone's review opened from its window's tile, wherever the user is
    @Published var openedReview: String?
    /// How each review on screen closes when the user closes it: it knows whether they've
    /// written anything (`closeByUser`)
    var reviewClosers: [String: () -> Void] = [:]
    /// Reviews downloaded or downloading this run (the live command and the check on
    /// connect can both bring one)
    var reviewIdsSeen: Set<String> = []

    /// Currently active tab type and ID
    enum ActiveTab: Equatable {
        case terminal(UUID)
        case web(UUID)
    }

    @Published var activeTab: ActiveTab?

    /// Version counter incremented when session states change (for SwiftUI updates)
    @Published var sessionStateVersion: Int = 0

    /// Global tab ordering - list of tab IDs in display order
    /// Contains all terminal session IDs and web tab IDs mixed together
    @Published var tabOrder: [UUID] = []

    /// Tabs that show several panes, one at a time (see SessionManager+Groups.swift)
    @Published var sessionGroups: [SessionGroup] = []

    /// Previously active tab (for "go back" navigation)
    private(set) var previousActiveTab: ActiveTab?

    /// Currently active terminal session (if a terminal is active)
    var activeSession: Session? {
        if case .terminal(let id) = activeTab {
            return sessions.first { $0.id == id }
        }
        return nil
    }

    /// Currently active web tab (if a web tab is active)
    var activeWebTab: WebTab? {
        if case .web(let id) = activeTab {
            return webTabs.first { $0.id == id }
        }
        return nil
    }

    /// Sessions on screen together (the Mac shows a tab's split panes side by side).
    /// Switching between them doesn't pause the one left; whoever sets this pauses
    /// those that leave the screen.
    var shownTogether: Set<UUID> = []

    /// A pane's agent started needing the user ("Needs you", or the agent's note;
    /// `needsYou`) or finished ("Finished"), or nil: it's working again. The Mac's
    /// notifications.
    var onPaneAttention: ((_ title: String, _ body: String?, _ paneId: String, _ needsYou: Bool) -> Void)?

    /// The pane is on screen: the one shown, or a split beside it
    func isPaneOnScreen(_ paneId: String) -> Bool {
        sessions.contains { $0.pane?.paneId == paneId && ($0.id == activeSessionId || shownTogether.contains($0.id)) }
    }

    /// Legacy compatibility - active session ID
    var activeSessionId: UUID? {
        get {
            if case .terminal(let id) = activeTab {
                return id
            }
            return nil
        }
        set {
            if let id = newValue {
                activeTab = .terminal(id)
            }
        }
    }

    // MARK: - Connections

    /// Each host's SSH connections, keyed by "user@host:port" (see SessionManager+Connections)
    var hostConnections: [String: [SSHConnection]] = [:]
    /// A connection being opened to a host, for callers that need one meanwhile
    var connectingHosts: [String: Task<SSHConnection, Error>] = [:]
    /// Lets idle panes go once switching has settled (releaseIdlePanes)
    var idleReleaseTask: Task<Void, Never>?
    /// Hosts whose rtach binary was checked this launch (hostDeployer)
    var verifiedHosts: Set<String> = []
    /// A host's binary being checked or deployed, for callers that need it meanwhile
    var deployingHosts: [String: Task<RtachDeployer, Error>] = [:]

    // MARK: - Reconnection Throttling

    /// Tracks last reconnect attempt time per session to prevent crash loops
    private var lastReconnectAttempt: [UUID: Date] = [:]

    /// Minimum time between reconnect attempts (prevents rapid crash loops)
    private let reconnectBackoff: TimeInterval = 2.0

    // MARK: - Connection Health

    private var connectionCheckTask: Task<Void, Never>?
    /// Another check was asked for while one was running
    private var connectionRecheckPending = false

    // MARK: - Session Management

    /// Create a new session for a connection config
    /// Reuses existing SSH connection if available
    func createSession(for config: SavedConnection) -> Session {
        let session = Session(connectionConfig: config)

        // Set up callback to increment version when state changes (triggers SwiftUI updates)
        session.onStateChange = { [weak self] in
            self?.sessionStateVersion += 1
        }

        sessions.append(session)

        // Add to global tab order
        tabOrder.append(session.id)
        saveTabOrder()

        // Always make new session active (user just opened it)
        activeSessionId = session.id

        Logger.clauntty.debugOnly("SessionManager: created session \(session.id.uuidString.prefix(8)) for \(config.host)")
        return session
    }

    /// Whether to use rtach for session persistence
    /// Reads from UserDefaults, defaults to true
    var useRtach: Bool {
        UserDefaults.standard.object(forKey: "sessionManagementEnabled") as? Bool ?? true
    }

    /// Cache of RtachDeployer per connection (for session listing)
    var rtachDeployers: [String: RtachDeployer] = [:]

    /// Each connected host's workspaces, from the last refresh
    var knownWorkspaces: [UUID: [RemoteWorkspace]] = [:]
    /// Each host's own name, from the last refresh (workspace tab ids are made from it)
    var knownHostNames: [UUID: String] = [:]
    /// Panes whose session ended: left out of every workspace list, since the host can
    /// still list one for a moment after it ends
    var endedPanes: Set<String> = []
    /// Workspaces dragged to a new place here that the host hasn't been told yet, by
    /// connection, and the task that tells it once the drag settles
    var pendingWorkspaceMoves: [UUID: (groupIds: [UUID], send: Task<Void, Never>, token: UUID)] = [:]
    /// Each host's workspace panes. They're shown in their workspace's tab, never as plain tabs.
    var workspacePaneIds: [UUID: Set<String>] = [:]
    /// A workspace action that failed, to show the user
    @Published var workspaceMessage: String?
    /// Each pane's last state from rtach
    var paneStates: [String: RemotePaneState] = [:] {
        didSet { followChats(from: oldValue) }
    }

    /// A pane's program says whether it's a chat, for every device attached to it
    private func followChats(from old: [String: RemotePaneState]) {
        for session in sessions {
            guard let pane = session.rtachSessionId, let state = paneStates[pane], old[pane]?.fg != state.fg else { continue }
            session.paneProgramChanged(state.fg, agentSession: state.agentSession)
        }
    }
    /// Panes whose agent finished while the user wasn't looking, on a host without
    /// `done_at` (rtach before 2.33.0): shown as done until seen
    var unseenDonePanes: Set<String> = []
    /// The finish (`done_at`) the user last saw in each pane, kept across launches: a pane
    /// whose agent finished since shows as done
    var seenDoneAt: [String: Int64] = UserDefaults.standard.dictionary(forKey: SessionManager.seenDoneAtKey) as? [String: Int64] ?? [:] {
        didSet { UserDefaults.standard.set(seenDoneAt, forKey: Self.seenDoneAtKey) }
    }
    static let seenDoneAtKey = "clauntty_seen_done_at"
    /// When the user last typed or pasted into each pane from this app, kept across
    /// launches: the Mac sidebar's "4m". rtach doesn't record it yet, so other devices'
    /// typing doesn't count.
    @Published var lastInteraction: [String: Date] =
        (UserDefaults.standard.dictionary(forKey: SessionManager.lastInteractionKey) as? [String: Double] ?? [:])
            .mapValues { Date(timeIntervalSince1970: $0) } {
        didSet { UserDefaults.standard.set(lastInteraction.mapValues(\.timeIntervalSince1970), forKey: Self.lastInteractionKey) }
    }
    static let lastInteractionKey = "clauntty_last_interaction"

    /// UserDefaults key for persisted tabs
    private let persistedWebTabsKey = "clauntty_persisted_web_tabs"
    private let activeTabIdKey = "clauntty_active_tab_id"
    private let tabOrderKey = "clauntty_tab_order"

    /// Connect SSH and list existing rtach sessions
    /// Returns sessions and deployer, or nil if rtach is disabled or deployment fails
    func connectAndListSessions(for config: SavedConnection) async throws -> (sessions: [RtachSession], deployer: RtachDeployer)? {
        let poolKey = connectionKey(for: config)
        _ = try await hostConnection(for: config)

        guard useRtach else { return nil }

        // Deploy rtach and list sessions
        do {
            let deployer = try await hostDeployer(for: config)
            rtachDeployers[poolKey] = deployer
            Logger.clauntty.debugOnly("SessionManager: listing sessions...")
            let sessions = try await deployer.listSessions()
            Logger.clauntty.debugOnly("SessionManager: found \(sessions.count) existing sessions")
            return (sessions: sessions, deployer: deployer)
        } catch {
            Logger.clauntty.warning("SessionManager: rtach deployment failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: spawnd

    /// Offer spawnd for a Mac host that doesn't have it, once per run
    func offerSpawndIfNeeded(_ deployer: RtachDeployer, config: SavedConnection) {
        if config.isLocal {
            installLocalSpawndIfNeeded(deployer)
            return
        }
        let key = deployer.spawndHostName ?? connectionKey(for: config)
        guard deployer.spawndInstalled == false, !spawndOffered.contains(key) else { return }
        spawndOffered.insert(key)
        spawndOffer = SpawndOffer(id: key, config: config)
    }

    /// This Mac gets spawnd too, without asking, though signing already works in the app's
    /// desktop session: when an app that isn't allowed in the background quits, macOS ends
    /// every process it started, and a master started from one of its panes stays in its
    /// coalition however it detaches, so every quit (or update) ended This Mac's sessions.
    /// Started by spawnd, launchd's, they outlive the app. Sessions started before it keep
    /// the app's coalition. Never with a scratch home (`CLAUNTTY_LOCAL_HOME`): spawnd's
    /// launchd label is fixed, and installing it there would replace the real one.
    private func installLocalSpawndIfNeeded(_ deployer: RtachDeployer) {
        #if os(macOS)
        guard deployer.spawndInstalled == false, LocalHost.home == NSHomeDirectory() else { return }
        Task {
            do {
                let output = try await deployer.installSpawnd()
                Logger.clauntty.info("SessionManager: spawnd install on this Mac: \(output)")
            } catch {
                Logger.clauntty.error("SessionManager: spawnd install on this Mac failed: \(error.localizedDescription)")
            }
        }
        #endif
    }

    func installSpawnd(_ offer: SpawndOffer) async {
        do {
            let output = try await withHost(offer.config) { connection in
                try await RtachDeployer(connection: connection).installSpawnd()
            }
            Logger.clauntty.info("SessionManager: spawnd install on \(offer.hostName): \(output)")
            // Loaded: nothing to say. Otherwise rtach explains (nobody logged in at the desktop).
            if !output.contains("installed and loaded") {
                spawndMessage = output
            }
        } catch {
            Logger.clauntty.error("SessionManager: spawnd install failed: \(error.localizedDescription)")
            spawndMessage = "Couldn't install it on \(offer.hostName): \(error.localizedDescription)"
            spawndOffered.remove(offer.id)
        }
    }

    /// Connect a session with optional rtach session ID
    /// - Parameter rtachSessionId: The rtach session to attach to, or nil for new session
    func connect(session: Session, rtachSessionId: String? = nil) async throws {
        Logger.clauntty.debugOnly("SessionManager.connect called for session \(session.id.uuidString.prefix(8))")
        // Another connect is under way (switchTo's lazy reconnect and the terminal view
        // appearing both start one for a new pane): wait for it. A second channel
        // attaches again with the same client id and replays the history into the
        // same terminal twice.
        if case .connecting = session.state {
            for _ in 0..<150 {
                guard case .connecting = session.state else { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            if case .connected = session.state { return }
        }
        // Already connected (the other caller finished first)
        if case .connected = session.state, session.hasAttachedChannel {
            Logger.clauntty.debugOnly("SessionManager.connect: session \(session.id.uuidString.prefix(8)) already connected")
            return
        }
        session.state = .connecting

        let config = session.connectionConfig
        let poolKey = connectionKey(for: config)

        // A channel on the host's shared connection, or a new one if it has no room
        var connection = try await paneConnection(for: config)
        // Uploads and image checks from this pane use it too
        session.sshConnection = connection

        // Build rtach command - deploy if needed
        var shellCommand: String? = nil
        var usingRtach = false
        if useRtach {
            // This version's rtach on the host (checked once per launch, shared)
            var deployer: RtachDeployer?
            do {
                deployer = try await hostDeployer(for: config)
            } catch {
                Logger.clauntty.warning("SessionManager: rtach deployment failed: \(error.localizedDescription)")
            }

            if let deployer = deployer {
                // Use session's rtach ID, or generate new UUID for new session
                let isNewSession = session.rtachSessionId == nil
                let sessionId = session.rtachSessionId ?? UUID().uuidString
                // Store back so we can track which rtach session this tab is using
                session.rtachSessionId = sessionId
                // Tabs are only saved once they have an rtach ID, and otherwise not until
                // the app backgrounds, so a crash or force quit before then lost new tabs
                if isNewSession {
                    savePersistence()
                }
                shellCommand = deployer.shellCommand(sessionId: sessionId, create: session.pane == nil)
                usingRtach = true
                Logger.clauntty.debugOnly("SessionManager: using rtach session: \(sessionId.prefix(8))...")

                // Update last accessed time for this session: two round trips the
                // attach doesn't need to wait for
                Task { try? await deployer.updateLastAccessed(sessionId: sessionId) }
            } else {
                Logger.clauntty.warning("SessionManager: rtach not available, falling back to plain SSH (no session persistence)")
            }
        }

        // Create a new channel for this session with the correct terminal size
        Logger.clauntty.debugOnly("SessionManager: creating channel for \(session.id.uuidString.prefix(8)), command=\(shellCommand ?? "shell"), rtach=\(usingRtach)")
        // Through the main queue, which keeps the order they arrived in: a Task per chunk
        // doesn't, and a swapped pair left rtach's stream unreadable (the pane went blank
        // until the app restarted)
        let attachToken = session.expectAttach()
        let onData: (Data) -> Void = { [weak session] data in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { session?.handleChannelData(data, token: attachToken) }
            }
        }
        let onInactive: () -> Void = { [weak self, weak session] in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                // Only if the session is still on a dead channel: it may have been
                // detached already, or reconnected on a new channel since
                guard let session, let current = session.sshChannel, !current.isActive else { return }
                Logger.clauntty.debugOnly("Session \(session.id.uuidString.prefix(8)): channel became inactive, marking disconnected")
                let sessionGone = session.channelHandler?.exitStatus == RtachDeployer.noSessionExit
                session.handleChannelInactive()
                // Its rtach session ended (it said `ended`, or there was none to
                // reattach to, or the user closed it): the tab ends too, rather than
                // reconnecting
                if sessionGone || session.isClosing || session.hasEnded {
                    session.state = .remotelyDeleted
                    if let self, let pane = session.pane {
                        self.paneEnded(pane.paneId, config: session.connectionConfig)
                    }
                    return
                }
                // The server may have closed it while the app was suspended; the close
                // arrives just after foregrounding, past the foreground handler's checks.
                // Without this the tab sits on a stale screen until the app restarts.
                session.onNeedsReconnect?()
            } }
        }
        let channel: Channel
        let handler: SSHChannelHandler
        do {
            (channel, handler) = try await connection.createChannel(
                terminalSize: session.attachSize,
                command: shellCommand,
                onDataReceived: onData,
                onChannelInactive: onInactive
            )
        } catch let error where connection.isConnected {
            // The connection is up but refused the channel: the server allows fewer
            // sessions per connection than we assumed (MaxSessions). On another one.
            Logger.clauntty.warning("SessionManager: \(config.displayName) refused a channel (\(error.localizedDescription)), opening another connection")
            connection.releasePane()
            channelRefused(on: connection)
            connection = try await paneConnection(for: config)
            session.sshConnection = connection
            do {
                (channel, handler) = try await connection.createChannel(
                    terminalSize: session.attachSize,
                    command: shellCommand,
                    onDataReceived: onData,
                    onChannelInactive: onInactive
                )
            } catch {
                connection.releasePane()
                throw error
            }
        } catch {
            connection.releasePane()
            throw error
        }
        // The pane's place on the connection is the channel's now, until it closes
        channel.closeFuture.whenComplete { [connection] _ in
            Task { @MainActor in connection.releasePane() }
        }
        Logger.clauntty.debugOnly("SessionManager: channel created for \(session.id.uuidString.prefix(8))")

        session.attach(channel: channel, handler: handler, connection: connection, expectsRtach: usingRtach)

        // Wire up OSC 777 callbacks for port forwarding
        session.onPortForwardRequested = { [weak self, weak session] port in
            guard let self = self, let session = session else { return }
            self.handlePortForwardRequest(from: session, port: port)
        }
        session.onOpenTabRequested = { [weak self, weak session] port, pane, path in
            guard let self = self, let session = session else { return }
            self.handleOpenTabRequest(from: session, port: port, pane: pane, path: path)
        }
        session.onOpenBrowserRequested = { [weak self, weak session] urlString in
            guard let self = self, let session = session else { return }
            self.handleOpenBrowserRequest(from: session, urlString: urlString)
        }
        session.onSessionEnded = { [weak self, weak session] in
            guard let self, let session, let pane = session.pane else { return }
            self.paneEnded(pane.paneId, config: session.connectionConfig)
        }
        session.onShowImageRequested = { [weak self, weak session] path, inboxId, pane in
            guard let self = self, let session = session else { return }
            self.handleShowImageRequest(from: session, path: path, inboxId: inboxId, pane: pane)
        }
        session.onReviewRequested = { [weak self, weak session] id in
            guard let self, let session else { return }
            self.handleReviewRequest(from: session, id: id)
        }
        session.onPaneStateChanged = { [weak self] paneId, json in
            self?.paneStateChanged(paneId: paneId, json: json)
        }
        session.onTyped = { [weak self, weak session] in
            guard let pane = session?.pane?.paneId else { return }
            self?.noteInteraction(pane)
        }
        session.onWorkspaceChanged = { [weak self, weak session] workspaceId, paneId in
            guard let self = self, let session = session else { return }
            Task { await self.workspaceChanged(on: session.connectionConfig, workspaceId: workspaceId, paneId: paneId) }
        }

        // Wire up auto-reconnect callback for when send detects nil channel
        session.onNeedsReconnect = { [weak self, weak session] in
            guard let self = self, let session = session else { return }
            // Only the tab you're in, and the panes on screen beside it in a split (on a
            // shared connection they drop together)
            guard self.activeTab == .terminal(session.id) || self.shownTogether.contains(session.id) else {
                Logger.clauntty.debugOnly("SessionManager: session \(session.id.uuidString.prefix(8)) needs reconnect but is not active, skipping auto-reconnect")
                return
            }
            // In the background the foreground handler reconnects it on return
            guard PlatformApp.isActive else { return }
            TailscaleDebugLog.note("tab \(session.id.uuidString.prefix(8)) lost its connection, reconnecting")
            Logger.clauntty.debugOnly("SessionManager: active session \(session.id.uuidString.prefix(8)) needs reconnect, triggering auto-reconnect")
            Task {
                do {
                    try await self.reconnect(session: session)
                    Logger.clauntty.debugOnly("SessionManager: auto-reconnect succeeded for session \(session.id.uuidString.prefix(8))")
                } catch {
                    Logger.clauntty.error("SessionManager: auto-reconnect failed for session \(session.id.uuidString.prefix(8)): \(error.localizedDescription)")
                }
            }
        }

        Logger.clauntty.debugOnly("SessionManager: session \(session.id.uuidString.prefix(8)) connected and attached")

        if usingRtach {
            checkImageInbox(for: session)
            checkReviews(for: session)
            // At launch the phone attaches every pane: let the idle ones go once it settles
            scheduleIdleRelease()
        }

        // Request notification permission on first session connect
        #if os(iOS)
        await NotificationManager.shared.requestAuthorizationIfNeeded()
        #endif
    }

    /// The image viewer's Send to Claude, to the pane that ran `clauntty show`; nil when
    /// that pane is gone. A pane that's resting attaches first (it has no connection to
    /// upload over until then).
    func imageSender(for content: ImageViewerContent?) -> (([(image: PlatformImage, note: String)]) -> Void)? {
        guard let id = content?.source, sessions.contains(where: { $0.id == id }) else { return nil }
        return { [weak self] images in
            guard let self, let session = self.sessions.first(where: { $0.id == id }) else { return }
            Task { @MainActor in
                if !session.hasAttachedChannel {
                    do { try await self.reconnect(session: session) } catch { return }
                }
                session.sendImages(images)
            }
        }
    }

    /// Reconnect a disconnected session
    /// Uses the session's existing rtach session ID to reattach
    func reconnect(session: Session) async throws {
        guard session.needsReconnect else {
            Logger.clauntty.debugOnly("SessionManager: session \(session.id.uuidString.prefix(8)) is healthy (state=\(session.stateDescription)), skipping reconnect")
            return
        }

        // Throttle reconnect attempts to prevent crash loops
        if let lastAttempt = lastReconnectAttempt[session.id],
           Date().timeIntervalSince(lastAttempt) < reconnectBackoff {
            Logger.clauntty.debugOnly("SessionManager: throttling reconnect for session \(session.id.uuidString.prefix(8)) (too soon)")
            return
        }
        lastReconnectAttempt[session.id] = Date()

        guard let rtachSessionId = session.rtachSessionId else {
            Logger.clauntty.warning("SessionManager: session \(session.id.uuidString.prefix(8)) has no rtach session ID, cannot reconnect")
            throw SessionError.notConnected
        }

        Logger.clauntty.debugOnly("SessionManager: reconnecting session \(session.id.uuidString.prefix(8)) (state=\(session.stateDescription), channel=\(session.hasAttachedChannel ? "attached" : "missing")) to rtach session \(rtachSessionId.prefix(8))")

        // connect() checks rtach on the host (hostDeployer) after marking the session
        // connecting, so it says "Connecting…" meanwhile, not "Disconnected"
        // Reconnect using existing rtach session ID
        do {
            try await connect(session: session, rtachSessionId: rtachSessionId)
            TailscaleDebugLog.note("reconnected tab \(session.id.uuidString.prefix(8))")
        } catch {
            // connect() leaves it "connecting", which every later reconnect skips:
            // the tab would stay dead until the app restarts
            if session.state == .connecting {
                session.state = .disconnected
            }
            // It failed: say so, rather than sit quietly on the old screen
            session.isResting = false
            session.reconnectFailed = true
            TailscaleDebugLog.note("reconnecting tab \(session.id.uuidString.prefix(8)) failed: \(error.localizedDescription)")
            throw error
        }
    }

    /// Round-trip every open SSH connection, close the ones that don't answer, then
    /// reconnect the active tab. After the network changes a connection can still look
    /// open while nothing gets through: typing is buffered, no output arrives, and the
    /// tab stays frozen until TCP gives up minutes later.
    func checkConnections(reason: String) {
        guard connectionCheckTask == nil else {
            connectionRecheckPending = true
            return
        }
        connectionCheckTask = Task {
            await runConnectionCheck(reason: reason)
            connectionCheckTask = nil
            if connectionRecheckPending {
                connectionRecheckPending = false
                checkConnections(reason: reason)
            }
        }
    }

    /// Push notifications were turned on or off, or the phone got its key: tell each
    /// connected host (new connections get it when rtach is deployed)
    func updatePushFiles() {
        // One connection per host is enough: they all reach the same files
        for connections in hostConnections.values {
            guard let connection = connections.first(where: \.isConnected) else { continue }
            Task { await RtachDeployer(connection: connection).updatePushFile() }
        }
    }

    private func runConnectionCheck(reason: String) async {
        // Each host's connections, shared by its panes, commands and forwards
        var connections: [ObjectIdentifier: SSHConnection] = [:]
        for connection in allConnections {
            connections[ObjectIdentifier(connection)] = connection
        }
        Logger.clauntty.debugOnly("SessionManager: checking \(connections.count) connection(s) (\(reason))")
        TailscaleDebugLog.note("checking \(connections.count) connection(s) (\(reason))")

        // A live connection answers within a fraction of a second; a dead one took 6-8 s
        // to find out, the tab "Resuming" all along. Past 1.5 s a new connection (~0.2 s,
        // rtach keeps the session) is quicker even when the old one would have answered.
        let dead = await withTaskGroup(of: SSHConnection?.self) { group in
            for connection in connections.values {
                group.addTask { await connection.isResponsive(timeout: .milliseconds(1500)) ? nil : connection }
            }
            var dead: [SSHConnection] = []
            for await connection in group {
                if let connection { dead.append(connection) }
            }
            return dead
        }

        for connection in dead {
            Logger.clauntty.warning("SessionManager: connection to \(connection.host) stopped responding, closing it")
            TailscaleDebugLog.note("connection to \(connection.host) stopped responding, closing it")
            // The active tab reconnects below
            dropConnection(connection, reconnect: false)
        }
        // A live connection with nothing to send (an idle prompt) never ends the resuming
        // overlay with data, so the answered probe does
        for session in sessions where session.sshConnection?.isConnected == true {
            session.endResuming()
        }
        // Drop anything built on a closed connection so the next use connects afresh
        hostConnections = hostConnections.mapValues { $0.filter(\.isConnected) }
        rtachDeployers = rtachDeployers.filter { $0.value.connection.isConnected }
        TailscaleDebugLog.note("check done: \(connections.count - dead.count) responsive, \(dead.count) closed")

        guard case .terminal(let id) = activeTab,
              let active = sessions.first(where: { $0.id == id }),
              active.state == .disconnected else { return }
        lastReconnectAttempt[active.id] = nil
        do {
            try await reconnect(session: active)
            Logger.clauntty.debugOnly("SessionManager: reconnected active session \(active.id.uuidString.prefix(8)) after connection check")
        } catch {
            Logger.clauntty.error("SessionManager: reconnect after connection check failed: \(error.localizedDescription)")
        }
    }

    /// Reconnect all disconnected sessions
    /// Called when app returns to foreground after background timeout
    func reconnectDisconnectedSessions() async {
        // Not the idle panes the app let go: they attach when they're shown
        let disconnectedSessions = sessions.filter { $0.state == .disconnected && !$0.isResting }

        if disconnectedSessions.isEmpty {
            Logger.clauntty.debugOnly("SessionManager: no disconnected sessions to reconnect")
            return
        }

        Logger.clauntty.debugOnly("SessionManager: reconnecting \(disconnectedSessions.count) disconnected sessions")

        for session in disconnectedSessions {
            do {
                try await reconnect(session: session)
                Logger.clauntty.debugOnly("SessionManager: reconnected session \(session.id.uuidString.prefix(8))")

                // Resume the active session after reconnect (others stay paused for battery)
                if activeTab == .terminal(session.id) {
                    session.resumeOutput()
                    Logger.clauntty.debugOnly("SessionManager: resumed active session \(session.id.uuidString.prefix(8)) after reconnect")
                }
            } catch {
                Logger.clauntty.error("SessionManager: failed to reconnect session \(session.id.uuidString.prefix(8)): \(error.localizedDescription)")
                // Keep session in disconnected state, user can try again
            }
        }
    }

    /// Close a session
    /// - Parameter killRemote: Whether to kill the rtach session on the server (default true)
    func closeSession(_ session: Session, killRemote: Bool = true) {
        Logger.clauntty.debugOnly("SessionManager: closing session \(session.id.uuidString.prefix(8)), killRemote=\(killRemote)")

        // Detach from channel
        session.detach()

        // Kill rtach session on server if requested
        if killRemote, let rtachSessionId = session.rtachSessionId {
            Task {
                await killRtachSession(sessionId: rtachSessionId, config: session.connectionConfig)
            }
        }

        // Remove from sessions list, then persistence: removePersistedTab saves the tab list
        // built from `sessions`, so saving first wrote the closed tab back and it
        // reappeared on the next launch
        sessions.removeAll { $0.id == session.id }
        removePersistedTab(session.id)

        // Remove from global tab order
        tabOrder.removeAll { $0 == session.id }
        saveTabOrder()

        // If this was the active session, switch to previous or fallback to first
        if activeSessionId == session.id {
            switchToTabAfterClose(closedTab: .terminal(session.id))
        }

        // Clear previousActiveTab if it was the closed session
        if case .terminal(let id) = previousActiveTab, id == session.id {
            previousActiveTab = nil
        }

        // Check if connection should be closed (no more sessions using it)
        closeIdleConnections()
    }

    /// Kill an rtach session on the remote server
    private func killRtachSession(sessionId: String, config: SavedConnection) async {
        let connection: SSHConnection
        do {
            connection = try await hostConnection(for: config)
        } catch {
            Logger.clauntty.error("SessionManager: failed to connect for session kill: \(error.localizedDescription)")
            return
        }

        let deployer = RtachDeployer(connection: connection)
        do {
            try await deployer.deleteSession(sessionId: sessionId)
            Logger.clauntty.debugOnly("SessionManager: killed rtach session \(sessionId.prefix(8))")
        } catch {
            Logger.clauntty.error("SessionManager: failed to kill rtach session: \(error.localizedDescription)")
        }
    }

    /// Switch to a different session
    /// If the session is disconnected, triggers lazy reconnection
    func switchTo(_ session: Session) {
        if let paneId = session.pane?.paneId {
            markPaneSeen(paneId)
        }
        let sessionTitle = session.title.prefix(20)
        let sessionId = session.id.uuidString.prefix(8)
        let previousId = activeSession?.id.uuidString.prefix(8) ?? "none"
        let previousTitle = activeSession?.title.prefix(20) ?? "none"

        Logger.clauntty.debugOnly("TAB_TAP: switchTo '\(sessionTitle)' [\(sessionId)] from '\(previousTitle)' [\(previousId)]")

        guard sessions.contains(where: { $0.id == session.id }) else {
            Logger.clauntty.warning("SessionManager: cannot switch to unknown session")
            return
        }
        // Track previous tab for "go back" navigation
        if let current = activeTab, current != .terminal(session.id) {
            previousActiveTab = current
        }

        // Pause the previous active session (battery optimization)
        if let previousSession = activeSession, previousSession.id != session.id,
           !shownTogether.contains(previousSession.id) {
            Logger.clauntty.debugOnly("TAB_TAP: pausing previous session '\(previousSession.title.prefix(20))'")
            previousSession.pauseOutput()
        }

        activeSessionId = session.id
        session.lastShownAt = Date()
        Logger.clauntty.debugOnly("TAB_TAP: activeSessionId set to \(sessionId)")

        // If the session is disconnected or channel-less, trigger lazy reconnect
        if session.state == .disconnected || (session.state == .connected && !session.hasAttachedChannel) {
            Logger.clauntty.debugOnly("SessionManager: lazy reconnecting session \(session.id.uuidString.prefix(8))")
            Task {
                do {
                    try await reconnect(session: session)
                } catch {
                    Logger.clauntty.error("SessionManager: lazy reconnect failed: \(error.localizedDescription)")
                }
            }
        } else {
            // Already connected - resume output
            session.resumeOutput()
        }
        scheduleIdleRelease()
    }

    /// Close all sessions
    func closeAllSessions() {
        Logger.clauntty.debugOnly("SessionManager: closing all sessions")
        for session in sessions {
            session.detach()
        }
        sessions.removeAll()
        activeSessionId = nil

        // Close all connections
        for connection in allConnections {
            connection.disconnect()
        }
        hostConnections.removeAll()
    }

    // MARK: - Connection Pooling

    /// The machine's shared SSH connection, connecting if there isn't a live one
    func pooledConnection(for config: SavedConnection) async throws -> SSHConnection {
        try await hostConnection(for: config)
    }

    /// Generate pool key for a connection config
    func connectionKey(for config: SavedConnection) -> String {
        return "\(config.username)@\(config.host):\(config.port)"
    }

    /// Get the number of sessions using a particular connection
    func sessionCount(for config: SavedConnection) -> Int {
        let key = connectionKey(for: config)
        return sessions.filter { connectionKey(for: $0.connectionConfig) == key }.count
    }

    // MARK: - Convenience

    /// Check if there are any active sessions or web tabs
    var hasSessions: Bool {
        !sessions.isEmpty || !webTabs.isEmpty
    }

    /// Check if there are only terminal sessions (no web tabs)
    var hasOnlyTerminals: Bool {
        !sessions.isEmpty && webTabs.isEmpty
    }

    // MARK: - Web Tab Management

    /// Scan for listening ports on a connection
    func scanPorts(for config: SavedConnection) async throws -> [RemotePort] {
        guard let connection = liveConnection(for: config) else {
            throw SessionError.notConnected
        }

        let scanner = PortScanner(connection: connection)
        return try await scanner.listListeningPorts()
    }

    /// Create a web tab for a remote port
    /// - Parameters:
    ///   - port: The remote port to forward
    ///   - config: Connection configuration
    ///   - makeActive: Whether to switch to this tab (default true)
    ///   - workspace: The workspace tab it belongs to; by default the one shown
    ///   - path: Where the page opens (`/admin?x=1`); by default the port's root
    func createWebTab(for port: RemotePort, config: SavedConnection, makeActive: Bool = true,
                      workspace: UUID?? = nil, path: String? = nil) async throws -> WebTab {
        let owner = workspace ?? activeSession?.groupId
        let connection = try await pooledConnection(for: config)

        let webTab = WebTab(remotePort: port, connectionConfig: config, sshConnection: connection)
        webTab.workspaceId = owner
        // Before forwarding: the web view is made, and loads it, once the tab is connected
        webTab.lastPath = path
        webTabs.append(webTab)

        // Add to global tab order
        tabOrder.append(webTab.id)
        saveTabOrder()

        // Start port forwarding
        try await webTab.startForwarding()

        // Make it active if requested
        if makeActive {
            activeTab = .web(webTab.id)
        }

        // Persist web tabs
        saveWebTabPersistence()

        Logger.clauntty.debugOnly("SessionManager: created web tab for port \(port.port)")
        return webTab
    }

    /// Open a remote port in a web tab: switches to an existing tab for it, or creates one
    /// (in `workspace`, by default the one shown). A background forward of the port is
    /// handed over to the tab since both bind the same local port.
    @discardableResult
    func openPortInTab(_ port: RemotePort, config: SavedConnection, workspace: UUID?? = nil) async throws -> WebTab {
        // Any tab for the port, including restored ones that haven't reconnected yet
        if let existing = webTabs(on: config).first(where: { $0.remotePort.port == port.port }) {
            switchTo(existing)
            return existing
        }
        let poolKey = connectionKey(for: config)
        if let index = forwardedPorts.firstIndex(where: {
            $0.remotePort.port == port.port && connectionKey(for: $0.connectionConfig) == poolKey
        }) {
            let forwarded = forwardedPorts.remove(at: index)
            await forwarded.stopForwarding()
        }
        return try await createWebTab(for: port, config: config, workspace: workspace)
    }

    /// Close a web tab
    func closeWebTab(_ webTab: WebTab) {
        Logger.clauntty.debugOnly("SessionManager: closing web tab for port \(webTab.remotePort.port)")

        Task {
            await webTab.close()
        }

        webTabs.removeAll { $0.id == webTab.id }

        // Remove from global tab order
        tabOrder.removeAll { $0 == webTab.id }
        saveTabOrder()

        // If this was active, switch to previous or fallback
        if case .web(let id) = activeTab, id == webTab.id {
            switchToTabAfterClose(closedTab: .web(webTab.id))
        }

        // Clear previousActiveTab if it was the closed web tab
        if case .web(let id) = previousActiveTab, id == webTab.id {
            previousActiveTab = nil
        }

        // Persist web tabs
        saveWebTabPersistence()

        closeIdleConnections()
    }

    /// Switch to a web tab
    func switchTo(_ webTab: WebTab) {
        guard webTabs.contains(where: { $0.id == webTab.id }) else {
            Logger.clauntty.warning("SessionManager: cannot switch to unknown web tab")
            return
        }
        // Track previous tab for "go back" navigation
        if let current = activeTab, current != .web(webTab.id) {
            previousActiveTab = current
        }
        activeTab = .web(webTab.id)

        // Restored and not connected yet, or its forward went with a connection: reconnect
        if webTab.state == .closed || webTab.forwardingLost {
            Logger.clauntty.debugOnly("SessionManager: web tab is closed or its forward is gone, reconnecting...")
            Task {
                do {
                    try await reconnectWebTab(webTab)
                } catch {
                    Logger.clauntty.error("SessionManager: failed to reconnect web tab: \(error.localizedDescription)")
                }
            }
        }

        Logger.clauntty.debugOnly("SessionManager: switched to web tab \(webTab.id.uuidString.prefix(8))")
    }

    /// Reconnect a web tab (establish SSH connection and start port forwarding)
    /// A web tab reconnects when it's shown (when switched to; in agent mode, when its
    /// window or pane is on screen, and when it goes back to closed there): a restored one,
    /// one whose page couldn't reach its port, and one whose forward went with the SSH
    /// connection it was on (the app was away and connected again).
    func reconnectIfNeeded(_ webTab: WebTab) async {
        guard webTab.state == .closed || webTab.forwardingLost else { return }
        do {
            try await reconnectWebTab(webTab)
        } catch {
            // Couldn't reach the host: Retry, not a spinner forever
            if webTab.state == .closed || webTab.state == .connecting {
                webTab.state = .error(error.localizedDescription)
            }
        }
    }

    func reconnectWebTab(_ webTab: WebTab) async throws {
        let config = webTab.connectionConfig

        // The window, the page and a switch can all ask at once: one reconnect, the rest
        // wait for it (two would both bind the port)
        if let pending = webTab.reconnecting {
            return try await pending.value
        }
        Logger.clauntty.debugOnly("SessionManager: reconnecting web tab for port \(webTab.remotePort.port)")
        let reconnecting = Task { @MainActor in
            defer { webTab.reconnecting = nil }
            let connection = try await hostConnection(for: config)
            // Reconnect the web tab with this connection
            try await webTab.reconnect(with: connection)
        }
        webTab.reconnecting = reconnecting
        try await reconnecting.value

        Logger.clauntty.debugOnly("SessionManager: web tab reconnected successfully")
    }

    /// Check if a port is already open in a web tab
    func webTabForPort(_ port: Int, config: SavedConnection) -> WebTab? {
        let poolKey = connectionKey(for: config)
        return webTabs.first { tab in
            tab.remotePort.port == port &&
            tab.sshConnection != nil &&
            connectionKey(for: tab.sshConnection!.host, tab.sshConnection!.port, tab.sshConnection!.username) == poolKey
        }
    }

    private func connectionKey(for host: String, _ port: Int, _ username: String) -> String {
        return "\(username)@\(host):\(port)"
    }

    /// Get session by ID
    func session(id: UUID) -> Session? {
        sessions.first { $0.id == id }
    }

    /// Check if an rtach session is already open in a tab
    /// Returns the Session if open, nil otherwise
    func sessionForRtach(_ rtachSessionId: String) -> Session? {
        sessions.first { $0.rtachSessionId == rtachSessionId }
    }

    // MARK: - Tab Reordering

    /// Move a terminal session to a new index
    func moveSession(from source: IndexSet, to destination: Int) {
        sessions.move(fromOffsets: source, toOffset: destination)
        Logger.clauntty.debugOnly("SessionManager: reordered sessions")
    }

    /// Move a terminal session by ID to a new index
    func moveSession(id: UUID, toIndex destination: Int) {
        guard let sourceIndex = sessions.firstIndex(where: { $0.id == id }) else { return }
        let session = sessions.remove(at: sourceIndex)
        let adjustedDestination = destination > sourceIndex ? destination - 1 : destination
        sessions.insert(session, at: min(adjustedDestination, sessions.count))
        Logger.clauntty.debugOnly("SessionManager: moved session to index \(adjustedDestination)")
    }

    /// Move a web tab to a new index
    func moveWebTab(from source: IndexSet, to destination: Int) {
        webTabs.move(fromOffsets: source, toOffset: destination)
        Logger.clauntty.debugOnly("SessionManager: reordered web tabs")
    }

    /// Move a web tab by ID to a new index
    func moveWebTab(id: UUID, toIndex destination: Int) {
        guard let sourceIndex = webTabs.firstIndex(where: { $0.id == id }) else { return }
        let webTab = webTabs.remove(at: sourceIndex)
        let adjustedDestination = destination > sourceIndex ? destination - 1 : destination
        webTabs.insert(webTab, at: min(adjustedDestination, webTabs.count))
        Logger.clauntty.debugOnly("SessionManager: moved web tab to index \(adjustedDestination)")
    }

    // MARK: - Global Tab Ordering

    /// Get all tabs in global display order
    /// Returns tabs in the order specified by tabOrder, with any unordered tabs appended at the end
    func orderedTabs() -> [TabItem] {
        var result: [TabItem] = []
        var orderedIds = Set<UUID>()

        // First, add tabs in the specified order
        for id in tabOrder {
            if let group = sessionGroups.first(where: { $0.id == id }) {
                if let session = currentSession(of: group) {
                    result.append(.terminal(session))
                }
                orderedIds.insert(id)
            } else if let session = sessions.first(where: { $0.id == id }) {
                result.append(.terminal(session))
                orderedIds.insert(id)
            } else if let webTab = webTabs.first(where: { $0.id == id }) {
                result.append(.web(webTab))
                orderedIds.insert(id)
            }
            // Skip IDs that no longer exist
        }

        // Append any tabs not in the order (newly created). Group pane sessions only
        // appear through their group's tab.
        for session in sessions where !orderedIds.contains(session.id) && session.groupId == nil {
            result.append(.terminal(session))
        }
        for webTab in webTabs where !orderedIds.contains(webTab.id) {
            result.append(.web(webTab))
        }

        return result
    }

    /// Move a tab from one global index to another
    /// Handles both terminal and web tabs in a unified order
    func moveTab(from sourceIndex: Int, to destinationIndex: Int) {
        guard sourceIndex >= 0, sourceIndex < tabOrder.count else { return }
        guard sourceIndex != destinationIndex else { return }  // No-op if same position

        let movedId = tabOrder.remove(at: sourceIndex)
        // Insert at destination index (clamped to valid range)
        // No adjustment needed - destinationIndex is where we want the item to end up
        let insertIndex = min(max(destinationIndex, 0), tabOrder.count)
        tabOrder.insert(movedId, at: insertIndex)

        saveTabOrder()
        moveWorkspaceOnHost(movedId)
        Logger.clauntty.debugOnly("SessionManager: moved tab from index \(sourceIndex) to \(insertIndex)")
    }

    /// Move a tab by ID to a specific global index
    func moveTab(id: UUID, toGlobalIndex destination: Int) {
        // Ensure tabOrder is complete before moving
        ensureTabOrderComplete()

        guard let sourceIndex = tabOrder.firstIndex(of: id) else {
            Logger.clauntty.warning("SessionManager: tab \(id) not found in tabOrder after sync")
            return
        }

        moveTab(from: sourceIndex, to: destination)
    }

    /// Move a tab to another's place: after it if it was above, before it if below
    func moveTab(id: UUID, to other: UUID) {
        ensureTabOrderComplete()
        guard let source = tabOrder.firstIndex(of: id), let destination = tabOrder.firstIndex(of: other) else { return }
        moveTab(from: source, to: destination)
    }

    /// Move a tab to the end of the order
    func moveTabToEnd(id: UUID) {
        // Ensure tabOrder is complete before moving
        ensureTabOrderComplete()

        // Remove from current position (if present)
        tabOrder.removeAll { $0 == id }
        // Append to end
        tabOrder.append(id)
        saveTabOrder()
        moveWorkspaceOnHost(id)
        Logger.clauntty.debugOnly("SessionManager: moved tab to end")
    }

    /// Ensure tabOrder contains all current tabs (rebuilds if incomplete)
    private func ensureTabOrderComplete() {
        let allIds = Set(sessions.filter { $0.groupId == nil }.map { $0.id } + webTabs.map { $0.id } + sessionGroups.map { $0.id })
        let orderedIds = Set(tabOrder)

        // Check if tabOrder is missing any tabs
        let missingIds = allIds.subtracting(orderedIds)
        if !missingIds.isEmpty {
            Logger.clauntty.debugOnly("SessionManager: tabOrder missing \(missingIds.count) tabs, rebuilding")
            // Append missing tabs (preserves existing order)
            for session in sessions where missingIds.contains(session.id) {
                tabOrder.append(session.id)
            }
            for group in sessionGroups where missingIds.contains(group.id) {
                tabOrder.append(group.id)
            }
            for webTab in webTabs where missingIds.contains(webTab.id) {
                tabOrder.append(webTab.id)
            }
            saveTabOrder()
        }

        // Also remove any stale IDs that no longer exist
        let staleIds = orderedIds.subtracting(allIds)
        if !staleIds.isEmpty {
            tabOrder.removeAll { staleIds.contains($0) }
            saveTabOrder()
        }
    }

    /// Save tab order to UserDefaults
    func saveTabOrder() {
        let orderStrings = tabOrder.map { $0.uuidString }
        UserDefaults.standard.set(orderStrings, forKey: tabOrderKey)
        Logger.clauntty.debugOnly("SessionManager: saved tab order with \(tabOrder.count) tabs")
    }

    /// Load tab order from UserDefaults
    func loadTabOrder() {
        guard let orderStrings = UserDefaults.standard.stringArray(forKey: tabOrderKey) else {
            Logger.clauntty.debugOnly("SessionManager: no saved tab order found, will migrate from existing tabs")
            migrateToGlobalTabOrder()
            return
        }
        tabOrder = orderStrings.compactMap { UUID(uuidString: $0) }
        Logger.clauntty.debugOnly("SessionManager: loaded tab order with \(self.tabOrder.count) tabs")
    }

    /// Migrate from per-type ordering to global tab order
    /// Called when no tabOrder exists but we have tabs (first launch after update)
    private func migrateToGlobalTabOrder() {
        // Only migrate if we have tabs
        guard !sessions.isEmpty || !webTabs.isEmpty else { return }

        Logger.clauntty.debugOnly("SessionManager: migrating to global tab order")

        // Build initial order: terminals first (in their array order), then web tabs
        tabOrder = sessions.map { $0.id } + webTabs.map { $0.id }

        saveTabOrder()
        Logger.clauntty.debugOnly("SessionManager: migrated \(self.tabOrder.count) tabs to global order")
    }

    // MARK: - Tab Navigation

    // MARK: - OSC 777 Port Forwarding

    /// Handle a port forward request from a session (triggered by OSC 777;forward;PORT)
    func handlePortForwardRequest(from session: Session, port: Int) {
        let config = session.connectionConfig
        let remotePort = RemotePort(id: port, port: port, process: nil, address: "127.0.0.1")

        Task {
            do {
                try await startForwarding(port: remotePort, config: config)
                Logger.clauntty.debugOnly("SessionManager: forwarded port \(port) via OSC 777")
            } catch {
                Logger.clauntty.error("SessionManager: failed to forward port \(port): \(error)")
            }
        }
    }

    /// Handle an open tab request from a session (`clauntty tab`), without switching to
    /// it. The tab goes under the workspace of the pane that asked, else the session's.
    func handleOpenTabRequest(from session: Session, port: Int, pane: String? = nil, path: String? = nil) {
        let workspace = pane.flatMap { pane in
            sessionGroups.first { $0.panes.contains { $0.id == pane } }?.id
        } ?? session.groupId
        let config = session.connectionConfig
        let remotePort = RemotePort(id: port, port: port, process: nil, address: "127.0.0.1")

        Task {
            do {
                // Already open (restored ones too, which haven't reconnected yet): it goes
                // to the path if there is one, else stays where it is. Not switched to.
                if let existing = webTabs(on: config).first(where: { $0.remotePort.port == port }) {
                    Logger.clauntty.debugOnly("SessionManager: web tab for port \(port) already exists")
                    if existing.forwardingLost { try? await reconnectWebTab(existing) }
                    if let path { existing.show(path) }
                    return
                }

                // Create new web tab in background (don't switch to it)
                _ = try await createWebTab(for: remotePort, config: config, makeActive: false,
                                           workspace: .some(workspace), path: path)
                Logger.clauntty.debugOnly("SessionManager: opened web tab for port \(port) via OSC 777 (background)")
            } catch {
                Logger.clauntty.error("SessionManager: failed to open tab for port \(port): \(error)")
            }
        }
    }

    /// Handle a browser URL open request from a session (triggered by "browser;URL" command)
    ///
    /// If the URL carries a localhost callback (CLI logins like Claude Code and
    /// Codex), that port is forwarded before Safari opens so the redirect reaches
    /// the CLI on the remote host. The forward stays open like a manual one and
    /// shows in the tab switcher's badge.
    private func handleOpenBrowserRequest(from session: Session, urlString: String) {
        guard let url = URL(string: urlString) else {
            Logger.clauntty.warning("Invalid browser URL from rtach: \(urlString)")
            return
        }

        let config = session.connectionConfig
        Task { @MainActor in
            for port in LoopbackCallback.ports(in: url) {
                let remotePort = RemotePort(id: port, port: port, process: nil, address: "127.0.0.1")
                do {
                    try await startForwarding(port: remotePort, config: config)
                    Logger.clauntty.debugOnly("SessionManager: forwarded callback port \(port) for browser URL")
                } catch {
                    // Open the page anyway; the user can still forward by hand
                    Logger.clauntty.error("SessionManager: failed to forward callback port \(port): \(error)")
                }
            }
            await PlatformApp.open(url)
            Logger.clauntty.debugOnly("Opened browser URL: \(urlString)")
        }
    }

    /// Largest image `clauntty show` will download
    private static let maxImageBytes = 20 * 1024 * 1024
    /// Largest video
    private static let maxVideoBytes = 200 * 1024 * 1024

    /// A downloaded video, written where its window keeps its images (AVFoundation plays
    /// files), with its first frame
    private func videoItem(name: String, data: Data, window: UUID?) async -> ImageViewerContent.Item {
        let id = UUID()
        guard let file = WaitingImages.videoFile(item: id, name: name, workspace: window),
              (try? data.write(to: file, options: .atomic)) != nil else {
            return .init(name: name, error: "Couldn't save the video")
        }
        guard let item = await ImageViewerContent.Item.video(id: id, name: name, file: file) else {
            try? FileManager.default.removeItem(at: file)
            return .init(name: name, error: "Can't play this video")
        }
        if let window, let poster = item.image { WaitingImages.storePoster(poster, item: id, workspace: window) }
        return item
    }

    /// Queue an image from `clauntty show`; paths arriving together open as one viewer
    private func handleShowImageRequest(from session: Session, path: String, inboxId: String?, pane: String?) {
        if let inboxId {
            guard inboxIdsSeen.insert(inboxId).inserted else { return }
        }
        pendingImagePaths.append(PendingImage(session: session, path: path, inboxId: inboxId, pane: pane))
        pendingImageTask?.cancel()
        pendingImageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            let batch = self.pendingImagePaths
            self.pendingImagePaths = []
            await self.showImages(batch)
        }
    }

    /// Show images left in the inbox on the session's host: sent while the app was in
    /// the background, or to a session whose connection had died
    func checkImageInbox(for session: Session) {
        Task { @MainActor [weak self, weak session] in
            guard let session else { return }
            let entries: [ImageInbox.Entry]
            do {
                entries = try await session.listImageInbox()
            } catch {
                Logger.clauntty.warning("SessionManager: image inbox check failed: \(error.localizedDescription)")
                return
            }
            guard let self, !entries.isEmpty else { return }
            Logger.clauntty.debugOnly("SessionManager: \(entries.count) image(s) in inbox for \(session.id.uuidString.prefix(8))")

            var expired: [String] = []
            for entry in entries {
                if let created = ImageInbox.createdAt(entry.id), Date().timeIntervalSince(created) > ImageInbox.maxAge {
                    expired.append(entry.id)
                } else {
                    self.handleShowImageRequest(from: session, path: entry.path, inboxId: entry.id, pane: entry.pane)
                }
            }
            await session.removeFromImageInbox(expired)
        }
    }

    /// Images that left a window's viewer go to its recent images, unless the window
    /// went too (`dropImages`)
    private func keepClosedImages(from old: [UUID: ImageViewerContent]) {
        var recent = recentImages
        var changed = false
        for (window, content) in old {
            let still = Set(windowImages[window]?.items.map(\.id) ?? [])
            let closed = content.items.filter { $0.image != nil && !still.contains($0.id) }
            guard !closed.isEmpty else { continue }
            let kept = (recent[window]?.items ?? []).filter { item in !closed.contains { $0.id == item.id } }
            recent[window] = ImageViewerContent(host: content.host, items: Array((kept + closed).suffix(Self.recentImagesKept)),
                                                source: content.source)
            changed = true
        }
        if changed { recentImages = recent }
    }

    /// The last run's images, open and closed (`WaitingImages.load`)
    func restoreImages(open: [UUID: ImageViewerContent], recent: [UUID: ImageViewerContent]) {
        restoringImages = true
        recentImages = recent
        windowImages = open
        restoringImages = false
        WaitingImages.save(open: windowImages, recent: recentImages)
    }

    /// Open a window's recent images again, the newest shown
    func reopenImages(_ window: UUID) {
        guard var recent = recentImages[window], !recent.items.isEmpty else { return }
        // The newest closed one
        recent.selection = recent.items.count - 1
        if let open = windowImages[window] {
            // Others came meanwhile: the closed ones go before them
            recent.items += open.items
        }
        // Open first, so their files are never in neither
        windowImages[window] = recent
        recentImages[window] = nil
    }

    /// A window that's gone: its images, open or closed, go with it
    func dropImages(_ window: UUID) {
        windowImages[window] = nil
        // Including those just closed: there's nothing to reopen them in
        recentImages[window] = nil
    }

    private func showImages(_ batch: [PendingImage]) async {
        var images: [ImageViewerContent.Item] = []
        // Where each image goes in agent mode: its pane's window
        var windows: [UUID?] = []
        // The pane each image came from, for the Mac's viewer to open out of
        var panes: [UUID] = []
        // Inbox entries to delete: shown, or never going to work (missing, not an image,
        // too large). A failed download stays for the next connect to retry.
        var finished: [(session: Session, id: String)] = []
        for pending in batch {
            let (session, path, inboxId) = (pending.session, pending.path, pending.inboxId)
            let window = imageWindow(pane: pending.pane, from: session)
            windows.append(window)
            panes.append(sessions.first { pending.pane != nil && $0.rtachSessionId == pending.pane }?.id ?? session.id)
            let name = (path as NSString).lastPathComponent
            var retry = false
            do {
                let video = ImageViewerContent.Item.isVideo(name)
                let data = try await session.downloadFile(path, maxBytes: video ? Self.maxVideoBytes : Self.maxImageBytes)
                if data.isEmpty {
                    images.append(.init(name: name, error: await session.emptyDownloadReason(path)))
                } else if video {
                    images.append(await videoItem(name: name, data: data, window: window))
                } else if let item = ImageViewerContent.Item.image(name: name, data: data) {
                    // Its window's viewer keeps it until it's closed, across restarts
                    if let window { WaitingImages.store(data, item: item.id, workspace: window) }
                    images.append(item)
                } else {
                    images.append(.init(name: name, error: "Not an image"))
                }
            } catch {
                images.append(.init(name: name, error: error.localizedDescription))
                retry = (error as? SessionError) != .fileTooLarge
            }
            if let inboxId {
                if retry {
                    inboxIdsSeen.remove(inboxId)
                } else {
                    finished.append((session, inboxId))
                }
            }
        }
        guard let source = batch.first?.session else { return }
        let host = source.connectionConfig.name.isEmpty ? source.connectionConfig.host : source.connectionConfig.name
        Logger.clauntty.debugOnly("SessionManager: showing \(images.count) image(s) from \(host)")
        let away = !PlatformApp.isActive

        // With their workspace: on the phone in the corner of its window, where nothing opens
        // by itself; on the Mac over the workspace when it's shown, waiting there otherwise
        if windows.allSatisfy({ $0 != nil }) {
            for window in Set(windows.compactMap { $0 }) {
                let added = zip(images, windows).filter { $0.1 == window }.map(\.0)
                let pane = zip(panes, windows).first { $0.1 == window }?.0
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    if var current = windowImages[window] {
                        current.selection = current.items.count
                        current.items += added
                        windowImages[window] = current
                    } else {
                        windowImages[window] = ImageViewerContent(host: host, items: added, source: pane)
                    }
                }
                #if os(iOS)
                if away {
                    await NotificationManager.shared.scheduleImagesReady(count: added.count, host: host, sessionId: source.id, window: window)
                }
                #endif
            }
            if !away { Haptic.imagesArrived.play() }
        } else {
            if var current = imageViewer {
                // Already viewing: add the new images (the viewer stays on its page; it opens on the first new one)
                current.selection = current.items.count
                current.items += images
                imageViewer = current
            } else {
                imageViewer = ImageViewerContent(host: host, items: images, source: source.id)
            }
            #if os(iOS)
            if away {
                await NotificationManager.shared.scheduleImagesReady(count: images.count, host: host, sessionId: source.id)
            }
            #endif
        }

        for group in Dictionary(grouping: finished, by: { ObjectIdentifier($0.session) }).values {
            guard let session = group.first?.session else { continue }
            await session.removeFromImageInbox(group.map(\.id))
        }
    }

    /// The window for an image sent from `pane`: the pane's workspace window, else the
    /// window shown. Nil with no window open.
    private func imageWindow(pane: String?, from session: Session) -> UUID? {
        if let pane {
            if let group = sessionGroups.first(where: { $0.panes.contains { $0.id == pane } }) { return group.id }
            if let shown = sessions.first(where: { $0.rtachSessionId == pane && $0.groupId == nil }) { return shown.id }
        }
        let window = activeSession ?? session
        let id = window.groupId ?? window.id
        return orderedTabs().contains { $0.id == id } ? id : nil
    }

    /// Switch to an appropriate tab after closing one
    /// Prefers previousActiveTab if valid, otherwise falls back to first available
    private func switchToTabAfterClose(closedTab: ActiveTab) {
        // Try to switch to previous tab if it exists and is not the closed tab
        if let previous = previousActiveTab, previous != closedTab {
            switch previous {
            case .terminal(let id):
                if let session = sessions.first(where: { $0.id == id }) {
                    activeTab = .terminal(session.id)
                    session.resumeOutput()
                    return
                }
            case .web(let id):
                if webTabs.contains(where: { $0.id == id }) {
                    activeTab = .web(id)
                    return
                }
            }
        }

        // Fallback: switch to first available tab
        if let firstSession = sessions.first {
            activeTab = .terminal(firstSession.id)
        } else if let firstWebTab = webTabs.first {
            activeTab = .web(firstWebTab.id)
        } else {
            activeTab = nil
        }
    }

    /// Switch to the previous tab (for "go back" gesture)
    func switchToPreviousTab() {
        guard let previous = previousActiveTab else {
            Logger.clauntty.debugOnly("SessionManager: no previous tab to switch to")
            return
        }

        // Verify the tab still exists
        switch previous {
        case .terminal(let id):
            if let session = sessions.first(where: { $0.id == id }) {
                switchTo(session)
            }
        case .web(let id):
            if let webTab = webTabs.first(where: { $0.id == id }) {
                switchTo(webTab)
            }
        }
    }

    /// Find and switch to the next terminal session that is waiting for input
    /// Returns true if a tab was found and switched to
    @discardableResult
    func switchToNextWaitingTab() -> Bool {
        // Get sessions waiting for input, excluding the current one
        let waitingSessions = sessions.filter { session in
            session.isWaitingForInput && activeTab != .terminal(session.id)
        }

        if let nextSession = waitingSessions.first {
            switchTo(nextSession)
            Logger.clauntty.debugOnly("SessionManager: switched to waiting session \(nextSession.id.uuidString.prefix(8))")
            return true
        }

        Logger.clauntty.debugOnly("SessionManager: no tabs waiting for input")
        return false
    }

    /// Get the next terminal session waiting for input without switching
    /// Used for interactive swipe preview
    func nextWaitingTab() -> ActiveTab? {
        let waitingSessions = sessions.filter { session in
            session.isWaitingForInput && activeTab != .terminal(session.id)
        }

        if let nextSession = waitingSessions.first {
            return .terminal(nextSession.id)
        }
        return nil
    }

    // MARK: - Background Port Forwarding

    /// Start forwarding a port without opening a web tab
    func startForwarding(port: RemotePort, config: SavedConnection) async throws {
        // Check if already forwarded
        if isPortForwarded(port.port, config: config) {
            Logger.clauntty.debugOnly("SessionManager: port \(port.port) already forwarded")
            return
        }

        let connection = try await pooledConnection(for: config)

        // Create forwarded port
        let forwardedPort = ForwardedPort(
            remotePort: port,
            connectionConfig: config,
            sshConnection: connection
        )

        // Start forwarding
        try await forwardedPort.startForwarding()

        forwardedPorts.append(forwardedPort)
        Logger.clauntty.debugOnly("SessionManager: started forwarding port \(port.port) -> localhost:\(forwardedPort.localPort)")
    }

    /// Stop forwarding a port
    func stopForwarding(port: RemotePort, config: SavedConnection) {
        let poolKey = connectionKey(for: config)

        // Find and remove the forwarded port
        if let index = forwardedPorts.firstIndex(where: {
            $0.remotePort.port == port.port &&
            connectionKey(for: $0.connectionConfig) == poolKey
        }) {
            let forwarded = forwardedPorts.remove(at: index)
            Task {
                await forwarded.stopForwarding()
            }
            Logger.clauntty.debugOnly("SessionManager: stopped forwarding port \(port.port)")
        }

        // Also close any web tab using this port
        if let webTab = webTabForPort(port.port, config: config) {
            closeWebTab(webTab)
        }

        closeIdleConnections()
    }

    /// Check if a port is being forwarded (either background or via web tab)
    func isPortForwarded(_ port: Int, config: SavedConnection) -> Bool {
        let poolKey = connectionKey(for: config)

        // Check background forwarded ports
        let isBackgroundForwarded = forwardedPorts.contains {
            $0.remotePort.port == port &&
            connectionKey(for: $0.connectionConfig) == poolKey
        }

        // Check web tabs (which also have port forwarding)
        let hasWebTab = webTabForPort(port, config: config) != nil

        return isBackgroundForwarded || hasWebTab
    }

    /// Get a forwarded port by port number and config
    func forwardedPort(_ port: Int, config: SavedConnection) -> ForwardedPort? {
        let poolKey = connectionKey(for: config)
        return forwardedPorts.first {
            $0.remotePort.port == port &&
            connectionKey(for: $0.connectionConfig) == poolKey
        }
    }

    // MARK: - Machines

    /// A server with open tabs or forwarded ports, shown in the tab selector's machine strip
    struct Machine: Identifiable {
        /// Connection pool key (user@host:port)
        let id: String
        let config: SavedConnection
        let isConnected: Bool
        /// Background forwards (ports without a web tab)
        let forwardedPorts: [ForwardedPort]

        var displayName: String { config.name.isEmpty ? config.host : config.name }
    }

    /// Machines in the order their first tab appears, then any that only have forwards
    func machines() -> [Machine] {
        var keys: [String] = []
        var configs: [String: SavedConnection] = [:]
        func add(_ config: SavedConnection) {
            let key = connectionKey(for: config)
            if configs[key] == nil {
                configs[key] = config
                keys.append(key)
            }
        }
        for tab in orderedTabs() {
            switch tab {
            case .terminal(let session): add(session.connectionConfig)
            case .web(let webTab): add(webTab.connectionConfig)
            }
        }
        forwardedPorts.forEach { add($0.connectionConfig) }

        return keys.compactMap { key in
            guard let config = configs[key] else { return nil }
            let hasConnectedTab = sessions.contains {
                guard connectionKey(for: $0.connectionConfig) == key else { return false }
                if case .connected = $0.state { return true }
                return false
            }
            return Machine(
                id: key,
                config: config,
                isConnected: hasConnectedTab || liveConnection(for: config) != nil,
                forwardedPorts: forwardedPorts(on: config)
            )
        }
    }

    /// Background forwards on the machine
    func forwardedPorts(on config: SavedConnection) -> [ForwardedPort] {
        let key = connectionKey(for: config)
        return forwardedPorts.filter { connectionKey(for: $0.connectionConfig) == key }
    }

    /// Web tabs on the machine (each forwards its port)
    func webTabs(on config: SavedConnection) -> [WebTab] {
        let key = connectionKey(for: config)
        return webTabs.filter { connectionKey(for: $0.connectionConfig) == key }
    }

    /// An open SSH connection to the machine, if there is one
    func sshConnection(for config: SavedConnection) -> SSHConnection? {
        liveConnection(for: config)
    }

    // MARK: - Tab Persistence

    /// Save the tabs: workspace tabs (plain tabs only exist without rtach, and don't
    /// persist) and which one is active
    func savePersistence() {
        saveGroups()
        // Where each page is, so a relaunch opens it there
        saveWebTabPersistence()
        if case .terminal(let id) = activeTab {
            UserDefaults.standard.set(id.uuidString, forKey: activeTabIdKey)
        } else {
            UserDefaults.standard.removeObject(forKey: activeTabIdKey)
        }
    }

    /// Bring back the last run's workspace tabs, disconnected (call on app launch)
    func loadPersistedTabs(connectionStore: ConnectionStore) {
        loadPersistedGroups(connectionStore: connectionStore)
        if let activeIdString = UserDefaults.standard.string(forKey: activeTabIdKey),
           let activeId = UUID(uuidString: activeIdString),
           sessions.contains(where: { $0.id == activeId }) {
            activeTab = .terminal(activeId)
        } else if let first = sessions.first {
            activeTab = .terminal(first.id)
        }
        Logger.clauntty.debugOnly("SessionManager: loaded \(sessionGroups.count) workspace tabs")
    }

    private func removePersistedTab(_ id: UUID) {
        savePersistence()
    }

    // MARK: - Web Tab Persistence

    /// Save web tabs to UserDefaults
    func saveWebTabPersistence() {
        var tabs: [PersistedWebTab] = []

        for (index, webTab) in webTabs.enumerated() {
            // Update last path before saving
            webTab.updateLastPath()

            let tab = PersistedWebTab(
                id: webTab.id,
                connectionId: webTab.connectionConfig.id,
                remotePort: webTab.remotePort.port,
                remotePortProcess: webTab.remotePort.process,
                remotePortAddress: webTab.remotePort.address,
                createdAt: webTab.createdAt,
                lastActiveAt: Date(),
                cachedPageTitle: webTab.pageTitle,
                lastPath: webTab.lastPath,
                orderIndex: index,
                workspaceId: webTab.workspaceId
            )
            tabs.append(tab)
        }

        do {
            let data = try JSONEncoder().encode(tabs)
            UserDefaults.standard.set(data, forKey: persistedWebTabsKey)
            Logger.clauntty.debugOnly("SessionManager: persisted \(tabs.count) web tabs")
        } catch {
            Logger.clauntty.error("SessionManager: failed to persist web tabs: \(error.localizedDescription)")
        }
    }

    /// Load persisted web tabs (call on app launch)
    /// Creates WebTab objects in closed state - they reconnect on demand
    func loadPersistedWebTabs(connectionStore: ConnectionStore) {
        guard let data = UserDefaults.standard.data(forKey: persistedWebTabsKey) else {
            Logger.clauntty.debugOnly("SessionManager: no persisted web tabs found")
            return
        }

        do {
            var persistedWebTabs = try JSONDecoder().decode([PersistedWebTab].self, from: data)

            // Sort by order index to preserve tab order
            persistedWebTabs.sort { $0.orderIndex < $1.orderIndex }

            // Create WebTab objects in closed state
            for persisted in persistedWebTabs {
                guard let config = connectionStore.connections.first(where: { $0.id == persisted.connectionId }) else {
                    Logger.clauntty.warning("SessionManager: connection not found for persisted web tab \(persisted.id.uuidString.prefix(8))")
                    continue
                }

                // Reconstruct RemotePort
                let remotePort = RemotePort(
                    id: persisted.remotePort,
                    port: persisted.remotePort,
                    process: persisted.remotePortProcess,
                    address: persisted.remotePortAddress
                )

                // Create WebTab from persisted state
                let webTab = WebTab(
                    id: persisted.id,
                    remotePort: remotePort,
                    connectionConfig: config,
                    createdAt: persisted.createdAt,
                    lastPath: persisted.lastPath,
                    cachedPageTitle: persisted.cachedPageTitle,
                    workspaceId: persisted.workspaceId
                )

                self.webTabs.append(webTab)
            }

            Logger.clauntty.debugOnly("SessionManager: loaded \(self.webTabs.count) persisted web tabs")
        } catch {
            Logger.clauntty.error("SessionManager: failed to load persisted web tabs: \(error.localizedDescription)")
        }
    }

    // MARK: - Session Sync with Server

    /// Bring a host's tabs in line with it: its workspaces become tabs, and sessions in
    /// no workspace (from an older app, or started by hand) become one-pane workspaces
    func syncSessionsWithServer(config: SavedConnection, deployer: RtachDeployer) async {
        await refreshWorkspaces(for: config)
        do {
            // Every host's panes: another saved connection to this machine may know the
            // workspace already (pane ids are unique)
            let paneIds = Set(workspacePaneIds.values.joined())
            let loose = try await deployer.listSessions().map(\.id).filter { !paneIds.contains($0) }
            await adoptSessions(loose, on: config)
        } catch {
            Logger.clauntty.error("SessionManager: failed to sync sessions with server: \(error.localizedDescription)")
        }
    }
}

// MARK: - ForwardedPort

/// A port being forwarded in the background (without a web tab)
@MainActor
class ForwardedPort: Identifiable, ObservableObject {
    let id: UUID
    let remotePort: RemotePort
    @Published var localPort: Int
    let connectionConfig: SavedConnection

    private var portForwarder: PortForwardingManager?
    weak var sshConnection: SSHConnection?

    init(remotePort: RemotePort, connectionConfig: SavedConnection, sshConnection: SSHConnection) {
        self.id = UUID()
        self.remotePort = remotePort
        self.localPort = remotePort.port
        self.connectionConfig = connectionConfig
        self.sshConnection = sshConnection
    }

    /// Start port forwarding
    func startForwarding() async throws {
        // This Mac's ports are already here
        if connectionConfig.isLocal { return }
        guard let connection = sshConnection,
              let channel = connection.nioChannel else {
            throw ForwardedPortError.noConnection
        }
        let eventLoop = connection.nioEventLoopGroup

        Logger.clauntty.debugOnly("ForwardedPort: starting forwarding for port \(self.remotePort.port)")

        let forwarder = PortForwardingManager(
            localPort: remotePort.port,
            remoteHost: "127.0.0.1",
            remotePort: remotePort.port,
            eventLoopGroup: eventLoop,
            sshChannel: channel
        )

        let actualPort = try await forwarder.start()
        self.localPort = actualPort
        self.portForwarder = forwarder

        Logger.clauntty.debugOnly("ForwardedPort: forwarding started on localhost:\(actualPort)")
    }

    /// Stop port forwarding
    func stopForwarding() async {
        if let forwarder = portForwarder {
            try? await forwarder.stop()
            portForwarder = nil
            Logger.clauntty.debugOnly("ForwardedPort: stopped forwarding for port \(self.remotePort.port)")
        }
    }
}

enum ForwardedPortError: Error, LocalizedError {
    case noConnection

    var errorDescription: String? {
        switch self {
        case .noConnection:
            return "SSH connection not available"
        }
    }
}
