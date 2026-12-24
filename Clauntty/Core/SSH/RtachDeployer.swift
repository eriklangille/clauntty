import Foundation
import os.log

/// Metadata stored for each session in ~/.clauntty/sessions.json
struct SessionMetadata: Codable {
    var name: String
    var created: Date
    var lastAccessed: Date?
}

/// Information about an existing rtach session on a remote server
struct RtachSession: Identifiable {
    let id: String          // Session ID (filename)
    var name: String        // Display name (from metadata or generated)
    var title: String?      // Terminal title from OSC escape sequences (from .title file)
    let lastActive: Date    // Last modification time
    let socketPath: String  // Full path to socket
    let created: Date?      // Creation time from metadata

    /// Display name for UI - prefer OSC title, fall back to verb-noun name
    var displayName: String {
        if let title = title, !title.isEmpty {
            return title
        }
        return name
    }

    /// Human-readable description of last activity
    var lastActiveDescription: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: lastActive, relativeTo: Date())
    }
}

/// Handles deploying rtach to remote servers for session persistence
///
/// Versioned binary deployment: rtach is deployed to ~/.clauntty/bin/rtach-{version}
/// This allows updates without "Text file busy" errors - new sessions use the new binary
/// while old sessions continue with the old one.
class RtachDeployer {
    let connection: SSHConnection

    /// Remote path where rtach is installed (versioned to allow updates without killing sessions)
    static var remoteBinPath: String { "~/.clauntty/bin/rtach-\(expectedVersion)" }

    /// Points `rtach` (and through it `clauntty`) at the newest version on the host, run in
    /// ~/.clauntty/bin. Never this app's version when it's older: two apps on different
    /// versions would move it back and forth, and the cleanup deleted what an older one left
    /// it on (`clauntty: command not found`).
    static let linkNewest = """
        newest=$(ls -1 rtach-[0-9]* 2>/dev/null | sed "s/^rtach-//" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)
        [ -n "$newest" ] && ln -sfn "rtach-$newest" rtach
        """

    /// Whether version `a` ("2.36.0") is newer than `b`
    static func isNewer(_ a: String, than b: String) -> Bool {
        let parts = { (v: String) in v.split(separator: ".").map { Int($0) ?? 0 } }
        return parts(b).lexicographicallyPrecedes(parts(a))
    }

    static let remoteSessionsPath = "~/.clauntty/sessions"
    static let remoteMetadataPath = "~/.clauntty/sessions.json"
    static let claudeSettingsPath = "~/.claude/settings.json"

    /// spawnd: rtach's LaunchAgent on macOS hosts that starts sessions in the desktop
    /// session. Sessions started over SSH are in the Background session, where the login
    /// keychain isn't available, so code signing fails in them.
    static let spawndPlistPath = "~/Library/LaunchAgents/com.clauntty.rtach-spawnd.plist"
    static let spawndProgramPath = "~/.clauntty/bin/rtach-spawnd"

    /// On macOS hosts, whether spawnd is installed (checked by `ensureDeployed`). nil on
    /// other hosts.
    private(set) var spawndInstalled: Bool?
    /// The Mac's own name (`uname -n`). Saved connections can reach one Mac by different
    /// names; this tells them apart.
    private(set) var spawndHostName: String?

    /// Expected rtach version - must match rtach's version constant
    /// Increment this when rtach is updated to force redeployment
    /// 1.4.0 - Added shell integration (env var only)
    /// 1.4.1 - Fixed SIGWINCH handling to check on every loop iteration
    /// 1.5.0 - Limit initial scrollback to 16KB for faster reconnects
    /// 1.6.0 - Add request_scrollback for on-demand old scrollback loading
    /// 1.6.1 - Fix ResponseHeader padding (use packed struct for exact 5-byte header)
    /// 1.7.0 - Add client_id to attach packet to prevent duplicate connections from same device
    /// 1.8.0 - Skip scrollback on attach when in alternate screen mode (fixes TUI app corruption)
    /// 1.8.1 - Remove OSC 133 from shell integration (caused resize bugs in Ghostty)
    /// 1.8.2 - Track and restore cursor visibility state on reconnect (fixes dual cursor in Claude Code)
    /// 1.8.3 - Performance: ReleaseFast, writev for scrollback, debug logs in hot paths
    /// 1.8.4 - Explicit SIGWINCH to process group on window size change (fixes TUI redraw)
    /// 1.9.0 - Command pipe: scripts write to $RTACH_CMD_FD to send commands to Clauntty
    /// 2.0.0 - Framed protocol: ALL data from rtach is now framed [type][len][payload]
    ///         Adds handshake on attach with magic "RTCH" and protocol version.
    ///         Fixes race conditions where terminal data was misinterpreted as protocol headers.
    /// 2.0.1 - Send alternate screen escape sequence on reconnect (fixes "@" artifact in Claude Code)
    /// 2.1.0 - Pause/resume/idle: Battery optimization for inactive tabs.
    ///         New messages: pause(8), resume(9) from client; idle(4) from server.
    ///         Paused clients don't receive streaming data; buffered output flushed on resume.
    ///         Idle notification sent after 2s of no PTY output (enables background notifications).
    /// 2.1.1 - Debug logging to /tmp/rtach-debug.log
    /// 2.1.2 - More detailed packet reception and idle timer logging with timestamps
    /// 2.1.3 - Add PID to log prefix for multi-session debugging
    /// 2.1.4 - Fix: client.zig now forwards pause/resume packets to master
    /// 2.2.0 - Phase 2 network optimization complete: pause/resume/idle working
    /// 2.3.0 - OSC 0/1/2 title parsing: saves terminal title to .title file for session picker
    /// 2.4.0 - Shell integration: bash/zsh/fish set title to current directory and running command
    /// 2.5.0 - FIFO command pipe: use RTACH_CMD_PIPE instead of RTACH_CMD_FD (fixes Claude Code subprocess issue)
    ///         Versioned binary path: allows updates without killing existing sessions
    /// 2.5.1 - Fix: client.zig stdin buffer 256→4096 bytes + partial packet buffering (fixes multiline paste)
    /// 2.5.2 - Fix: writeTitleToFile uses cwd-relative file ops (fixes panic with relative socket path)
    /// 2.5.3 - Per-session log files ({socket}.log), ReleaseFast default build
    /// 2.6.0 - Compression: terminal_data payloads are zlib-compressed when beneficial (30-60% bandwidth savings)
    /// 2.6.1 - Fix: client.zig forwards iOS upgrade packet to master for compression handshake
    /// 2.6.2 - Diagnostics: signal handlers, heartbeat logging, allocation failure logging
    /// 2.6.3 - Fix: Always send SIGWINCH on resume (fixes frozen Claude Code after tab switch)
    /// 2.6.4 - Fix: Resume uses monotonic counter to flush buffered output correctly
    /// 2.6.5 - Fix: Proxy client waits for iOS upgrade before upgrading master
    /// 2.6.6 - Fix: Explicit proxy mode flag (avoid TTY detection mismatch)
    /// 2.7.0 - Interactive session picker: run 'rtach' with no args to select a session
    /// 2.7.1 - Set BROWSER env var to open-browser for CLI tools (gh, python, etc.)
    /// 2.7.2 - Active client claims for window size + command routing
    /// 2.7.3 - CLI handshake detection matches Swift (no leaked headers)
    /// 2.7.4 - Fix: complete partial socket writes; chunk large resume flushes (garbled screen)
    /// 2.7.5 - Fix: proxy forwards redraw and scrollback requests (were silently dropped)
    /// 2.7.6 - Fix: strip terminal queries from replayed output (stale replies typed into programs)
    /// 2.8.0 - request_history: history paged backwards by stream position, line-aligned, without alternate-screen output
    /// 2.8.2 - Fix: restore mouse/bracketed-paste/focus/cursor-key modes on attach (TUI stopped taking clicks after reconnect)
    /// 2.9.0 - `clauntty` command (open/forward/tab/show/status) reaching the active session from any shell; exits on SIGTERM
    static let expectedVersion = "2.46.1"

