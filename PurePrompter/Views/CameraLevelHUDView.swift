import SwiftUI

/// Pro dual-axis electronic spirit level HUD drawn with SwiftUI Canvas.
/// Subscribes strictly to `LevelHUDModel` (`hudState`, Equatable + 0.15° deadband deduplicated)
/// so stationary tripod shots cause ZERO redraws and `MainCameraView` never subscribes (Iron Rule #7).
struct CameraLevelHUDView: View {
    @ObservedObject var hudModel: LevelHUDModel
    let isRecording: Bool
    let isEnabled: Bool

    @State private var pulseScale: CGFloat = 1.0
    @State private var pulseGeneration: Int = 0

    private enum HUDConstants {
        static let recordingOpacity: Double = 0.28
        static let rollHideThresholdDeg: Double = 18.0
        static let rollFadeStartDeg: Double = 14.0
        static let rollFadeSpanDeg: Double = 4.0
        static let readoutMinRollDeg: Double = 0.5
        static let readoutMaxFilteredRollDeg: Double = 16.0

        static let horizonCanvasWidth: CGFloat = 240
        static let horizonCanvasHeight: CGFloat = 120
        static let outerInnerGap: CGFloat = 88
        static let outerTickLength: CGFloat = 18
        static let hollowRadius: CGFloat = 34
        static let dynamicOuterRadius: CGFloat = 82
        static let pitchSpan: CGFloat = 24
        static let pitchMaxDeg: Double = 20.0

        static let flatCanvasSize: CGFloat = 160
        static let flatArmLength: CGFloat = 14
        static let flatMaxDrift: CGFloat = 46
        static let flatDriftGain: Double = 3.0
    }

    private let cameraYellow = Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0) // #FFD60A
    private let idleWhite = Color.white.opacity(0.72)
    private let contrastUnderlay = Color.black.opacity(0.45)

    private var state: LevelHUDState {
        hudModel.hudState
    }

    /// Pure smart visibility curve exposed as `internal` for unit testing.
    /// Hides smoothly when user intentionally tilts > ±18° in horizon mode.
    static func smartVisibilityOpacity(
        for state: LevelHUDState,
        isEnabled: Bool,
        isRecording: Bool
    ) -> Double {
        guard isEnabled && state.isActive else { return 0.0 }
        let baseOpacity: Double = isRecording ? HUDConstants.recordingOpacity : 1.0
        if state.mode == .horizon {
            let absRoll = abs(state.filteredRollDeg)
            if absRoll > HUDConstants.rollHideThresholdDeg {
                return 0.0
            } else if absRoll > HUDConstants.rollFadeStartDeg {
                let fade = (HUDConstants.rollHideThresholdDeg - absRoll) / HUDConstants.rollFadeSpanDeg
                return baseOpacity * fade
            }
        }
        return baseOpacity
    }

    private var smartVisibilityOpacity: Double {
        Self.smartVisibilityOpacity(for: state, isEnabled: isEnabled, isRecording: isRecording)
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
                var fixedRefPath = Path()
                fixedRefPath.move(to: CGPoint(x: cx - HUDConstants.outerInnerGap - HUDConstants.outerTickLength, y: cy))
                fixedRefPath.addLine(to: CGPoint(x: cx - HUDConstants.outerInnerGap, y: cy))
                fixedRefPath.move(to: CGPoint(x: cx + HUDConstants.outerInnerGap, y: cy))
                fixedRefPath.addLine(to: CGPoint(x: cx + HUDConstants.outerInnerGap + HUDConstants.outerTickLength, y: cy))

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

                var rollLinePath = Path()
                rollLinePath.move(to: CGPoint(x: -HUDConstants.dynamicOuterRadius, y: 0))
                rollLinePath.addLine(to: CGPoint(x: -HUDConstants.hollowRadius, y: 0))
                rollLinePath.move(to: CGPoint(x: HUDConstants.hollowRadius, y: 0))
                rollLinePath.addLine(to: CGPoint(x: HUDConstants.dynamicOuterRadius, y: 0))

                rotatedCtx.stroke(rollLinePath, with: .color(contrastUnderlay), style: underlayStyle)
                rotatedCtx.stroke(
                    rollLinePath,
                    with: .color(rollColor),
                    style: StrokeStyle(lineWidth: hud.isRollLevel ? 1.75 : 1.35, lineCap: .round)
                )

                // 3. Minimalist Pitch center reference & drifting horizontal cursor (clamped smoothly to ±24pt)
                let clampedPitch = min(max(hud.pitchDegrees, -HUDConstants.pitchMaxDeg), HUDConstants.pitchMaxDeg)
                let pitchOffsetY = CGFloat(clampedPitch / HUDConstants.pitchMaxDeg) * HUDConstants.pitchSpan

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
            .frame(width: HUDConstants.horizonCanvasWidth, height: HUDConstants.horizonCanvasHeight)

            // Crisp monospaced roll readout (standby only when off-level)
            if !isRecording
                && !hud.isRollLevel
                && abs(hud.rollDegrees) >= HUDConstants.readoutMinRollDeg
                && abs(hud.filteredRollDeg) <= HUDConstants.readoutMaxFilteredRollDeg {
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
            var fixedCross = Path()
            fixedCross.move(to: CGPoint(x: cx - HUDConstants.flatArmLength, y: cy))
            fixedCross.addLine(to: CGPoint(x: cx + HUDConstants.flatArmLength, y: cy))
            fixedCross.move(to: CGPoint(x: cx, y: cy - HUDConstants.flatArmLength))
            fixedCross.addLine(to: CGPoint(x: cx, y: cy + HUDConstants.flatArmLength))
            context.stroke(fixedCross, with: .color(contrastUnderlay), style: underlayStyle)
            context.stroke(
                fixedCross,
                with: .color(locked ? cameraYellow : idleWhite.opacity(0.75)),
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
            )

            // 2. Drifting Gravity Crosshair
            let dx = CGFloat(min(max(hud.flatOffsetX * HUDConstants.flatDriftGain, -1.0), 1.0)) * HUDConstants.flatMaxDrift
            let dy = CGFloat(min(max(hud.flatOffsetY * HUDConstants.flatDriftGain, -1.0), 1.0)) * HUDConstants.flatMaxDrift
            let mx = cx + dx
            let my = cy + dy

            var dynCross = Path()
            dynCross.move(to: CGPoint(x: mx - HUDConstants.flatArmLength, y: my))
            dynCross.addLine(to: CGPoint(x: mx + HUDConstants.flatArmLength, y: my))
            dynCross.move(to: CGPoint(x: mx, y: my - HUDConstants.flatArmLength))
            dynCross.addLine(to: CGPoint(x: mx, y: my + HUDConstants.flatArmLength))

            context.stroke(dynCross, with: .color(contrastUnderlay), style: underlayStyle)
            context.stroke(dynCross, with: .color(activeColor), style: strokeStyle)
        }
        .frame(width: HUDConstants.flatCanvasSize, height: HUDConstants.flatCanvasSize)
    }
}

#Preview("Horizon Level HUD") {
    let model = LevelHUDModel()
    var previewState = LevelHUDState()
    previewState.mode = .horizon
    previewState.rollDegrees = 2.4
    previewState.filteredRollDeg = 2.4
    previewState.pitchDegrees = -4.0
    previewState.isActive = true
    model.hudState = previewState
    return CameraLevelHUDView(hudModel: model, isRecording: false, isEnabled: true)
        .frame(width: 300, height: 180)
        .background(Color.black)
}
