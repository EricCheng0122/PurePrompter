import SwiftUI

/// Apple Native Camera + iOS Liquid Glass visual primitives (Beta UI).
/// Keeps zero state/overhead so Iron Rule #7 (zero high-frequency MainCameraView redraws) is strictly preserved.
enum AppleNativeTheme {
    /// Signature Apple Camera yellow (#FFD60A)
    static let cameraYellow = Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0)
    /// Subtle specular top-to-bottom glass rim highlight
    static var glassSpecularRim: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.32),
                Color.white.opacity(0.10),
                Color.white.opacity(0.18)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static var warmGlassRim: LinearGradient {
        LinearGradient(
            colors: [
                cameraYellow.opacity(0.85),
                cameraYellow.opacity(0.35)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

struct LiquidGlassCapsuleModifier: ViewModifier {
    var tint: Color = Color.black.opacity(0.28)
    var isHighlighted: Bool = false
    var highlightColor: Color = AppleNativeTheme.cameraYellow

    func body(content: Content) -> some View {
        content
            .background(
                Capsule(style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Capsule(style: .continuous)
                            .fill(isHighlighted ? highlightColor.opacity(0.22) : tint)
                    )
            )
            .clipShape(Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isHighlighted
                            ? LinearGradient(
                                colors: [highlightColor.opacity(0.9), highlightColor.opacity(0.45)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            : AppleNativeTheme.glassSpecularRim,
                        lineWidth: isHighlighted ? 1.15 : 0.75
                    )
            )
            .shadow(color: Color.black.opacity(0.28), radius: 8, x: 0, y: 3)
    }
}

struct LiquidGlassCircleModifier: ViewModifier {
    var tint: Color = Color.black.opacity(0.28)
    var isHighlighted: Bool = false
    var highlightColor: Color = AppleNativeTheme.cameraYellow

    func body(content: Content) -> some View {
        content
            .background(
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Circle()
                            .fill(isHighlighted ? highlightColor : tint)
                    )
            )
            .clipShape(Circle())
            .overlay(
                Circle()
                    .strokeBorder(
                        isHighlighted
                            ? LinearGradient(
                                colors: [Color.white.opacity(0.5), highlightColor.opacity(0.4)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            : AppleNativeTheme.glassSpecularRim,
                        lineWidth: 0.8
                    )
            )
            .shadow(color: Color.black.opacity(0.32), radius: 8, x: 0, y: 3)
    }
}

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 20
    var tint: Color = Color.black.opacity(0.34)
    var strokeColor: Color? = nil

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(tint)
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        strokeColor.map { c in
                            LinearGradient(
                                colors: [c.opacity(0.85), c.opacity(0.35)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        } ?? AppleNativeTheme.glassSpecularRim,
                        lineWidth: 0.85
                    )
            )
            .shadow(color: Color.black.opacity(0.30), radius: 12, x: 0, y: 4)
    }
}

extension View {
    func liquidGlassCapsule(
        tint: Color = Color.black.opacity(0.28),
        isHighlighted: Bool = false,
        highlightColor: Color = AppleNativeTheme.cameraYellow
    ) -> some View {
        modifier(LiquidGlassCapsuleModifier(tint: tint, isHighlighted: isHighlighted, highlightColor: highlightColor))
    }

    func liquidGlassCircle(
        tint: Color = Color.black.opacity(0.28),
        isHighlighted: Bool = false,
        highlightColor: Color = AppleNativeTheme.cameraYellow
    ) -> some View {
        modifier(LiquidGlassCircleModifier(tint: tint, isHighlighted: isHighlighted, highlightColor: highlightColor))
    }

    func liquidGlassCard(
        cornerRadius: CGFloat = 20,
        tint: Color = Color.black.opacity(0.34),
        strokeColor: Color? = nil
    ) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, tint: tint, strokeColor: strokeColor))
    }
}