    /// Unique client ID for this app instance (prevents duplicate connections from same device)
    /// Generated once and stored in UserDefaults - no device info leaves the app
    static var clientId: String {
        let key = "rtach_client_id"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let newId = UUID().uuidString
        UserDefaults.standard.set(newId, forKey: key)
        return newId
    }

    init(connection: SSHConnection) {
        self.connection = connection
    }

    /// Deploy rtach to the remote server if not already present
    /// Returns the command to wrap the shell with rtach
    func deployIfNeeded(sessionId: String = "default") async throws -> String {
        Logger.clauntty.debugOnly("Checking rtach deployment status...")

        // 1. Check remote architecture
        let arch = try await getRemoteArch()
        Logger.clauntty.debugOnly("Remote architecture: \(arch)")

        // 2. Check if rtach exists and is executable
        let exists = try await rtachExists()

        if !exists {
            Logger.clauntty.debugOnly("rtach not found, deploying...")
            try await deploy(arch: arch)
        } else {
            Logger.clauntty.debugOnly("rtach already deployed")
        }

        // 3. Ensure sessions directory exists
        _ = try await connection.executeCommand("mkdir -p \(Self.remoteSessionsPath)")

        // 4. Return the wrapped shell command with client ID
        let sessionPath = "\(Self.remoteSessionsPath)/\(sessionId)"
        return "\(Self.remoteBinPath) --proxy -A -C \(Self.clientId) \(sessionPath) $SHELL"
    }

    /// Get the shell command for rtach (assumes already deployed). `create`: start the
    /// session if it isn't running (-A); otherwise only attach (-a), which exits
    /// `noSessionExit` if it's gone. A workspace pane's session is started by `rtach ws`,
    /// so its tab only attaches: re-creating it would bring back a pane that was closed.
    func shellCommand(sessionId: String = "default", create: Bool = true) -> String {
        let sessionPath = "\(Self.remoteSessionsPath)/\(sessionId)"
        // --ready: the master says when the screen is ready to show (2.30.0; the proxy is
        // always this version, the master may be older and then just doesn't).
        // --background: attaching doesn't take the size from a device using the pane
        // (2.32.0); a claim or typing does
        return "\(Self.remoteBinPath) --proxy --ready --background \(create ? "-A" : "-a") -C \(Self.clientId) \(sessionPath) $SHELL"
    }

    /// rtach -a's exit status when the session doesn't exist (2.19.1+)
    static let noSessionExit = 3

    /// List existing rtach sessions on the remote server
    /// Returns sessions sorted by last active time (most recent first)
    func listSessions() async throws -> [RtachSession] {
        // Use stat to get modification times (epoch format for easy parsing)
        // Format: filename epoch_time
        // `stat -c` is GNU (Linux); macOS/BSD stat needs `-f '%N %m'`. Without the fallback a
        // macOS host lists nothing, and every session on it gets marked remotely deleted.
        let output = try await connection.executeCommand(
            "for f in \(Self.remoteSessionsPath)/*; do " +
            "[ -S \"$f\" ] && { stat -c '%n %Y' \"$f\" 2>/dev/null || stat -f '%N %m' \"$f\" 2>/dev/null; }; " +
            "done || true"
        )

        // Load existing metadata
        var metadata = try await loadSessionMetadata()
        var metadataChanged = false

        // Collect session IDs first
        var sessionIds: [String] = []
        var sessionData: [(id: String, fullPath: String, epochTime: Double)] = []

        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 2,
                  let epochTime = Double(parts[parts.count - 1]) else {
                continue
            }

            let fullPath = String(parts[0..<(parts.count - 1)].joined(separator: " "))
            let sessionId = (fullPath as NSString).lastPathComponent
            sessionIds.append(sessionId)
            sessionData.append((id: sessionId, fullPath: fullPath, epochTime: epochTime))
        }

        // Read all .title files in one command (more efficient than per-session)
        // Output format: sessionId<TAB>title (one per line)
        var titles: [String: String] = [:]
        if !sessionIds.isEmpty {
            let titleOutput = try await connection.executeCommand(
                "for f in \(Self.remoteSessionsPath)/*.title; do " +
                "[ -f \"$f\" ] && echo -e \"$(basename \"$f\" .title)\\t$(cat \"$f\")\"; " +
                "done 2>/dev/null || true"
            )
            for line in titleOutput.split(separator: "\n") {
                let parts = line.split(separator: "\t", maxSplits: 1)
                if parts.count == 2 {
                    let sessionId = String(parts[0])
                    let title = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty {
                        titles[sessionId] = title
                    }
                }
            }
        }

