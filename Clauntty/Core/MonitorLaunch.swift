import SwiftUI

extension Notification.Name {
    /// Posted once the launch animation is over (or was skipped)
    static let launchAnimationFinished = Notification.Name("com.clauntty.launchAnimationFinished")
}

/// The monitor is the app's first frame. The view it wraps isn't built until the star
/// is up, and the star stays until that view has drawn.
///
/// Keep the terminal at its real layout size throughout startup. Resizing its
/// frame during the zoom would also resize the remote PTY.
struct MonitorLaunch: ViewModifier {
    /// Until the app's first launch animation is over. Views added straight to the
    /// window (the terminal's key bar) draw above the overlay, so they wait for it.
    @MainActor private(set) static var isPlaying = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var finished = false
    @State private var powered = false
    @State private var loaded = false
    @State private var revealed = false
    @State private var settled = false
    @State private var fullSize = false
    @State private var zoomed = false

    func body(content: Content) -> some View {
        Group {
            if loaded || finished || reduceMotion {
                content
            } else {
                Color("LaunchBackground").ignoresSafeArea()
            }
        }
            .modifier(SignalLock(progress: settled || finished || reduceMotion ? 1 : 0))
            // The glass occupies 815/1024 of the case, at most 66% of the window.
            .scaleEffect(fullSize || reduceMotion || finished ? 1 : 0.68)
            .overlay {
                if !finished && !reduceMotion {
                    GeometryReader { proxy in
                        let size = proxy.size
                        let side = min(480, min(size.width, size.height) * 0.82)
                        // Zoom about the tube, which sits above the speaker grille.
                        let center = CGPoint(x: size.width / 2, y: size.height / 2)
                        let origin = CGPoint(x: center.x - side / 2, y: center.y - side * 448 / 1024)
                        let glass = Self.glass.applying(CGAffineTransform(
                            a: side / 1024, b: 0, c: 0, d: side / 1024, tx: origin.x, ty: origin.y
                        ))
                        let icon = Image("LaunchMonitor").resizable()
                            .frame(width: side, height: side)
                            .clipShape(RoundedRectangle(cornerRadius: side * 0.22, style: .continuous))
                            .position(x: center.x, y: origin.y + side / 2)

                        ZStack {
                            ZStack {
                                RadialGradient(
                                    colors: [Color(red: 0.94, green: 0.55, blue: 0.24),
                                             Color(red: 0.55, green: 0.27, blue: 0.22),
                                             Color("LaunchBackground")],
                                    center: UnitPoint(x: 0.44, y: 0.43),
                                    startRadius: side * 0.22, endRadius: side * 1.22
                                )
                                Ellipse().fill(.black.opacity(0.56))
                                    .frame(width: side * 0.88, height: side * 0.09)
                                    .blur(radius: side * 0.045)
                                    .position(x: center.x, y: origin.y + side)
                                icon.shadow(color: .black.opacity(0.48), radius: 18, y: 12)
                            }
                            .mask {
                                Path { path in
                                    path.addRect(CGRect(origin: .zero, size: size))
                                    path.addPath(glass)
                                }.fill(style: FillStyle(eoFill: true))
                            }

                            // Keep the raster and flyback band inside the same bowed glass.
                            ZStack {
                                Canvas { context, bounds in
                                    var lines = Path()
                                    for y in stride(from: 0.0, to: bounds.height, by: 3) {
                                        lines.addRect(CGRect(x: 0, y: y, width: bounds.width, height: 1))
                                    }
                                    context.fill(lines, with: .color(.black.opacity(0.35)))
                                }
                                LinearGradient(colors: [.clear, .orange.opacity(0.28), .white.opacity(0.32), .clear],
                                               startPoint: .top, endPoint: .bottom)
                                    .frame(height: side * 0.12)
                                    .offset(y: settled ? side * 0.46 : -side * 0.4)
                                RadialGradient(colors: [.orange.opacity(0.08), .black.opacity(0.36)],
                                               center: .center, startRadius: side * 0.1, endRadius: side * 0.45)
                            }
                            .mask(glass)
                            .opacity(zoomed ? 0 : 1)

                            // A bright horizontal trace opens vertically into the icon.
                            ZStack {
                                Color(red: 0.09, green: 0.045, blue: 0.012)
                                icon.mask {
                                    Rectangle().frame(height: powered ? side * 0.67 : 1)
                                }
                                Capsule().fill(.yellow)
                                    .frame(width: side * 0.76, height: 2)
                                    .shadow(color: .orange, radius: 6)
                                    .scaleEffect(y: powered ? 10 : 1)
                                    .opacity(powered ? 0 : 1)
                            }
                            .mask(glass)
                            .opacity(revealed ? 0 : 1)
                        }
                        .scaleEffect(zoomed ? max(size.width, size.height) / max(1, side * 0.53) : 1)
                    }
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                    .contentShape(Rectangle())
                    .onTapGesture { finished = true }
                }
            }
            .task(id: finished) {
                // Runs again with `finished` set, however it ended: played, tapped or reduced motion
                guard !finished else {
                    if Self.isPlaying {
                        // Skipped or reduced motion: the first draw is only happening now
                        try? await Self.mainThreadSettled()
                        Self.isPlaying = false
                        NotificationCenter.default.post(name: .launchAnimationFinished, object: nil)
                    }
                    return
                }
                defer { finished = true }
                guard !reduceMotion else { return }
                do {
                    try await Task.sleep(for: .milliseconds(70))
                    await withCheckedContinuation { continuation in
                        withAnimation(.easeOut(duration: 0.24)) {
                            powered = true
                        } completion: {
                            continuation.resume()
                        }
                    }
                    // Building the app's views holds up the main thread, so nothing can
                    // animate meanwhile. Let the star's last frame out first, then hold it
                    // for at least a beat.
                    try await Task.sleep(for: .milliseconds(30))
                    async let beat: Void = Task.sleep(for: .milliseconds(150))
                    loaded = true
                    try await Self.mainThreadSettled()
                    try await beat
                    withAnimation(.easeInOut(duration: 0.2)) { revealed = true }
                    try await Task.sleep(for: .milliseconds(90))
                    withAnimation(.linear(duration: 0.68)) { settled = true }
                    try await Task.sleep(for: .milliseconds(310))
                    // The short edge of the glass crosses the window first.
                    // Fill it before the rest of the bezel leaves the display.
                    withAnimation(.easeInOut(duration: 0.21)) { fullSize = true }
                    withAnimation(.timingCurve(0.65, 0, 0.32, 1, duration: 0.6)) { zoomed = true }
                    try await Task.sleep(for: .milliseconds(620))
                } catch { return }
            }
    }

