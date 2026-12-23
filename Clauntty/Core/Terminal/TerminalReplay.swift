import Foundation
import GhosttyKit
import os.log

/// Starting a terminal over with a longer replay of its output (rtach's `replay`)
enum TerminalReplay {
    /// Full reset, before a replay
    static let reset = Data([0x1b, 0x63])

    /// Replace everything in the terminal with `data`, the same number of rows above the
    /// bottom as before. On the queue that writes the surface's output.
    static func startOver(_ surface: ghostty_surface_t, with data: Data) {
        let started = Date()
        // Nothing draws until it's back in its place (synchronized output)
        let hold = Data("\u{1b}[?2026h".utf8)
        write(hold, to: surface)
        let offset = ghostty_surface_scrollback_offset(surface)
        scroll(surface, toRow: .max)
        let above = ghostty_surface_scrollback_offset(surface) - offset
        // The reset ends the hold, but one write is one change to what draws
        write(reset + data + hold, to: surface)
        if above > 0 {
            let bottom = ghostty_surface_scrollback_offset(surface)
            scroll(surface, toRow: bottom > above ? bottom - above : 0)
        }
        write(Data("\u{1b}[?2026l".utf8), to: surface)
        Logger.clauntty.debugOnly("Terminal started over with \(data.count / 1024) KB in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(above) rows up")
    }

    private static func write(_ data: Data, to surface: ghostty_surface_t) {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            ghostty_surface_write_pty_output(surface, ptr, UInt(raw.count))
        }
    }

    /// Past the last row is the bottom
    private static func scroll(_ surface: ghostty_surface_t, toRow row: UInt) {
        let action = "scroll_to_row:\(min(row, UInt(Int32.max)))"
        _ = action.withCString { ghostty_surface_binding_action(surface, $0, UInt(strlen($0))) }
    }
}
