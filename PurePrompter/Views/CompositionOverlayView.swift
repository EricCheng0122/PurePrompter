import SwiftUI

/// Pure preview-only composition aids (Rule-of-Thirds grid + Douyin / Xiaohongshu platform safe-area guides).
/// Never baked into recorded video and never intercepts touch events.
struct CompositionOverlayView: View {
    let showGrid: Bool
    let safetyGuideMode: SafetyGuideMode

    var body: some View {
        ZStack {
            if showGrid {
                ruleOfThirdsGrid
            }

            switch safetyGuideMode {
            case .none:
                EmptyView()
            case .douyin:
                douyinSafetyGuide
            case .xiaohongshu:
                xiaohongshuSafetyGuide
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - Classic Rule-of-Thirds Grid
    private var ruleOfThirdsGrid: some View {
        Canvas { context, size in
            var path = Path()
            let x1 = size.width / 3.0
            let x2 = size.width * 2.0 / 3.0
            let y1 = size.height / 3.0
            let y2 = size.height * 2.0 / 3.0

            path.move(to: CGPoint(x: x1, y: 0))
            path.addLine(to: CGPoint(x: x1, y: size.height))
            path.move(to: CGPoint(x: x2, y: 0))
            path.addLine(to: CGPoint(x: x2, y: size.height))

            path.move(to: CGPoint(x: 0, y: y1))
            path.addLine(to: CGPoint(x: size.width, y: y1))
            path.move(to: CGPoint(x: 0, y: y2))
            path.addLine(to: CGPoint(x: size.width, y: y2))

            // Subtle dark underlay for visibility against bright backgrounds, followed by crisp hairline
            context.stroke(path, with: .color(.black.opacity(0.22)), lineWidth: 1.4)
            context.stroke(path, with: .color(.white.opacity(0.32)), lineWidth: 0.65)
        }
    }

    // MARK: - Douyin 9:16 Safe Area Guide
    /// Marks right-side engagement stack (avatar/like/comment/favorite/share) and bottom caption/audio bar.
    private var douyinSafetyGuide: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let topInset = max(84, h * 0.115)
            let bottomInset = max(145, h * 0.215)
            let rightInset = max(62, w * 0.175)
            let leftInset = max(14, w * 0.04)

            let safeRect = CGRect(
                x: leftInset,
                y: topInset,
                width: max(40, w - leftInset - rightInset),
                height: max(80, h - topInset - bottomInset)
            )

            ZStack(alignment: .topLeading) {
                // Dimmed danger zones (right engagement column & bottom caption/nav zone)
                Path { path in
                    path.addRect(CGRect(x: 0, y: 0, width: w, height: topInset))
                    path.addRect(CGRect(x: 0, y: h - bottomInset, width: w, height: bottomInset))
                    path.addRect(CGRect(x: w - rightInset, y: topInset, width: rightInset, height: h - topInset - bottomInset))
                }
                .fill(Color.black.opacity(0.24))

                // Dashed safe-area boundary
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        Color.yellow.opacity(0.72),
                        style: StrokeStyle(lineWidth: 1.1, dash: [6, 4])
                    )
                    .frame(width: safeRect.width, height: safeRect.height)
                    .position(x: safeRect.midX, y: safeRect.midY)

                // Safe-area label tag
                Text("抖音安全区")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.yellow.opacity(0.9))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.5))
                    .clipShape(Capsule())
                    .position(x: safeRect.minX + 38, y: safeRect.minY + 14)

                // Right column hint
                VStack(spacing: 14) {
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 24, height: 24)
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 20, height: 20)
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 20, height: 20)
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 20, height: 20)
                }
                .position(x: w - rightInset / 2.0, y: h - bottomInset - 88)

                // Bottom caption obstruction label
                Text("文案 / 进度条遮挡区")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.52))
                    .position(x: w / 2.0, y: h - bottomInset + 20)
            }
        }
    }

    // MARK: - Xiaohongshu Vertical & 3:4 Feed Safe Area Guide
    /// Marks top navigation bar, bottom interaction bar, and centered 3:4 cover crop guide.
    private var xiaohongshuSafetyGuide: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let topInset = max(86, h * 0.12)
            let bottomInset = max(128, h * 0.18)
            let sideInset = max(14, w * 0.04)

            let safeRect = CGRect(
                x: sideInset,
                y: topInset,
                width: max(40, w - sideInset * 2),
                height: max(80, h - topInset - bottomInset)
            )

            // Centered 3:4 cover frame guide (common Xiaohongshu feed crop)
            let coverHeight = min(safeRect.height, w * (4.0 / 3.0))
            let coverWidth = coverHeight * (3.0 / 4.0)

            ZStack(alignment: .topLeading) {
                Path { path in
                    path.addRect(CGRect(x: 0, y: 0, width: w, height: topInset))
                    path.addRect(CGRect(x: 0, y: h - bottomInset, width: w, height: bottomInset))
                }
                .fill(Color.black.opacity(0.24))

                // Full-screen video safe zone
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        Color.pink.opacity(0.75),
                        style: StrokeStyle(lineWidth: 1.1, dash: [6, 4])
                    )
                    .frame(width: safeRect.width, height: safeRect.height)
                    .position(x: safeRect.midX, y: safeRect.midY)

                // Subtle 3:4 cover crop reference lines
                Rectangle()
                    .stroke(
                        Color.white.opacity(0.38),
                        style: StrokeStyle(lineWidth: 0.9, dash: [4, 4])
                    )
                    .frame(width: coverWidth, height: coverHeight)
                    .position(x: w / 2.0, y: safeRect.midY)

                Text("小红书安全区 · 3:4 封面参考")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.pink.opacity(0.95))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .position(x: safeRect.minX + 74, y: safeRect.minY + 14)

                Text("底部标题 / 评论互动区")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.52))
                    .position(x: w / 2.0, y: h - bottomInset + 20)
            }
        }
    }
}