    /// Returns once a short sleep ends on time again: the first draw is over.
    /// Gives up after 60, so a busy app can't keep the star up.
    @MainActor
    private static func mainThreadSettled() async throws {
        for _ in 0..<60 {
            let start = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(16))
            if start.duration(to: .now) < .milliseconds(40) { return }
        }
    }

    // The bowed tubeClip outline from design/AppIcon.svg in its 1024-unit viewBox.
    private static let glass = Path { path in
        path.move(to: CGPoint(x: 512, y: 111))
        path.addQuadCurve(to: CGPoint(x: 801, y: 124), control: CGPoint(x: 700, y: 111))
        path.addCurve(to: CGPoint(x: 910, y: 239), control1: CGPoint(x: 882, y: 134), control2: CGPoint(x: 902, y: 158))
        path.addQuadCurve(to: CGPoint(x: 910, y: 657), control: CGPoint(x: 929, y: 448))
        path.addCurve(to: CGPoint(x: 801, y: 772), control1: CGPoint(x: 902, y: 738), control2: CGPoint(x: 882, y: 762))
        path.addQuadCurve(to: CGPoint(x: 223, y: 772), control: CGPoint(x: 512, y: 798))
        path.addCurve(to: CGPoint(x: 114, y: 657), control1: CGPoint(x: 142, y: 762), control2: CGPoint(x: 122, y: 738))
        path.addQuadCurve(to: CGPoint(x: 114, y: 239), control: CGPoint(x: 95, y: 448))
        path.addCurve(to: CGPoint(x: 223, y: 124), control1: CGPoint(x: 122, y: 158), control2: CGPoint(x: 142, y: 134))
        path.addQuadCurve(to: CGPoint(x: 512, y: 111), control: CGPoint(x: 324, y: 111))
        path.closeSubpath()
    }
}

/// A brief loss of horizontal and vertical sync. Transform the live view as
/// a whole so native terminal surfaces remain visible alongside SwiftUI.
private struct SignalLock: GeometryEffect {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        guard progress < 1 else { return ProjectionTransform(CGAffineTransform.identity) }
        let phase = progress * 2 * .pi
        let strength = pow(1 - progress, 1.5)
        let wave = sin(phase * 3) + 0.35 * sin(phase * 7)
        let overscan = 1 + 0.13 * strength
        let height = 1 + 0.12 * strength * cos(phase * 2)
        let skew = 0.065 * strength * wave
        let x = min(size.width, size.height) * 0.028 * strength * sin(phase * 5)
        let y = size.height * 0.065 * strength * sin(phase * 2)
        return ProjectionTransform(CGAffineTransform(
            a: overscan, b: 0, c: skew, d: height,
            tx: x + (1 - overscan) * size.width / 2 - skew * size.height / 2,
            ty: y + (1 - height) * size.height / 2
        ))
    }
}
