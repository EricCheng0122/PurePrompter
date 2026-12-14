import SwiftUI

/// Pro dual-axis electronic spirit level HUD drawn with SwiftUI Canvas (120fps, zero MainCameraView redraws).
/// - Upright mode (|pitch| <= 75°): center-hollow broken horizon line (Roll) + subtle vertical pitch cursor,
///   auto-fades out when intentionally tilting > ±18°.
/// - Flat-lay / upward mode (|pitch| > 75°): fixed center crosshair + drifting gravity crosshair.
/// - Recording mode: strictly silent (no haptics) and smoothly dims to 0.28 ghost reference opacity.
struct CameraLevelHUDView: View {
    @ObservedObject var motion: CameraLevelMotionManager
    let isRecording: Bool
    let isEnabled: Bool

    @State private var pulseScale: CGFloat = 1.0

    private let cameraYellow = Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0) // #FFD60A
    private let idleWhite = Color.white.opacity(0.65)

    /// Smart visibility: hides smoothly when user intentionally tilts > ±18° in horizon mode
    private var smartVisibilityOpacity: Double {
        guard isEnabled && motion.isActive else { return 0.0 }
        let baseOpacity: Double = isRecording ? 0.28 : 1.0
        if motion.mode == .horizon {
            let absRoll = abs(motion.filteredRollDeg)
            if absRoll > 18.0 {
                return 0.0
            } else if absRoll > 14.0 {
                let fade = (18.0 - absRoll) / 4.0
                return baseOpacity * fade
            }
        }
        return baseOpacity
    }

    private var isFullyLevel: Bool {
        switch motion.mode {
        case .horizon:
            return motion.isRollLocked && motion.isPitchLocked
        case .flatSurface:
            return motion.isFlatLocked
        }
    }

    var body: some View {
        ZStack {
            if isEnabled && motion.isActive {
                if motion.mode == .horizon {
                    horizonHUD
                        .transition(.opacity)
                } else {
                    flatSurfaceCrosshairHUD
                        .transition(.opacity)
                }
            }
        }
        .scaleEffect(pulseScale)
        .opacity(smartVisibilityOpacity)
        .animation(.easeInOut(duration: 0.25), value: isRecording)
        .animation(.easeInOut(duration: 0.22), value: motion.mode)
        .animation(.easeOut(duration: 0.16), value: smartVisibilityOpacity > 0.01)
        .allowsHitTesting(false)
        .onChange(of: motion.lockPulseToken) { _, _ in
            guard !isRecording else { return }
            withAnimation(.spring(response: 0.18, dampingFraction: 0.55)) {
                pulseScale = 1.04
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                withAnimation(.easeOut(duration: 0.16)) {
                    pulseScale = 1.0
                }
            }
        }
    }

    // MARK: - Mode 1: Dual-Axis Horizon HUD (Roll + Pitch, Center-Hollow)
    private var horizonHUD: some View {
        let rollColor = motion.isRollLocked ? cameraYellow : idleWhite
        let pitchColor = motion.isPitchLocked ? cameraYellow : idleWhite

        return ZStack {
            Canvas { context, size in
                let cx = size.width / 2.0
                let cy = size.height / 2.0
                let strokeStyle = StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round)

                // Subtle dark drop shadow for crisp visibility on pure white or pure dark scenes
                context.addFilter(.shadow(color: Color.black.opacity(0.4), radius: 1.5, x: 0, y: 0.5))

                // 1. Fixed outer reference ticks (Left & Right)
                let outerInnerGap: CGFloat = 88
                let outerLength: CGFloat = 18
                var fixedRefPath = Path()
                fixedRefPath.move(to: CGPoint(x: cx - outerInnerGap - outerLength, y: cy))
                fixedRefPath.addLine(to: CGPoint(x: cx - outerInnerGap, y: cy))
                fixedRefPath.move(to: CGPoint(x: cx + outerInnerGap, y: cy))
                fixedRefPath.addLine(to: CGPoint(x: cx + outerInnerGap + outerLength, y: cy))
                context.stroke(fixedRefPath, with: .color(motion.isRollLocked ? cameraYellow : idleWhite.opacity(0.8)), style: strokeStyle)

                // 2. Dynamic Roll broken horizon line (center-hollow so focus/face stays unobstructed)
                let rollRadians = Angle.degrees(-motion.displayRollDeg).radians
                var rotatedCtx = context
                rotatedCtx.translateBy(x: cx, y: cy)
                rotatedCtx.rotate(by: Angle(radians: rollRadians))

                let hollowRadius: CGFloat = 34
                let dynamicOuterRadius: CGFloat = 82
                var rollLinePath = Path()
                rollLinePath.move(to: CGPoint(x: -dynamicOuterRadius, y: 0))
                rollLinePath.addLine(to: CGPoint(x: -hollowRadius, y: 0))
                rollLinePath.move(to: CGPoint(x: hollowRadius, y: 0))
                rollLinePath.addLine(to: CGPoint(x: dynamicOuterRadius, y: 0))

                if motion.isRollLocked {
                    rotatedCtx.addFilter(.shadow(color: cameraYellow.opacity(0.45), radius: 3.5, x: 0, y: 0))
                }
                rotatedCtx.stroke(rollLinePath, with: .color(rollColor), style: strokeStyle)

                // 3. Minimalist Pitch vertical reference & drifting cursor (clamped smoothly to ±24pt)
                let pitchSpan: CGFloat = 24
                let clampedPitch = min(max(motion.displayPitchDeg, -20.0), 20.0)
                let pitchOffsetY = CGFloat(clampedPitch / 20.0) * pitchSpan

                // Tiny vertical center reference ticks (top & bottom edges of pitch track)
                var pitchRefPath = Path()
                pitchRefPath.move(to: CGPoint(x: cx - 5, y: cy))
                pitchRefPath.addLine(to: CGPoint(x: cx + 5, y: cy))
                context.stroke(pitchRefPath, with: .color(pitchColor.opacity(0.6)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))

                // Drifting horizontal pitch bar (aligns flush with center tick at 0.0°)
                var pitchCursorPath = Path()
                pitchCursorPath.move(to: CGPoint(x: cx - 10, y: cy + pitchOffsetY))
                pitchCursorPath.addLine(to: CGPoint(x: cx + 10, y: cy + pitchOffsetY))
                if motion.isPitchLocked {
                    var glowCtx = context
                    glowCtx.addFilter(.shadow(color: cameraYellow.opacity(0.45), radius: 3.0, x: 0, y: 0))
                    glowCtx.stroke(pitchCursorPath, with: .color(pitchColor), style: strokeStyle)
                } else {
                    context.stroke(pitchCursorPath, with: .color(pitchColor), style: strokeStyle)
                }
            }
            .frame(width: 240, height: 120)

            // Optional crisp monospaced angle readout (only in standby when off-level)
            if !isRecording && !motion.isRollLocked && abs(motion.displayRollDeg) >= 0.5 && abs(motion.filteredRollDeg) <= 16.0 {
                Text(String(format: "%.1f°", abs(motion.displayRollDeg)))
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.82))
                    .shadow(color: .black.opacity(0.65), radius: 2, x: 0, y: 0.5)
                    .offset(x: 106, y: -12)
            }
        }
    }

    // MARK: - Mode 2: Flat-Lay / Upward Dual Crosshair HUD (|Pitch| > 75°)
    private var flatSurfaceCrosshairHUD: some View {
        let locked = motion.isFlatLocked
        let activeColor = locked ? cameraYellow : idleWhite

        return Canvas { context, size in
            let cx = size.width / 2.0
            let cy = size.height / 2.0
            let strokeStyle = StrokeStyle(lineWidth: 1.4, lineCap: .round)

            context.addFilter(.shadow(color: Color.black.opacity(0.4), radius: 1.5, x: 0, y: 0.5))

            // 1. Fixed Center Crosshair
            let fixedArm: CGFloat = 14
            var fixedCross = Path()
            fixedCross.move(to: CGPoint(x: cx - fixedArm, y: cy))
            fixedCross.addLine(to: CGPoint(x: cx + fixedArm, y: cy))
            fixedCross.move(to: CGPoint(x: cx, y: cy - fixedArm))
            fixedCross.addLine(to: CGPoint(x: cx, y: cy + fixedArm))
            context.stroke(fixedCross, with: .color(locked ? cameraYellow : idleWhite.opacity(0.75)), style: strokeStyle)

            // 2. Drifting Gravity Crosshair (snaps to exact center when locked within ±0.5°)
            let maxDrift: CGFloat = 46
            let dx = CGFloat(min(max(motion.flatOffsetX * 3.0, -1.0), 1.0)) * maxDrift
            let dy = CGFloat(min(max(motion.flatOffsetY * 3.0, -1.0), 1.0)) * maxDrift
            let mx = cx + dx
            let my = cy + dy

            let dynArm: CGFloat = 14
            var dynCross = Path()
            dynCross.move(to: CGPoint(x: mx - dynArm, y: my))
            dynCross.addLine(to: CGPoint(x: mx + dynArm, y: my))
            dynCross.move(to: CGPoint(x: mx, y: my - dynArm))
            dynCross.addLine(to: CGPoint(x: mx, y: my + dynArm))

            if locked {
                var glowCtx = context
                glowCtx.addFilter(.shadow(color: cameraYellow.opacity(0.55), radius: 4.0, x: 0, y: 0))
                glowCtx.stroke(dynCross, with: .color(activeColor), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            } else {
                context.stroke(dynCross, with: .color(activeColor), style: strokeStyle)
            }
        }
        .frame(width: 160, height: 160)
    }
}
