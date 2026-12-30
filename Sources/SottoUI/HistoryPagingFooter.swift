import SwiftUI

/// Load older notes only when the footer reaches the visible list viewport.
public struct HistoryPagingFooter: View {
    private let viewport: CGRect
    private let canLoadMore: Bool
    private let action: () -> Void

    public init(viewport: CGRect, loading: Bool, canLoadMore: Bool, action: @escaping () -> Void) {
        self.viewport = viewport
        self.canLoadMore = canLoadMore && !loading
        self.action = action
    }

    public var body: some View {
        if canLoadMore {
            Button("Load earlier notes", action: action)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: Bool.self) { [viewport] geometry in
                    let frame = geometry.frame(in: .global)
                    return !frame.isEmpty && !viewport.isEmpty && frame.intersects(viewport)
                } action: { visible in
                    if visible { action() }
                }
        }
    }
}
