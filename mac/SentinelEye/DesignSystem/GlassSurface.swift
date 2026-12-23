// Glass surface metadata and SwiftUI helper respecting Reduce Transparency.

import SentinelCore
import SwiftUI

public struct GlassSurfaceMetadata: Equatable, Sendable {
    public let name: String
    public let accessibilityIdentifier: String
    public let opaqueFallback: Bool
    public let fallbackColor: DesignColor

    private static let lightFallback = DesignColor(
        r: 0xf5 / 255.0,
        g: 0xf5 / 255.0,
        b: 0xf7 / 255.0,
        a: 1.0
    )

    public init(name: String, reduceTransparency: Bool, isDark: Bool) {
        self.name = name
        self.accessibilityIdentifier = "glass.\(name)"
        self.opaqueFallback = reduceTransparency
        self.fallbackColor = isDark ? DesignTokens.graphitePanel : Self.lightFallback
    }
}

public struct GlassSurface<Content: View>: View {
    private let name: String
    private let cornerRadius: CGFloat
    private let content: Content

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(
        name: String,
        cornerRadius: CGFloat = DesignTokens.Radius.lg,
        @ViewBuilder content: () -> Content
    ) {
        self.name = name
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    public var body: some View {
        let metadata = GlassSurfaceMetadata(
            name: name,
            reduceTransparency: reduceTransparency,
            isDark: colorScheme == .dark
        )
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if metadata.opaqueFallback {
                    shape.fill(Color(designColor: metadata.fallbackColor))
                } else {
                    shape.fill(.ultraThinMaterial)
                }
            }
            .clipShape(shape)
            // Without a container of its own the identifier would replace that of every control inside.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(metadata.accessibilityIdentifier)
    }
}

public extension View {
    func glassSurface(
        name: String,
        cornerRadius: CGFloat = DesignTokens.Radius.lg
    ) -> some View {
        GlassSurface(name: name, cornerRadius: cornerRadius) {
            self
        }
    }
}
