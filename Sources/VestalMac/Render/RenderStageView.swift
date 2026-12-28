#if os(macOS)
import SwiftUI
import VestalCore

// MARK: - Stage
//
// The render model's window content, over whatever background the host
// draws (the aurora and blur in the app, the palette's `bg` offscreen): the
// view's root node, and while a popup is open the scrim and the popup's card.
// The card is the palette's `bg`, radius 14, with a 10% `text` stroke and a
// shadow. A click on the scrim is Esc, which the core turns into closing the
// popup.

public struct RenderStageView: View {
    @ObservedObject var store: RenderStore

    public init(store: RenderStore) {
        self.store = store
    }

    public var body: some View {
        StageLayout {
            if let change = store.pageChange {
                // The page leaving, while the new one comes in.
                let motion = PageMotion.layer(arriving: false, slides: change.slides, direction: change.direction,
                                              from: change.startOffset, progress: store.pageProgress, width: store.stageWidth)
                RenderNodeView(handle: change.outgoing, parentAxis: nil)
                    .offset(x: motion.offset)
                    .opacity(motion.opacity)
                    .allowsHitTesting(false)
                    .id(change.serial)
                    .onAppear { store.runChange(change.serial) }
                    .layoutValue(key: StageRoleKey.self, value: .root)
            }
            if let root = store.root {
                let motion = store.pageChange.map {
                    PageMotion.layer(arriving: true, slides: $0.slides, direction: $0.direction,
                                     progress: store.pageProgress, width: store.stageWidth)
                } ?? (offset: store.dragOffset, opacity: 1)
                RenderNodeView(handle: root, parentAxis: nil)
                    .offset(x: motion.offset)
                    .opacity(motion.opacity)
                    .layoutValue(key: StageRoleKey.self, value: .root)
            }
            if let popup = store.popup {
                store.style.color("scrim")
                    .contentShape(Rectangle())
                    .onTapGesture { store.send(.key("escape")) }
                    .transition(.opacity)
                    .layoutValue(key: StageRoleKey.self, value: .scrim)
                RenderNodeView(handle: popup.handle, parentAxis: nil)
                    // Content stays inside the rounded card, as on Linux.
                    .clipShape(RoundedRectangle(cornerRadius: PopupCard.radius))
                    // The shadow of the card alone: on the whole, text and bars cast theirs on it.
                    .background(PopupCard(style: store.style).shadow(color: .black.opacity(0.5), radius: 24, y: 12))
                    // A click inside the card that hits nothing is not Esc.
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    .layoutValue(key: StageRoleKey.self, value: .card(width: popup.width))
            }
        }
        .coordinateSpace(name: FrameCollector.space)
        .background {
            // Not part of the layout: the width pages slide by, and the dots
            // (under the popup's scrim).
            GeometryReader { proxy in
                Color.clear
                    .onAppear { store.stageWidth = Double(proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in store.stageWidth = Double(width) }
            }
            if let pages = store.pages, pages.showsDots {
                PageDots(pages: pages, style: store.style)
            }
        }
        // the original popup animation.
        .animation(.easeInOut(duration: 0.18), value: store.popup?.handle.id)
        .environment(\.renderStyle, store.style)
        .environment(\.renderSend, store.send)
    }
}

/// The popup card's chrome.
struct PopupCard: View {
    static let radius: CGFloat = 14
    let style: RenderStyle

    var body: some View {
        RoundedRectangle(cornerRadius: Self.radius)
            .fill(style.color("bg"))
            .stroke(style.color("text@0.1"), lineWidth: 1)
    }
}
#endif
