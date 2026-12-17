import SwiftUI

/// Pro dual-axis electronic spirit level HUD drawn with SwiftUI Canvas.
/// Observes `motion.hudState` (`LevelHUDState`, Equatable + 0.15° deadband deduplicated)
/// so stationary tripod shots cause ZERO redraws and MainCameraView never subscribes (Iron Rule #7).
/// Eliminates per-frame Canvas blur `.shadow` filters and outer implicit `.animation` overhead.
struct CameraLevelHUDView: View {
    let motion: CameraLevelMotionManager
    @ObservedObject private var hudModel: LevelHUDModel
    let isRecording: Bool
    let isEnabled: Bool

    @State private var pulseScale: CGFloat = 1.0
    @State private var pulseGeneration: Int = 0

    private let cameraYellow = Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0) // #FFD60A
    private let idleWhite = Color.white.opacity(0.72)
    private let contrastUnderlay = Color.black.opacity(0.45)

    init(motion: CameraLevelMotionManager, isRecording: Bool, isEnabled: Bool) {
        self.motion = motion
        self._hudModel = ObservedObject(wrappedValue: motion.hudModel)
        self.isRecording = isRecording
        self.isEnabled = isEnabled
    }

    private var state: LevelHUDState {
        hudModel.hudState
    }

    /// Smart visibility: hides smoothly when user intentionally tilts > ±18° in horizon mode
    private var smartVisibilityOpacity: Double {
        guard isEnabled && state.isActive else { return 0.0 }
        let baseOpacity: Double = isRecording ? 0.28 : 1.0
        if state.mode == .horizon {
            let absRoll = abs(state.filteredRollDeg)
            if absRoll > 18.0 {
                return 0.0
            } else if absRoll > 14.0 {
                let fade = (18.0 - absRoll) / 4.0
                return baseOpacity * fade
            }
        }
        return baseOpacity
    }

    var body: some View {
        ZStack {
            if isEnabled && state.isActive {
                if state.mode == .horizon {
                    horizonHUD
                } else {
                    flatSurfaceCrosshairHUD
                }
            }
        }
        .scaleEffect(pulseScale)
        .opacity(smartVisibilityOpacity)
        .allowsHitTesting(false)
        .onChange(of: state.lockPulseToken) { _, _ in
            guard !isRecording else { return }
            pulseGeneration += 1
            let currentGen = pulseGeneration
            withAnimation(.spring(response: 0.16, dampingFraction: 0.58)) {
                pulseScale = 1.04
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
                guard self.pulseGeneration == currentGen else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    self.pulseScale = 1.0
                }
            }
        }
    }

    // MARK: - Mode 1: Dual-Axis Horizon HUD (Roll + Pitch, Center-Hollow)
    private var horizonHUD: some View {
        let hud = state
        let rollColor = hud.isRollLevel ? cameraYellow : idleWhite
        let pitchColor = hud.isPitchLevel ? cameraYellow : idleWhite

        return ZStack {
            Canvas { context, size in
                let cx = size.width / 2.0
                let cy = size.height / 2.0
                let underlayStyle = StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
                let strokeStyle = StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)

                // 1. Fixed outer reference ticks (Left & Right)
                let outerInnerGap: CGFloat = 88
                let outerLength: CGFloat = 18
                var fixedRefPath = Path()
                fixedRefPath.move(to: CGPoint(x: cx - outerInnerGap - outerLength, y: cy))
                fixedRefPath.addLine(to: CGPoint(x: cx - outerInnerGap, y: cy))
                fixedRefPath.move(to: CGPoint(x: cx + outerInnerGap, y: cy))
                fixedRefPath.addLine(to: CGPoint(x: cx + outerInnerGap + outerLength, y: cy))

                context.stroke(fixedRefPath, with: .color(contrastUnderlay), style: underlayStyle)
                context.stroke(
                    fixedRefPath,
                    with: .color(hud.isRollLevel ? cameraYellow : idleWhite.opacity(0.82)),
                    style: strokeStyle
                )

                // 2. Dynamic Roll broken horizon line (center-hollow so face/focus stays unobstructed)
                let rollRadians = Angle.degrees(-hud.rollDegrees).radians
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

                rotatedCtx.stroke(rollLinePath, with: .color(contrastUnderlay), style: underlayStyle)
                rotatedCtx.stroke(
                    rollLinePath,
                    with: .color(rollColor),
                    style: StrokeStyle(lineWidth: hud.isRollLevel ? 1.75 : 1.35, lineCap: .round)
                )

                // 3. Minimalist Pitch center reference & drifting horizontal cursor (clamped smoothly to ±24pt)
                let pitchSpan: CGFloat = 24
                let clampedPitch = min(max(hud.pitchDegrees, -20.0), 20.0)
                let pitchOffsetY = CGFloat(clampedPitch / 20.0) * pitchSpan

                var pitchRefPath = Path()
                pitchRefPath.move(to: CGPoint(x: cx - 5, y: cy))
                pitchRefPath.addLine(to: CGPoint(x: cx + 5, y: cy))
                context.stroke(pitchRefPath, with: .color(contrastUnderlay), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                context.stroke(pitchRefPath, with: .color(pitchColor.opacity(0.68)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))

                var pitchCursorPath = Path()
                pitchCursorPath.move(to: CGPoint(x: cx - 10, y: cy + pitchOffsetY))
                pitchCursorPath.addLine(to: CGPoint(x: cx + 10, y: cy + pitchOffsetY))
                context.stroke(pitchCursorPath, with: .color(contrastUnderlay), style: underlayStyle)
                context.stroke(
                    pitchCursorPath,
                    with: .color(pitchColor),
                    style: StrokeStyle(lineWidth: hud.isPitchLevel ? 1.7 : 1.35, lineCap: .round)
                )
            }
            .frame(width: 240, height: 120)

            // Crisp monospaced roll readout (standby only when off-level)
            if !isRecording && !hud.isRollLevel && abs(hud.rollDegrees) >= 0.5 && abs(hud.filteredRollDeg) <= 16.0 {
                Text(String(format: "%.1f°", abs(hud.rollDegrees)))
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.88))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.42))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .offset(x: 106, y: -12)
            }
        }
    }

    // MARK: - Mode 2: Flat-Lay / Upward Dual Crosshair HUD (|Pitch| > 75°)
    private var flatSurfaceCrosshairHUD: some View {
        let hud = state
        let locked = hud.isFlatLocked
        let activeColor = locked ? cameraYellow : idleWhite

        return Canvas { context, size in
            let cx = size.width / 2.0
            let cy = size.height / 2.0
            let underlayStyle = StrokeStyle(lineWidth: 2.9, lineCap: .round)
            let strokeStyle = StrokeStyle(lineWidth: locked ? 1.7 : 1.4, lineCap: .round)

            // 1. Fixed Center Crosshair
            let fixedArm: CGFloat = 14
            var fixedCross = Path()
            fixedCross.move(to: CGPoint(x: cx - fixedArm, y: cy))
            fixedCross.addLine(to: CGPoint(x: cx + fixedArm, y: cy))
            fixedCross.move(to: CGPoint(x: cx, y: cy - fixedArm))
            fixedCross.addLine(to: CGPoint(x: cx, y: cy + fixedArm))
            context.stroke(fixedCross, with: .color(contrastUnderlay), style: underlayStyle)
            context.stroke(
                fixedCross,
                with: .color(locked ? cameraYellow : idleWhite.opacity(0.75)),
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
            )

            // 2. Drifting Gravity Crosshair
            let maxDrift: CGFloat = 46
            let dx = CGFloat(min(max(hud.flatOffsetX * 3.0, -1.0), 1.0)) * maxDrift
            let dy = CGFloat(min(max(hud.flatOffsetY * 3.0, -1.0), 1.0)) * maxDrift
            let mx = cx + dx
            let my = cy + dy

            let dynArm: CGFloat = 14
            var dynCross = Path()
            dynCross.move(to: CGPoint(x: mx - dynArm, y: my))
            dynCross.addLine(to: CGPoint(x: mx + dynArm, y: my))
            dynCross.move(to: CGPoint(x: mx, y: my - dynArm))
            dynCross.addLine(to: CGPoint(x: mx, y: my + dynArm))

            context.stroke(dynCross, with: .color(contrastUnderlay), style: underlayStyle)
            context.stroke(dynCross, with: .color(activeColor), style: strokeStyle)
        }
        .frame(width: 160, height: 160)
    }
}