        var sessions: [RtachSession] = []

        for data in sessionData {
            // Get or create metadata for this session
            let sessionMeta: SessionMetadata
            if let existing = metadata[data.id] {
                sessionMeta = existing
            } else {
                // Generate new name for sessions without metadata
                sessionMeta = SessionMetadata(
                    name: SessionNameGenerator.generate(),
                    created: Date(timeIntervalSince1970: data.epochTime),
                    lastAccessed: nil
                )
                metadata[data.id] = sessionMeta
                metadataChanged = true
            }

            // Use lastAccessed from metadata if available, otherwise fall back to file mtime
            let lastActiveDate = sessionMeta.lastAccessed ?? Date(timeIntervalSince1970: data.epochTime)

            let session = RtachSession(
                id: data.id,
                name: sessionMeta.name,
                title: titles[data.id],
                lastActive: lastActiveDate,
                socketPath: data.fullPath,
                created: sessionMeta.created
            )
            sessions.append(session)
        }

        // Save metadata if we generated new names
        if metadataChanged {
            try await saveSessionMetadata(metadata)
        }

        // Sort by most recent first
        sessions.sort { $0.lastActive > $1.lastActive }

        Logger.clauntty.debugOnly("Found \(sessions.count) existing rtach sessions")
        return sessions
    }

    /// Check if rtach is available (deployed) on the remote server
    func isDeployed() async throws -> Bool {
        return try await rtachExists()
    }

    /// Deploy rtach if needed (without creating a session), and the rest that goes with
    /// it (helper scripts, the Claude hook, upgrading old sessions, cleanup, spawnd)
    func ensureDeployed() async throws {
        try await ensureBinary()
        await finishDeploy()
    }

    /// This version's binary on the host, deployed if it isn't there: what a pane needs
    /// before it can attach. One command when it's there already (the sessions folder
    /// too). True if it deployed it.
    @discardableResult
    func ensureBinary() async throws -> Bool {
        let output = try await connection.executeCommand(
            "mkdir -p \(Self.remoteSessionsPath) && { \(Self.remoteBinPath) --version 2>/dev/null || echo missing; }"
        )
        let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard version != Self.expectedVersion else {
            Logger.clauntty.debugOnly("RtachDeployer: rtach \(version) is up to date")
            return false
        }
        Logger.clauntty.debugOnly("RtachDeployer: remote rtach is \(version), deploying \(Self.expectedVersion)")
        let arch = try await getRemoteArch()
        try await deploy(arch: arch)
        return true
    }

    /// The rest of the deploy, which panes don't wait for
    func finishDeploy() async {
        do {
            try await deployHelperScripts()
            try await deployClaudeHook()
            await deployAntigravityHooks()
        } catch {
            Logger.clauntty.warning("RtachDeployer: helper scripts or hook failed: \(error.localizedDescription)")
        }
        await deployCodexHooks()
        // Running sessions move to this rtach without ending (first, so the binaries
        // they leave are cleaned up below)
        await upgradeSessions()
        await cleanupOldBinaries()
        await cleanupDrops()
        await checkSpawnd()
        await updatePushFile()
    }

    /// Ask the host's sessions on an older rtach to replace it with this one, keeping
    /// their shells and scrollback (rtach's upgrade.zig; masters from 2.19.0 can). Their
    /// clients, ours included, are dropped and reconnect. Does nothing when all are
    /// current.
    func upgradeSessions() async {
        // Once per host per launch: each window's connection deploys, all at once
        let host = "\(connection.username)@\(connection.host):\(connection.port)"
        let first = Self.upgradeLock.withLock { Self.upgradedHosts.insert(host).inserted }
        guard first else { return }
        do {
            // And clear what crashed sessions left (their logs stay a week)
            let bin = Self.remoteBinPath
            let output = try await connection.executeCommand("\(bin) upgrade --json 2>/dev/null; \(bin) sweep --json 2>/dev/null")
            Logger.clauntty.debugOnly("rtach upgrade and sweep on \(self.connection.host): \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
        } catch {
            Logger.clauntty.warning("rtach upgrade on \(self.connection.host) failed: \(error.localizedDescription)")
        }
    }

    private static let upgradeLock = NSLock()
    nonisolated(unsafe) private static var upgradedHosts = Set<String>()

    /// This phone's line in the host's push file (PushNotifications), or none when
    /// notifications are off
    func updatePushFile() async {
        // Push notifications are iOS-only for now.
        #if os(iOS)
        guard let command = await PushNotifications.shared.hostCommand() else { return }
        do {
            _ = try await connection.executeCommand(command)
        } catch {
            Logger.clauntty.warning("Push: couldn't update \(self.connection.host)'s push file: \(error.localizedDescription)")
        }
        #endif
    }

    /// On macOS hosts, check whether spawnd is installed. spawnd runs its own copy of
    /// rtach; when that differs from the deployed one, `spawnd install` replaces it.
    private func checkSpawnd() async {
        guard let platform = try? await connection.getRemotePlatform(), platform.os == "darwin" else {
            spawndInstalled = nil
            return
        }
        let output = (try? await connection.executeCommand(
            "if [ -f \(Self.spawndPlistPath) ]; then " +
            "cmp -s \(Self.remoteBinPath) \(Self.spawndProgramPath) || \(Self.remoteBinPath) spawnd install >/dev/null 2>&1; " +
            "echo installed; else echo missing; fi; uname -n"
        )) ?? ""
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        spawndInstalled = lines.first == "installed"
        spawndHostName = lines.count > 1 && !lines[1].isEmpty ? lines[1] : nil
        Logger.clauntty.debugOnly("RtachDeployer: spawnd \(spawndInstalled == true ? "installed" : "not installed")")
    }

    /// Install spawnd (macOS hosts). Returns rtach's message.
    func installSpawnd() async throws -> String {
        let output = try await connection.executeCommand("\(Self.remoteBinPath) spawnd install 2>&1")
        // "spawnd is installed and loaded", or "spawnd is installed, but launchd didn't load it"
        spawndInstalled = output.contains("spawnd is installed")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Workspaces

    /// The workspaces on the host (`rtach ws list --json`) and the host's own name
    /// (`uname -n`), which tells apart saved connections that reach one machine
    func listWorkspaces() async throws -> (hostName: String?, workspaces: [RemoteWorkspace]) {
        let output = try await connection.executeCommand("uname -n; \(Self.remoteBinPath) ws list --json")
        let lines = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let hostName = lines.first.map { $0.trimmingCharacters(in: .whitespaces) }
        let json = lines.count > 1 ? String(lines[1]) : ""
        let list = try JSONDecoder().decode(RemoteWorkspaceList.self, from: Data(json.utf8))
        return (hostName?.isEmpty == false ? hostName : nil, list.workspaces)
    }

    /// Run `rtach ws <args>` and decode the JSON it prints. Errors carry rtach's message.
    func workspaceCommand<T: Decodable>(_ args: [String], in directory: String? = nil, as type: T.Type) async throws -> T {
        let quoted = args.map(Self.shellQuote).joined(separator: " ")
        let cd = directory.map { "cd \(Self.shellPath($0)) && " } ?? ""
        let output = try await connection.executeCommand("\(cd)\(Self.remoteBinPath) ws \(quoted) 2>&1")
        do {
            return try JSONDecoder().decode(T.self, from: Data(output.utf8))
        } catch {
            let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw RtachDeployError.commandFailed(message.isEmpty ? "rtach ws \(args.first ?? "") failed" : message)
        }
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quoted, except a leading ~ so the shell expands it
    static func shellPath(_ path: String) -> String {
        if path == "~" { return "~" }
        if path.hasPrefix("~/") { return "~/" + shellQuote(String(path.dropFirst(2))) }
        return shellQuote(path)
    }

    /// Files dropped on a pane a week ago or more (`Session.placeFiles`): a folder per
    /// drop, dated by when it was made
    /// Also copies `clauntty show` sent (rtach 2.44+, `~/.clauntty/shown/<id>/`) that are
    /// past the inbox's 6h: the app deletes a copy once it shows it, and `show` prunes
    /// old ones, but a host where `show` doesn't run again would keep the rest
    private func cleanupDrops() async {
        _ = try? await connection.executeCommand(
            "find ~/\(Session.dropsPath) -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + 2>/dev/null; "
                + "find ~/.clauntty/shown -mindepth 1 -maxdepth 1 -type d -mmin +\(Int(ImageInbox.maxAge / 60)) -exec rm -rf {} + 2>/dev/null; true"
        )
    }

    /// Clean up old rtach binaries that are no longer in use
    /// Keeps: current version + any versions with running processes
    private func cleanupOldBinaries() async {
        do {
            let platform = try await connection.getRemotePlatform()

            // Build cleanup command based on OS
            // Linux: use /proc/{pid}/exe symlink
            // macOS: use lsof to find binary paths
            let findInUseCmd: String
            if platform.os == "linux" {
                findInUseCmd = "for pid in $(pgrep -f rtach 2>/dev/null); do readlink /proc/$pid/exe 2>/dev/null; done | sort -u"
            } else {
                // macOS/Darwin - use lsof
                findInUseCmd = "lsof -c rtach 2>/dev/null | awk '/rtach-[0-9]/ {print $9}' | sort -u"
            }

            // Get list of binaries currently in use
            let inUseOutput = try await connection.executeCommand(findInUseCmd)
            let inUseBinaries = Set(inUseOutput.split(separator: "\n").map { String($0) })

            // Get all versioned rtach binaries in ~/.clauntty/bin/ (not rtach-spawnd)
            let listCmd = "ls -1 ~/.clauntty/bin/rtach-[0-9]* 2>/dev/null || true"
            let allOutput = try await connection.executeCommand(listCmd)
            let allBinaries = allOutput.split(separator: "\n").map { String($0) }

            var deleted = 0
            for binary in allBinaries {
                let binaryPath = binary.trimmingCharacters(in: .whitespacesAndNewlines)

                // Keep this version, and newer ones: another device's app put those there
                let version = binaryPath.components(separatedBy: "rtach-").last ?? ""
                if version == Self.expectedVersion || Self.isNewer(version, than: Self.expectedVersion) {
                    continue
                }

                // Skip if in use
                if inUseBinaries.contains(binaryPath) {
                    Logger.clauntty.debugOnly("Keeping \(binaryPath) (in use)")
                    continue
                }

                // Delete unused binary
                _ = try await connection.executeCommand("rm -f '\(binaryPath)'")
                deleted += 1
                Logger.clauntty.debugOnly("Deleted old binary: \(binaryPath)")
            }

            if deleted > 0 {
                Logger.clauntty.info("Cleaned up \(deleted) old rtach binaries")
            }
        } catch {
            // Non-fatal - don't break deployment if cleanup fails
            Logger.clauntty.warning("Failed to cleanup old binaries: \(error)")
        }
    }

    // MARK: - Helper Scripts

    /// Point `rtach` at the newest version on the host (`linkNewest`, on every launch, not
    /// just after an upload), and link the `clauntty` command and the older helper names to
    /// it, which runs as the command when invoked by those names (rtach 2.9.0+). Also links
    /// `clauntty` into ~/.local/bin when that directory exists, so shells rtach didn't start
    /// (Herdr, tmux, plain ssh) find it; an existing file there that isn't our link is left alone.
    private func deployHelperScripts() async throws {
        let script = """
            cd ~/.clauntty/bin || exit 1
            \(Self.linkNewest)
            for name in clauntty open-browser forward-port open-tab; do ln -sfn rtach "$name"; done
            if [ -d ~/.local/bin ]; then
              link=~/.local/bin/clauntty
              if [ ! -e "$link" ] && [ ! -L "$link" ]; then
                ln -s ~/.clauntty/bin/clauntty "$link"
              elif [ -L "$link" ]; then
                case "$(readlink "$link")" in */.clauntty/bin/*) ln -sfn ~/.clauntty/bin/clauntty "$link";; esac
              fi
            fi
            """
        // sh, not the login shell (which may be fish); the script has no single quotes
        _ = try await connection.executeCommand("sh -c '\(script)'")
        try await connection.executeWithStdin(
            "cat > ~/.clauntty/bin/clauntty-chat.tmp && chmod +x ~/.clauntty/bin/clauntty-chat.tmp && mv -f ~/.clauntty/bin/clauntty-chat.tmp ~/.clauntty/bin/clauntty-chat",
            stdinData: Data(Self.chatLauncher.utf8))
        Logger.clauntty.debugOnly("Helper commands linked (clauntty, open-browser, forward-port, open-tab)")
    }

    /// `clauntty-chat`: a pane running Claude headless for the chat view (ChatSession)
    static let chatLauncher = #"""
#!/bin/sh
# clauntty-chat [--mode MODE] [--session-id ID | --resume ID]: a Claude pane in chat mode. Claude runs
# headless, speaking JSON lines through the pane, and Clauntty draws the conversation.
# The terminal is raw: no echo, and no line length limit on what the app sends. A line
# {"type":"clauntty_end"} from the app ends it (Claude finishes on the end of its input),
# back at the shell, where `claude --resume ID` carries on in the terminal.
# Images: the app uploads each to /tmp and sends "clauntty-file:/tmp/clauntty-paste-ID.png"
# as its data, which goes to Claude as the file's base64 (version 2). Claude's echo of a
# message (--replay-user-messages) comes back without image data: every device would get
# it through the pane, and rtach would keep it.
# --mode: the permission mode, asked of Claude before anything else it reads. A mode Claude
# refuses (auto, where the account lacks it) leaves the chat as it was; Claude's own
# --permission-mode might stop it starting.
mode=
if [ "$1" = "--mode" ]; then mode=$2; shift 2; fi
claude=$(command -v claude || echo ~/.local/bin/claude)
old=$(stty -g 2>/dev/null)
stty raw -echo 2>/dev/null
printf '\033]777;clauntty-chat\007{"type":"clauntty_chat","version":3,"args":"%s"}\n' "$*"
{
[ -n "$mode" ] && printf '{"type":"control_request","request_id":"mode-start","request":{"subtype":"set_permission_mode","mode":"%s"}}\n' "$mode"
# Only JSON goes to Claude: a line that is not (keys that reached the terminal) made Claude
# quit ("Error parsing streaming input line"). Text before a message on its line is dropped.
awk '
{ sub(/\r$/, "") }
$0 == "{\"type\":\"clauntty_end\"}" { exit }
{ i = index($0, "{"); if (i == 0) next; $0 = substr($0, i) }
{
  line = $0; out = ""
  while (match(line, /"clauntty-file:\/tmp\/clauntty-paste-[A-Za-z0-9]+\.(png|jpg)"/)) {
    path = substr(line, RSTART + 15, RLENGTH - 16); data = ""; cmd = "base64 < " path
    while ((cmd | getline part) > 0) data = data part
    close(cmd)
    out = out substr(line, 1, RSTART - 1) "\"" data "\""
    line = substr(line, RSTART + RLENGTH)
  }
  print out line; fflush()
}'
} |
  "$claude" -p --input-format stream-json --output-format stream-json --verbose \
    --include-partial-messages --replay-user-messages --permission-prompt-tool stdio "$@" |
  awk '/^\{"type":"user"/ && /"type":"image"/ { gsub(/"data":"[A-Za-z0-9+\/=]+"/, "\"data\":\"\"") } { print; fflush() }'
[ -n "$old" ] && stty "$old"
printf '\n{"type":"clauntty_chat_ended"}\n'
# The chat's JSON was never for reading: the terminal starts clean (screen and scrollback)
printf '\033[H\033[2J\033[3J'
"""#

    // MARK: - Claude Code Settings

    /// Deploy Claude Code settings (permissions for helper scripts)
    private func deployClaudeHook() async throws {
        // Read existing settings
        let output = try await connection.executeCommand(
            "cat \(Self.claudeSettingsPath) 2>/dev/null || echo '{}'"
        )

        let jsonString = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonString.data(using: .utf8),
              var settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Invalid JSON or empty, create fresh settings
            try await writeClaudeSettings([:])
            return
        }

        var needsUpdate = false

        // Add permissions for helper scripts (use full path to avoid PATH issues)
        var permissions = settings["permissions"] as? [String: Any] ?? [:]
        var allow = permissions["allow"] as? [String] ?? []
        let requiredPerms = [
            "Bash(~/.clauntty/bin/forward-port:*)",
            "Bash(~/.clauntty/bin/open-tab:*)",
            "Bash(~/.clauntty/bin/open-browser:*)",
            "Bash(~/.clauntty/bin/clauntty:*)",
            "Bash(clauntty:*)"
        ]
        for perm in requiredPerms {
            if !allow.contains(perm) {
                allow.append(perm)
                needsUpdate = true
            }
        }
        permissions["allow"] = allow
        settings["permissions"] = permissions

        // Agent state for the app's pane glyphs and notifications (rtach pane_state.zig).
        // Our entries are the ones running `clauntty agent-state`; others stay as they are.
        // By full path: another clauntty can come first on PATH. Outside an rtach session
        // the command does nothing.
        let marker = "clauntty agent-state"
        let ours: [(event: String, matcher: String?, state: String)] = [
            ("UserPromptSubmit", nil, "working"),
            ("PreToolUse", "*", "working"),
            ("PostToolUse", "*", "working"),
            ("Notification", nil, "blocked"),
            ("Stop", nil, "done"),
            ("SessionStart", nil, "idle"),
            ("SessionEnd", nil, "end"),
        ]
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        let before = (try? JSONSerialization.data(withJSONObject: hooks, options: .sortedKeys)) ?? Data()
        for entry in ours {
            var groups = (hooks[entry.event] as? [[String: Any]] ?? []).filter { group in
                let commands = (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
                return !commands.contains { $0.contains(marker) }
            }
            var group: [String: Any] = [
                "hooks": [["type": "command", "command": "~/.clauntty/bin/\(marker) \(entry.state)"]],
            ]
            if let matcher = entry.matcher { group["matcher"] = matcher }
            groups.append(group)
            hooks[entry.event] = groups
        }
        let after = (try? JSONSerialization.data(withJSONObject: hooks, options: .sortedKeys)) ?? Data()
        if before != after {
            settings["hooks"] = hooks
            needsUpdate = true
        }

        if needsUpdate {
            try await writeClaudeSettings(settings)
            Logger.clauntty.debugOnly("Claude Code settings deployed (permissions, agent-state hooks)")
        } else {
            Logger.clauntty.debugOnly("Claude Code settings already configured")
        }
    }

    // MARK: - Codex

    // Codex asks the user to trust these commands in /hooks. Leave its trust store
    // and config.toml (including any existing notify command) alone.
    static func addingCodexHooks(to settings: [String: Any]) -> [String: Any]? {
        let command = "~/.clauntty/bin/clauntty agent-state --agent codex"
        // Not PermissionRequest (removed where an older app added it): it also runs for
        // requests Codex's automatic review approves. rtach reads the title instead.
        let events: [String: String?] = [
            "SessionStart": "idle", "UserPromptSubmit": "working",
            "PreToolUse": "working", "PermissionRequest": nil,
            "PostToolUse": "unblock", "Stop": "done",
            "Interrupt": "idle", "SessionEnd": "end",
        ]
        guard var hooks = (settings["hooks"] ?? [:]) as? [String: Any] else { return nil }
        for (event, state) in events {
            guard var groups = (hooks[event] ?? []) as? [[String: Any]] else { return nil }
            // Keep other integrations, including commands sharing a matcher group.
            for index in groups.indices.reversed() {
                guard let handlers = groups[index]["hooks"] as? [[String: Any]] else { return nil }
                let kept = handlers.filter { !(($0["command"] as? String)?.hasPrefix(command + " ") ?? false) }
                if kept.count == handlers.count { continue }
                if kept.isEmpty { groups.remove(at: index) }
                else { groups[index]["hooks"] = kept }
            }
            if let state { groups.append(["hooks": [["type": "command", "command": "\(command) \(state)"]]]) }
            hooks[event] = groups.isEmpty ? nil : groups
        }
        var result = settings
        result["hooks"] = hooks
        return result
    }

    private func deployCodexHooks() async {
        let path = "~/.codex/hooks.json"
        do {
            // Don't replace a symlink managed by a dotfiles tool or an unreadable file.
            let data = try await connection.executeCommandData("""
                if [ -d ~/.codex ] && [ ! -L \(path) ]; then
                    if [ ! -e \(path) ]; then echo '{}'
                    elif [ -f \(path) ]; then cat \(path)
                    fi
                fi
                """)
            guard !data.isEmpty,
                  let settings = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let updated = Self.addingCodexHooks(to: settings),
                  !Self.sameJSON(settings, updated) else { return }
            try await writeJSONObject(updated, to: path)
            Logger.clauntty.debugOnly("RtachDeployer: Codex hooks deployed, review with /hooks")
        } catch {
            Logger.clauntty.warning("RtachDeployer: Codex hooks failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Antigravity

    static let antigravityDir = "~/.gemini/antigravity-cli"
    static let antigravityHooksPath = "~/.gemini/config/hooks.json"
    static let antigravitySettingsPath = "~/.gemini/antigravity-cli/settings.json"

    /// Antigravity's CLI (`agy`), where it's installed: its state in the pane, as Claude's
    /// hooks give Claude's (rtach `pane_state.zig`, `clauntty agent-state --agent
    /// antigravity`). Its hooks say working (each model call, each tool), done (Stop) and
    /// when it asks a question (PreToolUse on ask_question); an approval has no hook, but
    /// its title command runs whenever its state changes and says when one shows. Our
    /// hooks are one named entry, "clauntty", in its global hooks.json; the title command
    /// goes in its settings only when there isn't one already (the user's stays). It has
    /// no hook for its end: rtach ends it when agy leaves the foreground.
    private func deployAntigravityHooks() async {
        do {
            let here = try await connection.executeCommand("test -d \(Self.antigravityDir) && echo yes || true")
            guard here.trimmingCharacters(in: .whitespacesAndNewlines) == "yes" else { return }

            let command = "~/.clauntty/bin/clauntty agent-state --agent antigravity"
            func handler(_ state: String) -> [String: Any] {
                ["type": "command", "command": "\(command) \(state)", "timeout": 5]
            }
            let ours: [String: Any] = [
                "SessionStart": [handler("idle")],
                "PreInvocation": [handler("working")],
                "PreToolUse": [["matcher": "ask_question", "hooks": [handler("blocked")]]],
                "PostToolUse": [["matcher": "*", "hooks": [handler("working")]]],
                "Stop": [handler("done")],
            ]
            if var hooks = try await readJSONObject(Self.antigravityHooksPath) {
                if !Self.sameJSON(hooks["clauntty"], ours) {
                    hooks["clauntty"] = ours
                    try await writeJSONObject(hooks, to: Self.antigravityHooksPath)
                    Logger.clauntty.debugOnly("RtachDeployer: Antigravity hooks deployed")
                }
            }

            let title: [String: Any] = ["type": "command", "command": "\(command) title"]
            if var settings = try await readJSONObject(Self.antigravitySettingsPath) {
                let current = (settings["title"] as? [String: Any])?["command"] as? String
                // Not there, or ours (an older one): the user's own stays
                if current == nil || current!.contains("clauntty agent-state"), !Self.sameJSON(settings["title"], title) {
                    settings["title"] = title
                    try await writeJSONObject(settings, to: Self.antigravitySettingsPath)
                    Logger.clauntty.debugOnly("RtachDeployer: Antigravity title command set")
                } else if current?.contains("clauntty agent-state") == false {
                    Logger.clauntty.debugOnly("RtachDeployer: Antigravity has its own title command; no approval state there")
                }
            }
        } catch {
            Logger.clauntty.warning("RtachDeployer: Antigravity hooks failed: \(error.localizedDescription)")
        }
    }

    /// A JSON object file on the host: empty if there's none, nil if it isn't an object
    /// (left alone, rather than written over)
    private func readJSONObject(_ path: String) async throws -> [String: Any]? {
        let output = try await connection.executeCommand("cat \(path) 2>/dev/null || true")
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return [:] }
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Logger.clauntty.warning("RtachDeployer: \(path) isn't a JSON object, left as it is")
            return nil
        }
        return object
    }

    /// Write a JSON object file on the host through a temp file and a rename, readable by
    /// the user alone (as agy keeps its settings)
    private func writeJSONObject(_ object: [String: Any], to path: String) async throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        let dir = (path as NSString).deletingLastPathComponent
        try await connection.executeWithStdin(
            "mkdir -p \(dir) && umask 077 && tmp=$(mktemp \(path).XXXXXX) && { cat > \"$tmp\" && mv -f \"$tmp\" \(path) || { rm -f \"$tmp\"; exit 1; }; }",
            stdinData: data
        )
    }

    private static func sameJSON(_ a: Any?, _ b: Any) -> Bool {
        guard let a, JSONSerialization.isValidJSONObject(a) || a is [Any] else { return false }
        let ja = try? JSONSerialization.data(withJSONObject: a, options: .sortedKeys)
        let jb = try? JSONSerialization.data(withJSONObject: b, options: .sortedKeys)
        return ja != nil && ja == jb
    }

    private func writeClaudeSettings(_ settings: [String: Any]) async throws {
        // Ensure directory exists
        _ = try await connection.executeCommand("mkdir -p ~/.claude")

        // Build settings with permissions if empty (don't set env.PATH - it overrides system PATH)
        var finalSettings = settings
        if finalSettings.isEmpty {
            finalSettings = [
                "permissions": [
                    "allow": [
                        "Bash(~/.clauntty/bin/forward-port:*)",
                        "Bash(~/.clauntty/bin/open-tab:*)",
                        "Bash(~/.clauntty/bin/open-browser:*)",
                        "Bash(~/.clauntty/bin/clauntty:*)",
                        "Bash(clauntty:*)"
                    ]
                ]
            ]
        }

        guard let data = try? JSONSerialization.data(
            withJSONObject: finalSettings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else {
            Logger.clauntty.error("Failed to serialize Claude settings")
            return
        }

        try await connection.executeWithStdin(
            "cat > \(Self.claudeSettingsPath)",
            stdinData: data
        )
    }

    // MARK: - Session Metadata

    /// Load session metadata from remote server
    func loadSessionMetadata() async throws -> [String: SessionMetadata] {
        let output = try await connection.executeCommand(
            "cat \(Self.remoteMetadataPath) 2>/dev/null || echo '{}'"
        )

        let jsonString = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonString.data(using: .utf8) else {
            return [:]
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970

        do {
            return try decoder.decode([String: SessionMetadata].self, from: data)
        } catch {
            Logger.clauntty.warning("Failed to decode session metadata: \(error)")
            return [:]
        }
    }

    /// Save session metadata to remote server
    func saveSessionMetadata(_ metadata: [String: SessionMetadata]) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .prettyPrinted

        let data = try encoder.encode(metadata)

        // Write a temp file and rename it into place. Several tabs and devices save at
        // once, and two overlapping `cat >` writes left a shorter file with the longer
        // one's tail ("Unexpected '}' after top-level value"), which then loaded as empty
        // and got saved back without the other sessions. A rename is atomic.
        let path = Self.remoteMetadataPath
        try await connection.executeWithStdin(
            "tmp=$(mktemp \(path).XXXXXX) && { cat > \"$tmp\" && mv -f \"$tmp\" \(path) || { rm -f \"$tmp\"; exit 1; }; }",
            stdinData: data
        )

        Logger.clauntty.debugOnly("Saved session metadata (\(metadata.count) sessions)")
    }

    /// Delete a session (kills the process and removes the socket)
    func deleteSession(sessionId: String) async throws {
        Logger.clauntty.debugOnly("Deleting session: \(sessionId)")

        // 1. Kill any rtach processes for this session
        _ = try await connection.executeCommand(
            "pkill -f 'rtach.*\(sessionId)' 2>/dev/null || true"
        )

        // 2. Remove the socket and associated files (.log, .cmd, .title, .lock)
        let socketPath = "\(Self.remoteSessionsPath)/\(sessionId)"
        _ = try await connection.executeCommand("rm -f \(socketPath) \(socketPath).log \(socketPath).cmd \(socketPath).title \(socketPath).lock")

        // 3. Remove from metadata
        var metadata = try await loadSessionMetadata()
        metadata.removeValue(forKey: sessionId)
        try await saveSessionMetadata(metadata)

        Logger.clauntty.debugOnly("Session deleted: \(sessionId)")
    }

    /// Rename a session
    func renameSession(sessionId: String, newName: String) async throws {
        guard SessionNameGenerator.isValid(newName) else {
            throw RtachDeployError.invalidSessionName
        }

        var metadata = try await loadSessionMetadata()

        if var sessionMeta = metadata[sessionId] {
            sessionMeta.name = newName
            metadata[sessionId] = sessionMeta
        } else {
            // Create metadata if it doesn't exist
            metadata[sessionId] = SessionMetadata(name: newName, created: Date(), lastAccessed: nil)
        }

        try await saveSessionMetadata(metadata)
        Logger.clauntty.debugOnly("Session renamed: \(sessionId) -> \(newName)")
    }

    /// Update last accessed time for a session (call when connecting)
    func updateLastAccessed(sessionId: String) async throws {
        var metadata = try await loadSessionMetadata()

        if var sessionMeta = metadata[sessionId] {
            sessionMeta.lastAccessed = Date()
            metadata[sessionId] = sessionMeta
        } else {
            // Create metadata if it doesn't exist
            metadata[sessionId] = SessionMetadata(
                name: SessionNameGenerator.generate(),
                created: Date(),
                lastAccessed: Date()
            )
        }

        try await saveSessionMetadata(metadata)
        Logger.clauntty.debugOnly("Updated last accessed for session: \(sessionId)")
    }

    // MARK: - Private

    private func getRemoteArch() async throws -> String {
        let platform = try await connection.getRemotePlatform()
        return platform.arch
    }

    private func rtachExists() async throws -> Bool {
        let output = try await connection.executeCommand("test -x \(Self.remoteBinPath) && echo exists || echo missing")
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "exists"
    }

    /// Get the version of rtach installed on remote server (nil if not installed or version unknown)
    private func deploy(arch: String) async throws {
        // Get full platform info for binary selection
        let platform = try await connection.getRemotePlatform()

        // Get the compressed binary from app bundle
        guard let compressedData = loadBundledBinary(for: platform) else {
            throw RtachDeployError.binaryNotFound("\(platform.os)-\(platform.arch)")
        }

        Logger.clauntty.debugOnly("Uploading rtach binary for \(platform.os)-\(platform.arch) (\(compressedData.count) bytes compressed)...")

        // Create directory
        _ = try await connection.executeCommand("mkdir -p ~/.clauntty/bin")

        // Upload compressed binary and decompress on server
        // This saves bandwidth (binaries compress ~50%)
        try await connection.executeWithStdin(
            "gunzip -c > \(Self.remoteBinPath) && chmod +x \(Self.remoteBinPath)",
            stdinData: compressedData
        )

        // Verify deployment
        let verified = try await rtachExists()
        if !verified {
            throw RtachDeployError.deploymentFailed
        }

        // `rtach` on the command line: this version, unless the host has a newer one
        _ = try await connection.executeCommand("cd ~/.clauntty/bin && sh -c '\(Self.linkNewest)'")

        Logger.clauntty.debugOnly("rtach deployed successfully")
    }

    /// Load compressed (.gz) rtach binary from app bundle
    private func loadBundledBinary(for platform: RemotePlatform) -> Data? {
        let binaryName: String
        switch (platform.os, platform.arch) {
        case ("linux", "x86_64"):
            binaryName = "rtach-x86_64-linux-musl"
        case ("linux", "aarch64"):
            binaryName = "rtach-aarch64-linux-musl"
        case ("darwin", "x86_64"):
            binaryName = "rtach-x86_64-macos"
        case ("darwin", "aarch64"):
            binaryName = "rtach-aarch64-macos"
        default:
            return nil
        }

        // Try to find compressed binary in bundle (App Store requirement: no standalone executables)
        if let url = Bundle.main.url(forResource: binaryName, withExtension: "gz", subdirectory: "rtach") {
            return try? Data(contentsOf: url)
        }

        // Fallback: try without subdirectory
        if let url = Bundle.main.url(forResource: binaryName, withExtension: "gz") {
            return try? Data(contentsOf: url)
        }

        Logger.clauntty.error("Could not find bundled binary: \(binaryName).gz")
        return nil
    }
}

// MARK: - Errors

enum RtachDeployError: Error, LocalizedError {
    case unsupportedArchitecture(String)
    case binaryNotFound(String)
    case deploymentFailed
    case metadataSaveFailed
    case invalidSessionName
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture(let arch):
            return "Unsupported remote architecture: \(arch)"
        case .binaryNotFound(let arch):
            return "rtach binary not found for architecture: \(arch)"
        case .deploymentFailed:
            return "Failed to deploy rtach to remote server"
        case .metadataSaveFailed:
            return "Failed to save session metadata"
        case .invalidSessionName:
            return "Invalid session name. Use only letters, numbers, and hyphens."
        case .commandFailed(let message):
            return message
        }
    }
}

// MARK: - Workspaces

/// `rtach ws list --json`
struct RemoteWorkspaceList: Decodable {
    let workspaces: [RemoteWorkspace]
}

/// A workspace on a host: panes (rtach sessions) grouped into tabs
struct RemoteWorkspace: Decodable, Equatable {
    let id: String
    let name: String
    let cwd: String
    let tabs: [Tab]

    struct Tab: Decodable, Equatable {
        let id: String
        let name: String
        /// In layout order
        let panes: [Pane]
        /// How they're split (every rtach with `ws` lists it)
        let layout: PaneLayout?
    }

    struct Pane: Decodable, Equatable {
        let id: String
        /// The terminal title, from the session's .title file
        let title: String?
        /// What its master says is happening in it
        let state: RemotePaneState?
    }

    /// Without some panes: tabs left empty go, and the workspace too if none are left
    func without(_ paneIds: Set<String>) -> RemoteWorkspace? {
        let kept = tabs.compactMap { tab -> Tab? in
            let panes = tab.panes.filter { !paneIds.contains($0.id) }
            return panes.isEmpty ? nil : Tab(id: tab.id, name: tab.name, panes: panes, layout: tab.layout?.without(paneIds))
        }
        return kept.isEmpty ? nil : RemoteWorkspace(id: id, name: name, cwd: cwd, tabs: kept)
    }
}

/// A session's `<socket>.state` (rtach's pane_state.zig): the program in front, its
/// directory, and an agent's state. Also sent live as `pane;<id>;<json>`.
struct RemotePaneState: Codable, Equatable {
    let fg: String?
    let cwd: String?
    let title: String?
    /// "claude", "antigravity" (agy), or "none"
    let agent: String?
    /// none, idle, working, blocked or done
    let state: String?
    /// What a blocked agent is waiting for
    let note: String?
    /// The last prompt the user sent the agent (its first line, tidied)
    let task: String?
    /// Its master sends push notifications (rtach 2.18.0)
    let pushes: Bool?
    /// When the agent finished (unix ms), while it's done (rtach 2.33.0)
    let doneAt: Int64?
    /// The agent's conversation (Claude Code's session id), to resume it in the chat view
    /// (rtach 2.40.0)
    let agentSession: String?

    private enum CodingKeys: String, CodingKey {
        case fg, cwd, title, agent, state, note, task, pushes
        case doneAt = "done_at"
        case agentSession = "agent_session"
    }

    var hasAgent: Bool { agent != nil && agent != "none" }
}

/// What `rtach ws new|tab|split` print
struct WorkspaceCreated: Decodable {
    let workspace: String
    let tab: String
    let pane: String
}

/// What `rtach ws close` prints
struct WorkspacePaneClosed: Decodable {
    let closed: String
}

/// What `rtach ws reorder` prints
struct WorkspaceReordered: Decodable {
    let reordered: String
}

/// What `rtach ws resize` prints
struct WorkspaceResized: Decodable {
    let workspace: String
    let tab: String
}

/// What `rtach ws end` prints
struct WorkspaceEnded: Decodable {
    let ended: String
}
