# Clauntty - iOS SSH Terminal with Ghostty

iOS SSH terminal using **libghostty** for GPU-accelerated rendering + **SwiftNIO SSH** for connections.

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│  SwiftUI Views              Direct I/O          SwiftNIO SSH │
│  ┌──────────────┐         ┌───────────┐      ┌────────────┐  │
│  │ Terminal UI  │ ──────► │ SSH Data  │ ───► │ SSH Channel│  │
│  │ + Keyboard   │ ◄────── │ Flow      │ ◄─── │ (remote)   │  │
│  └──────────────┘         └───────────┘      └────────────┘  │
│         │                                          │         │
│         ▼                                          ▼         │
│  GhosttyKit.xcframework                     Remote Server    │
│  (Metal rendering)                                           │
└─────────────────────────────────────────────────────────────┘
```

**Data Flow**:
- **SSH → Terminal**: `SSHChannelHandler.channelRead()` → `ghostty_surface_write_pty_output()` → rendered
- **Keyboard → SSH**: `insertText()` → `Session.sendData()` → the pane's SSH channel

**Connections** (`SessionManager+Connections.swift`): one SSH connection per host, shared. Each pane
is a channel on it running `rtach -a`; commands (deploys, `rtach ws`, listing, uploads) and port
forwards use the host's first connection. sshd allows 10 sessions per connection by default
(`MaxSessions`, every pane and running command is one), so a host gets another connection past
`panesPerConnection` (6) panes; a server that refuses a channel sooner sets that connection's
`paneLimit`. A pane takes its place when its connection is chosen (`paneConnection`) and gives it
back when its channel closes. Closing a pane closes only its channel. Only one connect per host runs
at a time (`connectingHosts`); the task records the new connection itself, so waiters find it.
`connect()` opens no shell: an unread login shell used to sit on the host for every connection.
rtach is checked once per host per launch (`hostDeployer`): one command for the binary's version
(deployed, and old sessions upgraded, only when it isn't this version); the rest of the deploy
(`finishDeploy`: helper scripts, the Claude hook, cleanup, spawnd) runs after, without holding up
panes. Data that reaches a session before `attach()` (the handshake can) is held for it
(`expectAttach`/`handleChannelData`).
Idle panes let their channel go (`releaseIdlePanes`, 2s after switching or attaching settles): each
host keeps the panes on screen, its 8 most recently shown (`Session.lastShownAt`) and busy agents'
panes; the rest `rest()`, keeping their terminal, and attach again when shown, without a Connecting
notice (`isResting`). Every attach's first output starts with a full reset (`resetBeforeReplay`):
rtach replays the screen and recent scrollback, which otherwise showed twice.

## Repository Layout

```
~/Projects/clauntty/
├── clauntty/          # iOS app (this repo)
├── ghostty/           # Forked ghostty (git@github.com:eriklangille/ghostty.git), branch clauntty
├── rtach/             # Session persistence daemon (bundled into Clauntty/Resources/rtach/)
└── libtailscale/      # libtailscale fork (branch clauntty, upstream github.com/tailscale/libtailscale); builds TailscaleKit.xcframework
```

`Frameworks/GhosttyKit.xcframework` is a symlink into `../ghostty/macos/`.

The ghostty fork's `clauntty` branch is upstream Ghostty (Sep 2026) plus a few patches. Two patches
restore upstream's dropped iOS xcframework slices. The rest add the `manual` termio backend and the
iOS C API below. The audit of every patch is in `~/Projects/plans/2026-09-27-clauntty-ghostty-upgrade.md`.
`main` tracks upstream; the pre-upgrade fork is tagged `clauntty-old`.

`Frameworks/HighlightKit.xcframework` is a symlink into `build/highlightkit/`: tree-sitter and the grammars
the code review highlights with, each with nvim-treesitter's highlight and injection queries compiled in. A fresh
checkout needs `python3 scripts/build-highlightkit.py` (git and Xcode's clang only, about 30 s) before Xcode
builds. Everything is pinned in `HighlightKit/grammars.json`: each grammar at the revision nvim-treesitter's
`parsers.lua` gives for the queries' revision, so to update, take a new nvim-treesitter commit and its pins
together. `scripts/highlight-check.sh queries` compiles every query against its grammar, and
`scripts/highlight-check.sh html out.html HighlightKit/samples/*` renders the sample per language to look at.
`Highlighter.swift` follows Neovim's rules: a later pattern beats an earlier one, inner nodes paint over outer,
`#set! priority`, and its predicates (`#lua-match?`, `#any-of?`, `#has-ancestor?`, ...); injections
(a Markdown fence, HTML's `<script>`) parse their ranges with their own grammar and paint over.

`Frameworks/TailscaleKit.xcframework` is a symlink into `../libtailscale/swift/build/`. A fresh checkout
needs `brew install go`, the libtailscale clone, and `./scripts/build-tailscalekit.sh` before Xcode builds.
The script pins Go to libtailscale's `go.mod` version (newer Go breaks a pinned dependency).

## Key Files

| Location | Purpose |
|----------|---------|
| `../ghostty/include/ghostty.h` | C API header |
| `../ghostty/src/termio/Manual.zig` | iOS termio backend: no process/pty, the app feeds output and gets input |
| `../ghostty/src/apprt/embedded.zig` | C API exports, including the iOS ones |
| `Clauntty/Core/Terminal/` | GhosttyApp, TerminalSurface, GhosttyBridge |
| `Clauntty/Core/SSH/` | SSHConnection, SSHAuthenticator |
| `Clauntty/Core/Terminal/GhosttyApp.swift` | GhosttyApp + Logger extension with `debugOnly()`, `verbose()` |
| `Clauntty/Core/Haptics.swift` | Every haptic (`Haptic.x.play()`), named for its event; what each feels like is decided there, so they stay distinct |

## Build Commands

**Always use `./scripts/sim.sh` instead of raw `xcrun simctl` or `xcodebuild` commands.**

```bash
# Build GhosttyKit (after ghostty changes). Zig 0.16 (`brew install zig`); ~2 min cold
cd ../ghostty && zig build -Demit-xcframework -Demit-macos-app=false -Doptimize=ReleaseFast -Dsentry=false

# Build TailscaleKit (embedded Tailscale; needs Go, uses ../libtailscale)
./scripts/build-tailscalekit.sh

# Build & Run (use sim.sh)
./scripts/sim.sh build              # Build app
./scripts/sim.sh run                # Build, install, launch
./scripts/sim.sh debug devbox       # Full cycle: build, install, launch, screenshot, logs
./scripts/sim.sh quick devbox       # Skip build, just reinstall (faster iteration)

# Multi-Tab Debugging (last tab is active on launch)
./scripts/sim.sh debug devbox --tabs "0,1"    # 2 existing sessions (tab 2 active)
./scripts/sim.sh debug devbox --tabs "0,new"  # 1 existing + 1 new (new tab active)
./scripts/sim.sh tap-tab 1 2                   # Switch to tab 1 (of 2 total)
./scripts/sim.sh run-tab 1 2 "ls -la"         # Run command in tab 1

# Logs & Screenshots
./scripts/sim.sh logs 30s            # Show last 30 seconds
./scripts/sim.sh screenshot myshot   # Save screenshot

# See all commands
./scripts/sim.sh help

# Build, install and launch on the connected iPhone (doctor = keychain/signing state)
./scripts/device.sh run
CLAUNTTY_VERBOSE=1 ./scripts/device.sh run   # with verbose logging
```

**Don't run the unit tests** (`ClaunttyTests`): they're broken and hang. Check changes by building and
running the app in the simulator against the test container (see SSH Testing).

**`simctl` hangs after an Xcode update** (so does `sim.sh`): Xcode's first-launch install hasn't run and
CoreSimulator is out of date. Run `sudo xcodebuild -runFirstLaunch` in a real terminal on the Mac (over
SSH, `ssh -t`). It asks for a password, so `!` in Claude Code can't run it.

**Agent view** (`AgentSwitcherView`) is the phone's only layout: one window per workspace. Not typed
into, a window is a card like the Mac sidebar's (`SwitcherWindow.card`: glyph, title and time, what
it's doing, pane dots and page rings), its terminal live but hidden under it, so a tap only grows the
window and fades the card into its terminal under a glass pill. Holding a card opens its menu (the
pill is there, unseen: `PillMenu.hidesClosed`). Swipe a window to switch panes; fullscreen it to
work. The card's text comes from the shared helpers in `PaneModels.swift` (`sidebarTitles`,
`leadPane`, `detail`, `place`, `shortAge`) and `SessionManager.since`. (The old tab bar was removed
on 2026-10-20.)

**Workspace tabs:** with rtach, every terminal tab is an rtach workspace (`rtach ws`): a `SessionGroup`
in `SessionManager+Groups.swift`, its panes the window's dots, swipes and menu sections. A new tab is `ws new` in
`~`; Close is `ws end` (asks first with several panes); sessions in no workspace are adopted with
`ws add` when a host syncs. The app refreshes `rtach ws list --json` when a host deploys, on foreground,
when a tab's menu opens and when rtach sends `workspace;…` (a `rtach ws` change from a terminal or an
agent, shown right away). The server row's context menu has "New Workspace…". A host's workspaces
keep one order on the host (`ws reorder`): `followHostOrder` puts a host's tabs in it within the places
they have in `tabOrder` (other hosts' tabs and pages stay local), and a drag sends `ws reorder` once it
settles (`moveWorkspaceOnHost`). A new tab goes after the one you're in (`ws new --after`). Plain tabs only exist
with rtach turned off. To try it in the simulator, run `rtach ws new demo` and `rtach ws split -v` in a tab on the
test container, then open the window's menu.

**Voice in agent view:** the pane the voice agent is looking at (`VoiceAgent.lookingAt`, its last
tool call's pane) has its eyes (`VoiceEyes`) in its window's pill, looking down, and on the rail,
looking left; its border is a little whiter. The eyes show the pane's status and teleport between
windows (`teleportingEyes`). During a session the overview's voice button is the eyes (it opens
`VoiceSessionSheet`), and the key bar's mic becomes a transcript button: the bar grows upward
around `VoiceTranscriptPanel` (its keys fade out; its chevron, the handle or a swipe down closes
it). Every pane has its own key bar; the transcript is open or closed in all of them at once
(`transcriptShown`). The bar's `hitTest` widens the keys' targets, so while the transcript is open
it hands touches to the panel instead. To work on the look
without xAI, `defaults write com.octerm.clauntty fakeVoice -bool YES` (Debug builds): the voice
button then starts a pretend session that moves between the tabs.

**Code review** (`clauntty review`, rtach 2.38.0; plan: `plans/2026-10-26-clauntty-code-review.md`):
rtach bundles a change on the host and sends `review;<id>;<pane>`; `SessionManager+Reviews.swift`
downloads `~/.clauntty/reviews/<id>.json` (also on connect and foreground: `checkReviews`), builds a
`Review` (`Review.swift`: the diff parsed, files in priority order, the agent's comments placed by
`match`, each file highlighted with HighlightKit). `ReviewView` shows it: full screen on the phone (the
oldest not closed for now, `shownReview`), on the Mac beside its workspace's panes, so the agent's chat stays in
view (`MainView.workspace`: a divider to drag, `reviewShare`), or over them at full width (the toggle in its title bar,
`ReviewHeader`, built as a pane's; the panes keep their size underneath), with a badge on the sidebar card (`shownReview(in:)`); X closes it for now (`hiddenReviews`), it waits on the host. Colours come from the
terminal theme's palette (`ReviewColors.of`, worked out once per theme). It's built for thousands of
lines: it sits in a hosting view of its own (`ReviewHost`), so the window's updates (every pane change)
never reach it; typing lives in `ReviewDrafts` and where the page is in `PagePlace`, watched only by the views
that show them; the page and each hunk are equatable. A hunk's code and line numbers aren't views per
line: each is one view that draws its lines with Core Text in tiles (`CodeDrawing.swift`, a CATiledLayer drawn on
Core Animation's threads), only what's on screen; the code's scrolls sideways. Comment rows are SwiftUI, laid over
both from measured heights (`HunkLayout`, kept in `CommentHeights`); hover is a view of its own over them
(`HoverLight`), so it never rebuilds a hunk. Measure with `onGeometryChange`, not GeometryReaders: SwiftUI runs a
GeometryReader again whenever its view moves on screen, so on every frame of a scroll.
The page is a list of rows (`PageRows.swift`: each file's header, note, hunks and Finish review, SwiftUI), made
as they come on screen: an NSTableView on the Mac (`PageTable.swift`), a UICollectionView on the phone
(`PageCollection.swift`). As one SwiftUI view, in SwiftUI's scroll view or AppKit's, the whole page was laid out on
every frame of a scroll (70% of the Mac's main thread at 60 Hz; on the phone 27%, with 300 ms hitches): SwiftUI's
tells its content the offset, and AppKit has a hosting view lay itself out whenever it moves in the window. Things that move must stay
cheap: rows ignore AppKit's constraint updates (`RowHost`; they went up to the review's hosting view and laid it
all out), and the code scrolls sideways in a plain view (`SidewaysView`), not an NSScrollView (SwiftUI's kept the
page's vertical swipes; AppKit's laid itself out every frame). Row heights are known before rows are made (19 pt a
line, comment rows measured once), so jumps land exactly; a row that changes height above the top edge moves the
page by as much. File headers stay at the top: the table's group rows on the Mac; on the phone a section per file,
its header pinned by the flow layout. A comment's field is scrolled clear of the keyboard and the header.
`CLAUNTTY_REVIEW_PERF=1` logs frame rate and late frames every 5 s ("review frames", `FrameMonitor`);
`=scroll` also scrolls the page by itself (in the simulator, `SIMCTL_CHILD_CLAUNTTY_REVIEW_PERF=scroll xcrun simctl
launch`; a Release simulator build needs `ARCHS=arm64 ONLY_ACTIVE_ARCH=YES`, as TailscaleKit has no x86_64 slice).
Measure scrolling in Release (with `CLAUNTTY_LOCAL_HOME`, never on
real sessions) and look at the main thread's share in `sample`, not frames per second: 60 Hz hides what 120 Hz
can't afford. On the Mac, Shift/Option+Return adds a line in the comment and note
fields and ⌘Return saves or sends. Send writes the report to `<id>.reply` (`ReviewReply.sendScript`); if
nobody takes it, the command is gone and the report is typed into the agent's pane, as the voice agent
types a prompt. While the overview is up the phone checks for reviews every 15 s (`checkReviewsOnHosts`):
with no session claimed, rtach drops the live notice.

**The voice agent's tools** (`VoiceAgent`) see tabs as workspaces, in the app's order, and their
panes, with the state rtach reports for each (`paneStates`: agent, working/blocked/done, last
prompt), so `list_tabs` asks nothing of the machines. Tools take `tab` and `pane` (default: the pane
the tab shows; for tools that need Claude, the tab's only agent). A pane's Claude is found under its
rtach session (`ClaudeScripts.find`) and read from `~/.claude` (only the last 30MB of a long
conversation: its file can pass 900MB); prompts and keys are typed into the
pane's own session, shown or not. "Finished" and "needs you" notes come from rtach's pane states.
To try a tool without xAI (Debug builds): `xcrun simctl openurl booted
'clauntty://voice-tool?name=read_tab&args=<url-encoded JSON>'`; the result is in the app container's
`tmp/voice_tool.json` (`name=watch` gives the notes pane changes would make).

## IPA / TestFlight

```bash
# Local .ipa → build/export/Clauntty.ipa
./scripts/build-ipa.sh

# Archive + upload to App Store Connect (TestFlight)
./scripts/build-ipa.sh --upload

# Other options
./scripts/build-ipa.sh --export-only   # re-export existing archive
./scripts/build-ipa.sh --archive-only  # archive only
./scripts/build-ipa.sh --method ad-hoc # ad-hoc / development / app-store-connect
./scripts/build-ipa.sh --help
```

**Prerequisites:**
- Distribution certificate: "Apple Distribution: Octerm Technologies, Inc."
- App created in App Store Connect with bundle ID `com.octerm.clauntty`
- Team ID `65533RB4LC` (set in the script / Xcode signing)

**After upload:**
1. Go to [appstoreconnect.apple.com](https://appstoreconnect.apple.com)
2. Select Clauntty → TestFlight
3. Wait for build processing (5-30 min)
4. Add testers (internal = instant, external = requires review)

## Logging & Debugging

### Log Levels

The app uses a tiered logging system optimized for performance:

| Method | When Logged | Use Case |
|--------|-------------|----------|
| `Logger.clauntty.error()` | Always | Errors, failures |
| `Logger.clauntty.warning()` | Always | Warnings |
| `Logger.clauntty.debugOnly()` | DEBUG builds only | Lifecycle events, state changes |
| `Logger.clauntty.verbose()` | DEBUG + CLAUNTTY_VERBOSE=1 | Per-packet, per-frame, per-touch |

**When to use each level:**
- **`error/warning`**: Problems that need attention
- **`debugOnly()`**: Session lifecycle, tab switching, connection events, one-time init - things you want during normal debugging
- **`verbose()`**: High-frequency logs that would flood output - per-keystroke, per-SSH-packet, per-frame animation, hit tests, layout passes

**Performance:**
- **Release builds**: `debugOnly()` and `verbose()` compiled out entirely (zero overhead)
- **Debug builds**: `verbose()` has single boolean check - negligible overhead
- **`@autoclosure`**: Message strings only constructed if logging is enabled

### Viewing Logs

```bash
# Stream logs live (shows debugOnly level)
./scripts/sim.sh logs

# Show last N seconds/minutes
./scripts/sim.sh logs 30s
./scripts/sim.sh logs 5m

# Debug command shows logs at end
./scripts/sim.sh debug devbox

# Screenshot
./scripts/sim.sh screenshot myshot   # Save to screenshots/myshot.png

# Parse crash reports (simulator)
uv run scripts/parse_crash.py --latest        # Formatted view
uv run scripts/parse_crash.py --raw --latest  # Raw stack trace

# Pull crash reports from physical iPhone
idevicecrashreport -e /tmp/clauntty_crashes   # Pull all crashes to folder
ls /tmp/clauntty_crashes | grep -i clauntty   # List Clauntty crashes
uv run scripts/parse_crash.py /tmp/clauntty_crashes/Clauntty-YYYY-MM-DD-HHMMSS.ips
```

**Note:** `sim.sh` streams at debug level. Historical logs (`log show`) don't persist debug-level by default - use live streaming.

### Tailscale Log (Phone)

Debug builds (what `device.sh` installs) write the embedded Tailscale node's logs to `Library/Caches/tailscale.log`, timestamped in local time, next to the app's own network-change, dial and connection-check events (`clauntty:` lines). At 2 MB it becomes `tailscale.log.1` and a new file starts; a line repeated more than 3 times in a minute is written once more as a count. Useful for roaming and connection problems after the fact, when live `idevicesyslog` wasn't running. Copy both off the phone (works over Wi-Fi; if it times out, plug in the cable):

```bash
./scripts/device.sh log                                # -> /tmp/clauntty-device-logs/tailscale-all.log
./scripts/device.sh log "clauntty:|LinkChange|Rebind"  # copy and grep
```

### Tailscale While Suspended

When the background task's ~30 s run out (`NotificationManager`'s expiration handler), just before
iOS suspends the app, `TailscaleManager.suspend` takes the node's network down
(`tailscale_suspend`: every DERP relay connection closes and stays closed). Otherwise the Mac's
WireGuard handshake attempts queue in the relay connection while the app is frozen, and answering a
stale one on resume stalls the next handshake 5 s ("Resuming" for 3–8 s, about 1 in 10 resumes after
a few minutes away). `resume()` brings it back up on `willEnterForeground`, the first thing after
the thaw (`.active` is a fallback). Not during a voice session, which keeps the app running.

Keep it that way: nothing may send on the tailnet after a thaw before `resume()` runs. The node's
sends fail until then, and a handshake that fails to go out waits 5 s too. Moving `resume()` to
`.active` (~300 ms later) brings the stall back.

In the log: `about to be suspended, leaving the relays` → `resumed, rejoining the relays` →
`derp-N connected` → `Sending handshake initiation` answered by `Received handshake response`. Signs
it went wrong: a burst of `Received handshake initiation` / `handshake flood` before `resumed`, or
`Failed to send handshake initiation: magicsock: network down`.

### Fast Cold Starts

Tailscale 1.104+ saves the device list and starts from it, so a cold launch dials ~0.4 s after start
instead of waiting ~1.5 s for the coordination server. Only when the tailnet policy grants the node
`cache-network-maps` (`nodeAttrs`); without it, 1.104 still saves a list with only this device, so a
launch can start with no peers. `TailscaleManager.dial` covers that and an out-of-date list: on "no
such host" it waits for the host to show up and dials again.

The node's UDP port is picked once and kept (`TailscaleManager.udpPort`, `tailscale_set_port`). The
Mac answers a handshake on the direct path it last used; after a quick relaunch a new port missed
it and the first connection waited 5 s.

### Enable Verbose Logging

Verbose logs are disabled by default (too noisy). Enable with `CLAUNTTY_VERBOSE=1`:

```bash
# sim.sh debug automatically sets CLAUNTTY_VERBOSE=1
./scripts/sim.sh debug devbox

# Manual: set environment variable before launch
SIMCTL_CHILD_CLAUNTTY_VERBOSE=1 xcrun simctl launch booted com.octerm.clauntty

# In Xcode: Edit Scheme → Run → Arguments → Environment Variables
# Add: CLAUNTTY_VERBOSE = 1
```

Expected: idle ~2 FPS (cursor blink), active output 30-100 FPS, low power max 33 FPS.

## GhosttyKit API

```c
// Init (MUST call ghostty_init() first!)
ghostty_app_t ghostty_app_new(ghostty_runtime_config_s*, ghostty_config_t);
ghostty_surface_t ghostty_surface_new(ghostty_app_t, ghostty_surface_config_s*);

// Lifecycle
void ghostty_app_tick(ghostty_app_t);
void ghostty_surface_set_size(ghostty_surface_t, uint32_t w, uint32_t h);
void ghostty_surface_set_focus(ghostty_surface_t, bool);

// Input (keyboard → terminal)
void ghostty_surface_key(ghostty_surface_t, ghostty_input_key_s);
void ghostty_surface_text(ghostty_surface_t, const char*, size_t);

// iOS (manual termio backend): the app is the other end of the "pty"
void ghostty_surface_write_pty_output(ghostty_surface_t, const char*, uintptr_t);   // SSH output → terminal
void ghostty_surface_set_pty_input_callback(ghostty_surface_t, ghostty_surface_pty_input_cb);   // keys, mouse, query replies → SSH
void ghostty_surface_set_pty_resize_callback(ghostty_surface_t, ghostty_surface_pty_resize_cb); // terminal resized → SSH window change
bool ghostty_surface_is_alternate_screen(ghostty_surface_t);
bool ghostty_surface_prepend_scrollback(ghostty_surface_t, const char*, uintptr_t);
uintptr_t ghostty_surface_scrollback_offset(ghostty_surface_t);
void ghostty_surface_set_power_mode(ghostty_surface_t, int);   // 0 normal, 1 low power
void ghostty_surface_clear_selection(ghostty_surface_t);       // no click: a TUI taking the mouse would get it, and Shift extends
```

Send the SSH window change from the resize callback, not after `ghostty_surface_set_size`. The terminal
resizes about 25ms later on the termio thread, so telling the remote earlier lets a full-screen app's redraw
for the new size land in the old one (half-drawn Claude Code after rotating).

**A pane another device is using** (a laptop attached to the same rtach session, typed on last): rtach
2.26.0+ sends `pty_size` with the PTY's size and whether it's this client's (`Session.ptySize`). When it
isn't, `TerminalSurfaceView.setOtherDeviceGrid` sizes the surface to that grid (its cells plus this view's
padding), scales Ghostty's layer down to fit from the top left, and shows "In use on another device ·
Tap to use here" under it. A tap claims the pane back. Window changes aren't sent meanwhile (the grid isn't
the phone's), and output is held until the terminal has actually resized, so the program's redraw for
the new size doesn't land in the old grid.

The phone only takes a pane's size when it's used: typing, or Tap to use here. Its attaches are
background ones (`--background`) and its automatic claims (connect, foreground, switching windows)
are for commands only (`claimActive(commandsOnly: true)`, rtach 2.32.0), so opening the app doesn't
resize what a laptop is using. A pane no other device is attached to gets the phone's size anyway;
one the laptop switched away from keeps the laptop's. The Mac app claims in full: the panes it shows
while it's in front.

## Current Status

**Working:**
- Terminal surface rendering (Metal) ✓
- GhosttyKit initialization ✓
- Connection list UI ✓
- SSH connection wiring ✓
- Keyboard input → SSH ✓
- SSH output → Terminal display ✓
- SSH password authentication ✓
- SSH Ed25519 key authentication ✓
- Keyboard accessory bar (Esc, Tab, Ctrl, arrow nipple, ^C, ^L, ^D) ✓
- Paste menu near cursor ✓
- Terminal resize → SSH window change ✓
- Scrollback history (one-finger scroll) ✓
- Text selection + copy (long press to select) ✓
- Connection editing (swipe left → Edit) ✓
- Duplicate connection detection ✓

**TODO:**
- [ ] RSA/ECDSA key support
- [ ] Host key verification
- [ ] Multiple sessions/tabs
- [ ] rtach integration (session persistence)
- [ ] Extract rtach protocol parsing to separate Swift module (enables fast unit tests without simulator)

## rtach Integration

**rtach** (`../rtach/`) provides session persistence with scrollback. On SSH disconnect, the session survives and can be reattached.

### How It Works

```
┌─────────────────────────────────────────────────────────────┐
│  Remote Server                                              │
│  ┌─────────────┐    ┌─────────────┐    ┌────────────────┐  │
│  │ SSH Channel │◄──►│   rtach     │◄──►│  $SHELL (bash) │  │
│  │             │    │ (scrollback)│    │                │  │
│  └─────────────┘    └─────────────┘    └────────────────┘  │
└─────────────────────────────────────────────────────────────┘
```

### Integration Steps

1. **Bundle binaries** in app:
   - `rtach-x86_64-linux-musl` (117KB)
   - `rtach-aarch64-linux-musl` (114KB)

2. **On SSH connect**, check remote:
   ```bash
   test -x ~/.clauntty/bin/rtach && echo "exists"
   ```

3. **Upload if missing** via SFTP:
   ```swift
   // Detect arch
   let arch = sshExec("uname -m")  // x86_64 or aarch64
   // Upload matching binary
   sftp.upload(rtachBinary, to: "~/.clauntty/bin/rtach")
   sshExec("chmod +x ~/.clauntty/bin/rtach")
   ```

4. **Wrap shell command**:
   ```bash
   # Instead of: $SHELL
   ~/.clauntty/bin/rtach -A ~/.clauntty/sessions/{session-id} $SHELL
   ```

5. **On reconnect**, same command auto-reattaches with scrollback replay.

### Build rtach

```bash
cd ../rtach
zig build cross   # all targets, gzipped into ../clauntty/Clauntty/Resources/rtach/
# Bump src/main.zig version and RtachDeployer.expectedVersion together, or phones won't redeploy it

# Clean iOS build to pick up new binaries (Xcode caches resources)
xcodebuild -project ../clauntty/Clauntty.xcodeproj -scheme Clauntty clean
```

### Test rtach

```bash
cd ../rtach/tests
bun test                # 24 tests, all should pass
bun run load-test.ts    # Performance: ~16K msg/sec
```

## iOS Support in the Ghostty Fork

- **Build**: upstream dropped iOS from the full library in Aug 2026. Two patches bring it back: a revert of `7a171895d`, and `-fblocks` for iOS in `pkg/macos/build.zig`. Upstream no longer builds iOS, so an upgrade may need more fixes like these.
- **termio `manual` backend** (`src/termio/Manual.zig`): iOS can't spawn processes, so the surface uses a backend with no process or pty. Other platforms opt in with the surface config's `manual_io` (the macOS app). It passes resizes to the embedder and sets `shell_redraws_prompt = .false`, since a remote shell doesn't redraw its prompt after a resize.
- **Rendering**: Ghostty adds its Metal layer to the view's layer directly; the app adopts and sizes it (`adoptGhosttySublayer`).
- **Sentry is off** (`-Dsentry=false`): its crash handlers broke the app's own handling.

## macOS App (in progress)

`ClaunttyMac/` is the desktop app (plan: `plans/2026-10-19-clauntty-macos-app.md`). It shares
`Clauntty/Core` and `Clauntty/Models` with the iOS app through synchronized folders in
`ClaunttyMac.xcodeproj`, minus the iOS-only files listed in `scripts/gen-mac-project.py`. New
shared files need no project change; to change what's excluded, packages or settings, edit
that script and rerun it (`python3 scripts/gen-mac-project.py`). Don't hand-edit the Mac pbxproj.

- **Shared code:** platform differences go behind `#if os(iOS)` / `canImport(UIKit)` seams;
  `Core/Platform.swift` has `PlatformImage`/`PlatformColor`/`PlatformApp`. A new file under
  `Clauntty/Core` must still be added to `Clauntty.xcodeproj` for iOS (it lists files
  explicitly): `python3 scripts/add-ios-source.py Clauntty/Core/X/New.swift Sibling.swift`.
- **Connections:** hosts come from `~/.ssh/config` (`ClaunttyMac/Connections/SSHConfig.swift`),
  opened ones are kept in the shared `ConnectionStore`. Key files via `.sshKey(keyId:
  "file:<path>")`; `ProxyCommand` (and `ProxyJump`, as `ssh -W`) runs as a process that SSH
  goes over. With no key, auth falls back to "none", which is all Tailscale SSH needs.
- **This Mac** (`LocalHost`, a subclass of `SSHConnection`): terminals on the Mac itself, added
  from the + menu or the empty window's picker (`MacHosts.openThisMac`, the fixed
  `SavedConnection.thisMacId`). Commands run through the user's shell as sshd would, and a
  pane is `rtach --proxy` on a terminal device of its own (`LocalTerminal`: `openpty`,
  `posix_spawn` in a new session) behind a NIO pipe channel that looks like an SSH channel
  (`LocalTerminalHandler`: `SSHChannelData`, window changes as `TIOCSWINSZ` plus SIGWINCH,
  the exit status). posix_spawn can't make it the controlling terminal, as sshd does, so the
  signals that would give are sent by hand.
  So everything above the connection is unchanged, and the sessions are rtach's in this
  Mac's own ~/.clauntty, which the phone and the `clauntty` picker open too. Its pages
  open localhost directly (no forward). spawnd is installed without asking
  (`installLocalSpawndIfNeeded`): macOS ends an app's processes when it quits, sessions it
  started included, and spawnd's (launchd's) outlive it. Not with a scratch home.
- **Sessions:** the shared `SessionManager` (workspaces, panes, reconnects) drives the
  sidebar; `TerminalViews` keeps one terminal view per session object.
- **Splits:** the detail shows the whole tab the active pane is in, laid out from rtach's
  split tree (`SessionGroup.layouts`, from `ws list --json`). `showSplitPanes()` keeps every
  pane on screen streaming (`SessionManager.shownTogether` stops `switchTo` pausing them) and
  claims their size only while the app is in front. A pane can briefly have two containers
  when the tree changes shape; `TerminalViews.show(_:in:)` gives the view to the newest.
  Cmd+D / Cmd+Shift+D split (`ws split -h|-v`), Cmd+K is the pane switcher.
- **Another device's size:** when rtach says the PTY isn't ours (`Session.ptySize`), the
  terminal is drawn at that grid and `PaneHostView` scales it down from the top left; a
  click takes the pane back. Output waits for the resize, as on the phone.
- **Sidebar:** a two-line card per workspace (`WorkspaceRow`): the status glyph of its most
  pressing pane on the left; its name (or what runs in its shown pane, for one named after a
  folder; for a named one whose shown pane's agent has a title, that title with the name small
  after it, `SessionGroup.nameAfterTitle`, as on the phone's cards) and a small time; beneath,
  the task (else the program and folder, `RemotePaneState.place`) and a dot per pane, then a
  ring per page it opened. The time is when its agent finished (`done_at`) or when you last
  typed in it here (`SessionManager.lastInteraction`, this Mac's typing only until rtach
  records it). Panes are in the split, each under a title bar with split, zoom and close
  (shown on the focused or hovered pane). Zoom (`WindowState.zoomedPane`) is local only.
  Dragging a divider (`DividerHandle`) resizes the split here and on the host (`ws resize`),
  holding the terminals' sizes until the drag stops. Dragging a pane by its title (`PaneGrab`)
  lifts the title out of its header into a chip under the pointer (`DragChip`); over another
  pane, the half of it nearest the pointer gets the peek's outline (`PaneOutline`); letting go
  moves the pane there (`SessionManager.movePane`, `ws move PANE OTHER --side`). The titles
  are in the title bar's strip, where the toolbar moves the window on a press before any view
  hears of it, so the window is made unmovable while the pointer is over a title, and a press
  there takes its own events until it's let go. Workspaces drag to reorder; hosts do too, by
  the name in their header, dropped on another host's (`HostHeader`; the order is this Mac's,
  kept in `ConnectionStore`). The "…" after the name is its menu (New Workspace, Refresh,
  Remove Host); the section's own hover chevron folds it. `StatusGlyph` draws the phone's
  `PaneStatusIndicator` in SwiftUI; change both together.
- **Peek** (`WorkspacePeek`): hovering a card with more than one pane or a page shows a row
  per pane and its pages beside the sidebar; hovering a row outlines that pane where it
  sits in its split (`PeekPaneOutline`, also for a workspace not on screen). Cmd+number
  shows it too while Cmd is held, and Cmd+arrows move through its panes and pages
  (`WindowState.keyPeek`). Open Port (⇧⌘O, or a card's menu) lists the host's listening
  ports (`PortPicker`); a page's address bar takes a path, a URL or another port.
- **No title bar** (`.hiddenTitleBar`, with an empty compact toolbar for the window
  buttons' room): the pane title bars (and a web page's address bar) are the top of the
  window, `WindowState.titleBarHeight` (measured from the buttons by `WindowButtonsRoom`)
  to line up with them, and move the window through `WindowDragArea`. The sidebar's toggle
  and + sit beside the window's buttons. In full screen the toolbar is dropped (AppKit draws it
  opaque over the top rows there) and the toggle moves to the edge; it comes back on the way
  out, and a window restored in full screen gets the same (deferred: dropped during
  restoration, it crashed). Toggle the sidebar with
  `WindowState.toggleSidebar()`: it holds every terminal's size
  (`PaneHostView.holdResizes`) until the slide ends, so each resizes once.
- **Pasting images:** Cmd+V, Ctrl+V (only with nothing but an image on the clipboard) and
  dropping image files upload to the host's /tmp (`Session.uploadImage`) and paste the
  path, as the phone does, so Claude Code attaches it.
- **Dropping files:** any other file, dropped on a pane or copied in Finder and pasted with
  Cmd+V (`NSPasteboard.pastedFiles`; not folders yet), goes to the host whole under its own
  name, `~/.clauntty/drops/<id>/<name>` (`Session.placeFiles`), and its path is pasted (quoted
  only when a shell needs it, `TerminalViews.pastable`). The upload reads the file a piece at a
  time (`SSHConnection.executeWithStdin(_:file:progress:)`: each piece waits for the last to go
  out, so a 6 GB file stays out of memory), then checks the size with `stat` (wc read big files
  through on busybox). A bar on the pane (`UploadsBar`, shown after 0.6 s) has the name, how
  much has gone and an × (`cancelUpload`, which deletes what arrived). A This Mac pane pastes
  the file's own path. The deploy deletes drop folders a week old (`cleanupDrops`). Plan:
  `plans/2026-11-20-clauntty-file-drop.md`.
- **Images and pages:** `clauntty show` images go with the workspace of the pane that
  ran it (`windowImages`, by workspace, as agent mode on the phone). `ImageViewer` shows
  them over that workspace's panes only, when it's on screen; another workspace's wait,
  with a photo badge on its sidebar row, until you go there. Closing the viewer moves
  them to the workspace's recent images (`recentImages`, the last 20): Pane > Reopen Images
  (Cmd+Shift+T) or the row's menu brings them back. Open and closed both stay on disk
  (`WaitingImages`: Application Support/<bundle id>/Waiting, a folder per workspace, synced
  from the didSets, loaded with the saved workspaces), so a restart doesn't lose them; the
  host's inbox entry is gone once downloaded. The phone's windows keep theirs the same way,
  and reopen from the window menu. The phone's viewer (`ImageViewerView`) has Markup too
  (✎; `ImageMarkupView`: one finger draws, two pinch and pan, a tap with Text or on text types,
  through a hidden field, kept above the keyboard; the tools along the bottom, the color a dot
  that opens the six; Cancel puts the marks back), and the note field and Send under the image
  with the thumbnails, in Markup too (circle something, then type what it is, and send from
  there). Markup draws over the image in the very place the viewer shows it (both centered on
  the whole screen; the pages ignore the safe areas), and going in or out has no fade, only the
  bars change: a cross-fade of two copies of one image dimmed it halfway. Under the image is one card:
  the note and Send, with Markup's tools (`ImageMarkupTools`) folded into its top while marking
  up. Starting a note folds them away (their height to zero in the card, so nothing sits over the
  note as it shrinks) as iOS moves the card up with the keyboard, and the image fits between the
  bars above it. The agent switcher under the viewer holds its keyboard changes until it closes
  (`coveredKeyboard`): following the note's keyboard there laid out every window, a hitch that
  left the card behind the keyboard. The marks, `ImageDrafts` and flattening are shared (`ImageMarks.swift`), as
  is sending (`Session.sendImages`: a chat gets one message with the images and the notes, a
  terminal the pasted paths, notes and Return; `SessionManager.imageSender` attaches a resting
  pane first). An item is a still, an animated GIF (`AnimatedImage`,
  NSImageView; its bytes kept to save or copy as a GIF) or a video (mp4, mov, m4v: downloaded
  to a file, 200 MB cap, played muted in `AVPlayerView`, its first frame the thumbnail).
  **Markup** (stills): pen, circle, arrow and text over the image (`Markup.swift`; marks in
  fractions of the image, so they follow zoom). M starts and ends it (the pen first), as does the
  button; P, C, A, T pick the tools (and start it with that tool) and 1–6 the colors. Images that
  arrive meanwhile join the thumbnails without turning the page. Text starts with a click (Text tool) or a double-click (any tool), and is typed
  straight into the image: no text field, the layer draws it and a caret as it'll be flattened,
  with keys from the viewer's `markupKey` (backspace comes as `onDeleteCommand`). Dragging text
  moves it; clicking it with Text types into it again. Return finishes the text, then sends;
  Esc drops the text, then leaves Markup (Done), keeping the marks. While marking up,
  Markup's tools take the top bar's place; turning the page (arrows, swipe, thumbnails) stays
  in Markup on the next still, with the same tool and color. Each still has a note
  field in the bar under it, with the thumbnails and Send; marks and notes stay with their image (`ImageDrafts`) across page turns and
  closing, until sent, and its thumbnail gets a dot. Send to Claude (the button, or Return in
  Markup or the note) sends every image with marks or a note (else the one shown) to the pane
  that sent them as one message, and submits it (`TerminalViews.sendImages`): each flattened at
  full size (`Mark.render`), uploaded, its path pasted as Cmd+V would and its note after it, a
  line per image, then Return (not if an upload failed). A marked-up copy takes the original's
  place in the workspace's images. It opens out of the pane that ran it (`ImageViewerContent.source`,
  `TerminalViews.frameInWindow`). Zoom, paging, the
  bar (always shown; each button's label under it on hover) and the thumbnails are all SwiftUI; Cmd+=/−/0 go to it while it's open. `clauntty tab PORT` makes a `WebTab`, listed under the
  workspace that opened it and shown in `WebPane` (WKWebView on the forwarded port).
- **Chat panes** (plan: `plans/2026-10-25-clauntty-agent-chat.md`): a pane running
  `clauntty-chat` shows `ChatView` (shared, in `Core/Session`) over its terminal
  (`SplitPanes.PaneContent`), its column at most 760 pt wide, sized from the terminal's font;
  its box has the keyboard while the chat shows. Return sends, Shift/Option+Return adds a
  line. An approval's buttons are native and on the right, as a dialog's: ⌘Return allows, Esc
  denies (a question: ⌘Return sends, Esc skips). Images: ⌘V (only an image, no text, on the
  clipboard; an NSEvent monitor, since the field editor takes the paste) or a drop adds a
  thumbnail above the text (another file: a chip with its icon, name and size, uploaded as a
  dropped file is when sent, its path above the text); on the phone, the edit menu's Paste (the box is a UITextView there,
  `ChatTextView`: SwiftUI's TextField offers Paste only for text, and iOS 27's
  `pasteDestination` doesn't change that). Sending uploads each (scaled to Claude's 1568 px / 1.15 MP, PNG or
  JPEG) to `/tmp/clauntty-paste-*` over SSH, and the message's image data is
  `clauntty-file:<path>`: `clauntty-chat` (version 2) puts the file's base64 there, and drops
  image data from Claude's echo and the history it reads, so megabytes never pass through
  the pane. The box is the text, then a row of controls (`controls`, one 14 pt inset all round, no
  separators): the permission mode on the left (a native menu; ⇧Tab cycles it, as in the
  terminal); on the right how full the context is (from half the auto-compact point, orange
  from 85%: `get_context_usage` "summary", answered by the Claude Code process itself, no
  tokens, after each turn and compaction), the model, the mic (phone) and send/stop. On the
  Mac, Esc interrupts (with an approval up it's Deny), and the Working row says "esc to
  interrupt", as Claude Code does beside its spinner. Compactions
  show "Compacting the conversation" and then a note ("Compacted · 860k → 13k tokens", "Compacted
  while idle" when no turn ran); history shows the same notes, never the summary. The mode is
  `set_permission_mode`, the mode from Claude's init and status events. New
  chats start in the last one picked (auto at first) through `clauntty-chat --mode`, which
  asks Claude before anything else: a mode Claude refuses (auto, where the account lacks
  it) leaves the chat as it was, where Claude's own `--permission-mode` might stop it starting. A running
  tool counts its time up (from when it's allowed, if asked), and a command offers "Run in
  background" (also ⌃B on the Mac): the `background_tasks` control request, Claude Code's
  Ctrl+B. A message sent while Claude works waits under the conversation, dimmed
  (`ChatSession.queued`: Claude holds it and echoes it only when it runs); "Send now", or
  Return in the empty box, interrupts so it runs next (Claude Code's "enter to interrupt and
  send"). Another device's images (and history's) come from Claude's transcript on the host
  when shown (`loadImages`). The phone's vertical drags in the window being typed into only
  scroll (no flick to the next window); a chat scrolls itself. On the phone the chat is laid out once at the
  screen's width and scaled down into its window, as the terminal is, so fullscreen and back is
  a zoom, not a reflow (reflowing at each window's width rewrapped every message per frame and
  could end scrolled past its rows: blank). It sits in `NoSafeAreaHost` (no safe areas): its
  frame already ends above the keyboard. The terminal under a chat is hidden (its JSON showed
  through mid-animation). The conversation is kept on the device (`ChatCache`, Application
  Support/ChatCache/<conversation>.json, the last 1000 items, saved at each turn's end and
  before a replay), shown at once on open; the replay (rtach's last 16KB, often a fragment of
  one long line) and the transcript only add to it. Rows are equatable (`ChatRow`), Markdown is
  parsed once per text, and the scroll to the end is one at a time. Test with a real
  conversation: copy a long transcript into the container (`~/.claude/projects/-fake/<id>.jsonl`)
  and `clauntty-chat --resume <id>`; "big" makes the stand-in print a 150KB line. The title bar has Chat | Terminal for a Claude pane (`PaneChatSwitch`), also Pane >
  Switch Between Chat and Terminal (⌥⌘C); Pane > New Chat is ⌥⌘T. No mic yet (the
  speech model is iOS-only). mac-driver's clicks don't reach the title bar's strip (its
  buttons too): try the toggle with the shortcut.
- **Settings** (Cmd+,, `MacSettings`): General: what Cmd+1–9 go to (`PaneCommands.NumberKeys`:
  the nth workspace, the default, or the nth pane; while Cmd alone is held, each workspace's
  number shows on its sidebar row, at once, `WindowState.commandHeld`). Appearance: font size (`TerminalViews.setFontSize`,
  as Cmd +/−) and the theme (`MacGhosttyApp.setTheme`: `ghostty_app_update_config`, remembered as
  `themeId`; the window goes light or dark with it, `ThemeColors.background(theme)`). Sounds: chimes
  on/off, each chime, their volume (`agentChimeVolume`), a play button for each. Notifications:
  banners on/off (`agentBanners`), whether macOS allows them, and a link to its settings.
- **Notifications:** an agent that needs you or finished posts a notification, as on the phone
  (`MacNotifications`, from `SessionManager.onPaneAttention`, rtach's pane states), unless the
  pane is on screen with the app in front (a banner when it's in another workspace). One per pane:
  showing the pane, or its agent working again, clears it. Clicking one brings the app forward
  on the pane. The Dock icon counts the panes waiting at a menu or question.
  A finished agent's green dot lasts until its pane is seen: rtach's state has `done_at` (2.33.0)
  and `SessionManager.seenDoneAt` (UserDefaults) the finish each pane last showed, so a
  restart keeps the dot, and an agent that finished while the app was closed gets one.
  Each plays a chime: `agent-done.wav` when an agent finishes, `agent-needs-you.wav` when it
  needs you (`ClaunttyMac/Sounds`, synthesized by `scripts/make-chimes.py`: edit its notes and
  rerun it). A pane on screen with the app in front gets the chime alone, no notification. The
  app plays it (`NSSound`), not the notification, so it's heard with notifications off or a
  Focus on (the user keeps one on all day); those only hold back the banner. Pane > Chime When
  Agents Finish turns it off (`agentChime`), as does Settings > Sounds.
- **Terminal:** `MacTerminalView` hosts a Ghostty surface with `manual_io` (the fork's flag
  for the manual termio backend on macOS); keys and mouse follow Ghostty's own AppKit view.
  One surface has focus at a time (`focusedView`): it blinks, the others draw a hollow box, and
  with another app in front all do. A view moved between containers can lose the keyboard
  without `resignFirstResponder`, so gaining it unfocuses the previous one.
- **Release:** `./scripts/mac.sh release` builds Release for arm64 and x86_64, zips it to
  `build/mac/Clauntty.zip` and prints the command that installs it on another Mac over ssh.
  Signed with Apple Development (there's no Developer ID); copied over ssh it has no
  quarantine flag, so Gatekeeper doesn't check it. Each Release's build number is the commit
  count, and the install command re-registers the app (`lsregister -f`): with the same number,
  the Dock kept showing the old icon after the icon changed.
- **Icon:** Edit `design/AppIcon.svg` for both iOS and Mac.
  Run `scripts/render-icon.sh ios` or `scripts/render-icon.sh mac` to regenerate that platform.
  Without an argument it renders both.
- **Testing:** `scripts/mac.sh` is the counterpart of `sim.sh`: `run`, `shot`, `click`, `drag`,
  `scroll`, `type`, `key cmd+t`, `size W H`, `logs`. Input and screenshots go through
  mac-driver (sim-stream repo), which holds Screen Recording and Accessibility; it refuses
  input while the screen is locked. Test against the SSH container with a scratch config, so
  your real hosts aren't touched: `CLAUNTTY_SSH_CONFIG=/tmp/test/config ./scripts/mac.sh run`
  (a `Host` for the container with an `IdentityFile` authorized for testuser there).
  This Mac's panes live in a scratch home under `mac.sh run` (`CLAUNTTY_LOCAL_HOME`, any
  build; default `/tmp/clauntty-local-test`), never the Mac's real ~/.clauntty. Launched
  some other way, without it, the app's This Mac is the real one, with the user's live
  sessions: never send it test input.

## Antigravity

Panes running Antigravity's CLI (`agy`) get the same states as Claude's (working, needs you, done):
`RtachDeployer.deployAntigravityHooks`, on hosts with `~/.gemini/antigravity-cli`, puts one entry,
"clauntty", in `~/.gemini/config/hooks.json`, and a title command in its `settings.json` only when it
has none (an approval has no hook; the title command hears of one). The states themselves are rtach's
(`pane_state.zig`; rtach's CLAUDE.md, Pane state). The chat view stays Claude's.

## Key Info

- **Bundle ID**: `com.octerm.clauntty`
- **iOS target**: 17.0+
- **Zig version**: 0.16 (ghostty and rtach)
- **Dependencies**: swift-nio-ssh 0.12.0, swift-nio 2.92.0
- Metal tests require simulator (headless XCTest won't work)

## Visual Testing

Golden screenshot comparison for rendering validation:

```bash
# Capture screenshot
xcrun simctl io booted screenshot /tmp/clauntty_actual.png

# Compare with golden (ImageMagick)
compare -metric AE /tmp/clauntty_actual.png Tests/Golden/terminal_empty.png null: 2>&1

# Generate diff image if pixels differ
compare /tmp/clauntty_actual.png Tests/Golden/terminal_empty.png /tmp/diff.png

# Update golden after intentional changes
xcrun simctl io booted screenshot Tests/Golden/terminal_empty.png
```

Store goldens in `Tests/Golden/` (e.g., `terminal_empty.png`, `terminal_colors.png`).

**Note**: Metal rendering only works in simulator, not headless XCTest.

## Terminal Text Capture (Render Testing)

Programmatically capture and compare terminal text to detect rendering bugs (blank screens, missing content).

### URL Scheme

The app registers `clauntty://` URL scheme:
- `clauntty://dump-text` - Captures visible terminal text to `/tmp/clauntty_dump.txt`

### sim.sh Commands

```bash
# Capture terminal text to file
./scripts/sim.sh capture-text [output_file]

# Compare two captures
./scripts/sim.sh diff-text [file1] [file2]

# Verify render isn't broken (checks for blank screen)
./scripts/sim.sh verify-render [min_lines]

# Full tab switch render test
./scripts/sim.sh test-tab-switch
```

### Test Tab Switching Rendering

```bash
# Setup: Open 2 tabs
./scripts/sim.sh debug devbox --tabs "0,new" --wait 5

# Run the full test (capture, switch, compare)
./scripts/sim.sh test-tab-switch

# Or manually:
./scripts/sim.sh capture-text /tmp/before.txt
./scripts/sim.sh tap-tab 2 2 && sleep 1
./scripts/sim.sh tap-tab 1 2 && sleep 1
./scripts/sim.sh capture-text /tmp/after.txt
./scripts/sim.sh diff-text /tmp/before.txt /tmp/after.txt
```

### How It Works

1. `captureVisibleText()` in `TerminalSurfaceView` uses Ghostty's `ghostty_surface_read_text()` API
2. URL scheme triggers via `xcrun simctl openurl booted "clauntty://dump-text"`
3. Active terminal captures text and writes to `/tmp/clauntty_dump.txt`
4. sim.sh reads the file from simulator filesystem

### Key Files

| File | Purpose |
|------|---------|
| `Clauntty/Core/Terminal/TerminalSurface.swift` | `captureVisibleText()` method |
| `Clauntty/ClaunttyApp.swift` | URL scheme handler |
| `Clauntty/Info.plist` | URL scheme registration |
| `scripts/sim.sh` | CLI commands for capture/diff/verify |

## SSH Testing

### Container Test Server (Recommended)

For Macs without Docker: the same test image in Apple's native `container` VM.

```bash
./scripts/docker-ssh/container-ssh-server.sh start   # prints the IP, usually 192.168.64.2
./scripts/docker-ssh/container-ssh-server.sh stop

# Launch the app with a seeded connection to it and two new tabs
CLAUNTTY_SEED_PASSWORD=testpass ./scripts/sim.sh quick container --seed-name container \
  --seed-host 192.168.64.2 --seed-user testuser --tabs "new,new"
```

Test against the container, not the Mac itself: simulator tabs on the Mac leave rtach sessions in
its `~/.clauntty/sessions`, and a phone adopts each one as a tab the next time it connects there.

### Docker Test Server (machines with Docker)

Spin up an isolated SSH server for safe testing:

```bash
# Start the test server (uses port 22 by default)
./scripts/docker-ssh/ssh-test-server.sh start

# Or use a different port if 22 is in use:
# SSH_PORT=2222 ./scripts/docker-ssh/ssh-test-server.sh start

# Test credentials:
# Host: localhost
# Port: 22 (or SSH_PORT if overridden)
# Username: testuser
# Password: testpass

# SSH key is auto-generated at:
# scripts/docker-ssh/keys/test_key

# Stop when done
./scripts/docker-ssh/ssh-test-server.sh stop
```

### Local Mac SSH (Alternative)

Enable on Mac: System Settings > General > Sharing > Remote Login

In simulator, connect to `localhost:22` with your Mac username.

## Simulator Automation (IDB)

Facebook IDB allows automated interaction with the simulator without taking over your screen. Taps, swipes, and text input run inside the simulator process.

### Setup

```bash
# Install IDB (one-time setup)
./scripts/setup-idb.sh
```

This installs:
- `idb_companion` (Homebrew, from facebook/fb tap)
- `idb` Python client (via uv)

### Usage

```bash
# Boot simulator and connect IDB
./scripts/sim.sh boot

# Basic interactions
./scripts/sim.sh tap 196 400        # Tap at coordinates
./scripts/sim.sh swipe up           # Swipe direction
./scripts/sim.sh type "hello"       # Type text

# Build and run
./scripts/sim.sh build              # Build app
./scripts/sim.sh run                # Build, install, launch
./scripts/sim.sh run --preview-terminal  # Launch in terminal mode

# Screenshots
./scripts/sim.sh screenshot myshot  # Save to screenshots/myshot.png

# See all commands
./scripts/sim.sh help
```

### Debug Commands (All-in-One)

The `debug` command combines build, install, launch, screenshot, and logs into one step:

```bash
# Full debug cycle: build → install → launch → wait → screenshot → show logs
./scripts/sim.sh debug devbox                    # Connect to 'devbox' profile
./scripts/sim.sh debug devbox -t "ls -la"        # Type command after connecting
./scripts/sim.sh debug devbox --wait 15          # Wait 15s before screenshot
./scripts/sim.sh debug devbox --logs 1m          # Show last 1 minute of logs
./scripts/sim.sh debug devbox --no-logs          # Skip log output

# Quick debug (skip build, just reinstall and launch)
./scripts/sim.sh quick devbox                    # Faster iteration
./scripts/sim.sh q devbox -t "echo test"         # Shorthand
```

Options:
- `--tabs "spec"` - Open multiple tabs (see Multi-Tab below)
- `--type|-t "text"` - Type text after app launches
- `--wait|-w N` - Wait N seconds before screenshot (default: 8)
- `--logs|-l TIME` - Show logs from last TIME (default: 30s)
- `--no-logs` - Don't show logs
- `--no-build` - Skip build step (same as `quick`)

### Multi-Tab Debugging

Open multiple tabs for testing tab switching and rendering:

```bash
# Tab spec format: comma-separated list of:
#   N     = rtach session index (0-based)
#   new   = create new session
#   :PORT = port forward (web tab)

./scripts/sim.sh debug devbox --tabs "0,1"       # 2 existing sessions
./scripts/sim.sh debug devbox --tabs "0,new"     # 1 existing + 1 new
./scripts/sim.sh debug devbox --tabs "0,:3000"   # 1 terminal + port 3000

# Show tap coordinates for tabs
./scripts/sim.sh tabs 2                          # Coordinates for 2 tabs
./scripts/sim.sh tabs 3                          # Coordinates for 3 tabs

# Switch between tabs
./scripts/sim.sh tap-tab 1 2                     # Tap tab 1 (of 2 total)
./scripts/sim.sh tap-tab 2 2                     # Tap tab 2 (of 2 total)

# Type in specific tabs
./scripts/sim.sh type-tab 1 2 "hello"            # Switch to tab 1 and type
./scripts/sim.sh run-tab 1 2 "ls -la"            # Switch to tab 1, type, press enter
./scripts/sim.sh run-tab 2 2 "echo test"         # Run command in tab 2
./scripts/sim.sh enter                           # Just press enter
```

### Logs

```bash
./scripts/sim.sh logs              # Stream logs (Ctrl+C to stop)
./scripts/sim.sh logs 30s          # Show last 30 seconds
./scripts/sim.sh logs 2m           # Show last 2 minutes
```

### UI Inspection

```bash
# Get UI element coordinates (uses IDB accessibility)
./scripts/sim.sh ui                 # List all UI elements with tap coordinates
./scripts/sim.sh ui button          # Filter to elements matching "button"
./scripts/sim.sh ui "Docker"        # Filter to elements matching "Docker"

```

### Test Sequences

```bash
./scripts/sim.sh test-keyboard      # Screenshot keyboard accessory bar
./scripts/sim.sh test-connections   # Screenshot connection list
./scripts/sim.sh test-flow          # Full flow with multiple screenshots
```

### Preview Modes

Launch app with specific UI state for testing:

```bash
./scripts/sim.sh launch --preview-terminal      # Terminal view
./scripts/sim.sh launch --preview-keyboard      # Terminal + keyboard hint
./scripts/sim.sh launch --preview-connections   # Connection list
./scripts/sim.sh launch --preview-new-connection # New connection form
```

Screenshots are saved to `screenshots/` directory.
