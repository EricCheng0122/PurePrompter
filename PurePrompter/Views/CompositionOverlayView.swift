import SwiftUI

/// Pure preview-only composition aids (Rule-of-Thirds grid + Douyin / Xiaohongshu platform safe-area guides).
/// Never baked into recorded video and never intercepts touch events.
struct CompositionOverlayView: View {
    let showGrid: Bool
    let safetyGuideMode: SafetyGuideMode

    private enum GuideConstants {
        static let douyinMinTopInset: CGFloat = 84
        static let douyinTopRatio: CGFloat = 0.115
        static let douyinMinBottomInset: CGFloat = 145
        static let douyinBottomRatio: CGFloat = 0.215
        static let douyinMinRightInset: CGFloat = 62
        static let douyinRightRatio: CGFloat = 0.175
        static let douyinMinLeftInset: CGFloat = 14
        static let douyinLeftRatio: CGFloat = 0.04

        static let xhsMinTopInset: CGFloat = 86
        static let xhsTopRatio: CGFloat = 0.12
        static let xhsMinBottomInset: CGFloat = 128
        static let xhsBottomRatio: CGFloat = 0.18
        static let xhsMinSideInset: CGFloat = 14
        static let xhsSideRatio: CGFloat = 0.04

        static let minSafeWidth: CGFloat = 40
        static let minSafeHeight: CGFloat = 80
        static let badgeInsetPadding: CGFloat = 6
    }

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
        // Align composition guides strictly to the true 9:16 recorded video frame (.resizeAspect)
        .aspectRatio(9.0 / 16.0, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            let topInset = max(GuideConstants.douyinMinTopInset, h * GuideConstants.douyinTopRatio)
            let bottomInset = max(GuideConstants.douyinMinBottomInset, h * GuideConstants.douyinBottomRatio)
            let rightInset = max(GuideConstants.douyinMinRightInset, w * GuideConstants.douyinRightRatio)
            let leftInset = max(GuideConstants.douyinMinLeftInset, w * GuideConstants.douyinLeftRatio)

            let safeRect = CGRect(
                x: leftInset,
                y: topInset,
                width: max(GuideConstants.minSafeWidth, w - leftInset - rightInset),
                height: max(GuideConstants.minSafeHeight, h - topInset - bottomInset)
            )

            ZStack(alignment: .topLeading) {
                // Dimmed danger zones (right engagement column & bottom caption/nav zone)
                Path { path in
                    path.addRect(CGRect(x: 0, y: 0, width: w, height: topInset))
                    path.addRect(CGRect(x: 0, y: h - bottomInset, width: w, height: bottomInset))
                    path.addRect(CGRect(x: w - rightInset, y: topInset, width: rightInset, height: max(0, h - topInset - bottomInset)))
                }
                .fill(Color.black.opacity(0.24))

                // Dashed safe-area boundary with top-leading anchored badge
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        Color.yellow.opacity(0.72),
                        style: StrokeStyle(lineWidth: 1.1, dash: [6, 4])
                    )
                    .overlay(alignment: .topLeading) {
                        Text("抖音安全区")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.yellow.opacity(0.9))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.5))
                            .clipShape(Capsule())
                            .padding(GuideConstants.badgeInsetPadding)
                    }
                    .frame(width: safeRect.width, height: safeRect.height)
                    .position(x: safeRect.midX, y: safeRect.midY)

                // Right column hint
                VStack(spacing: 14) {
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 24, height: 24)
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 20, height: 20)
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 20, height: 20)
                    Circle().stroke(Color.white.opacity(0.32), lineWidth: 1).frame(width: 20, height: 20)
                }
                .position(x: w - rightInset / 2.0, y: max(topInset + 64, h - bottomInset - 88))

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
            let topInset = max(GuideConstants.xhsMinTopInset, h * GuideConstants.xhsTopRatio)
            let bottomInset = max(GuideConstants.xhsMinBottomInset, h * GuideConstants.xhsBottomRatio)
            let sideInset = max(GuideConstants.xhsMinSideInset, w * GuideConstants.xhsSideRatio)

            let safeRect = CGRect(
                x: sideInset,
                y: topInset,
                width: max(GuideConstants.minSafeWidth, w - sideInset * 2),
                height: max(GuideConstants.minSafeHeight, h - topInset - bottomInset)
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

                // Full-screen video safe zone with top-leading anchored badge
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        Color.pink.opacity(0.75),
                        style: StrokeStyle(lineWidth: 1.1, dash: [6, 4])
                    )
                    .overlay(alignment: .topLeading) {
                        Text("小红书安全区 · 3:4 封面参考")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.pink.opacity(0.95))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Capsule())
                            .padding(GuideConstants.badgeInsetPadding)
                    }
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

                Text("底部标题 / 评论互动区")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.white.opacity(0.52))
                    .position(x: w / 2.0, y: h - bottomInset + 20)
            }
        }
    }
}

#Preview("Douyin + Grid") {
    CompositionOverlayView(showGrid: true, safetyGuideMode: .douyin)
        .background(Color.gray.opacity(0.35))
        .ignoresSafeArea()
}

#Preview("Xiaohongshu") {
    CompositionOverlayView(showGrid: false, safetyGuideMode: .xiaohongshu)
        .background(Color.gray.opacity(0.35))
        .ignoresSafeArea()
}
