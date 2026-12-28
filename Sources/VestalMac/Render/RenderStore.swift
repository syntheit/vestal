#if os(macOS)
import AppKit
import SwiftUI
import VestalCore

// MARK: - Render store
//
// The render model as SwiftUI observes it: one `NodeHandle` per node, in a
// tree that mirrors the model's. A whole model and a patch take the same way:
// the handles of the old tree are matched with the new one's nodes by id, and
// only views whose own node changed are drawn again; rows that stay keep their
// views when others come, go or change places. Another view of the config gets
// handles of its own.
//
// The engine or `vestal screenshot` feeds it on the main actor:
//
//   let store = RenderStore { input in … }  clicks and keys come back here
//   store.apply(snapshot)                   a whole model
//   store.apply(patch)                      false: resync
//   RenderStageView(store: store)           draws it

/// One node on screen. Its view observes it; a node of the same id updates it
/// in place.
@MainActor
final class NodeHandle: ObservableObject, Identifiable {
    private static var serials = 0

    /// Stable for the life of the handle, for ForEach.
    let id: Int
    /// Bumped before a change that the node's view draws, which publishes it.
    @Published private var revision = 0
    private(set) var node: RenderNode
    private(set) var children: [NodeHandle]
    private(set) var spec: NodeSpec
    /// Whether something in it can be clicked.
    private(set) var holdsAction: Bool

    init(_ node: RenderNode) {
        Self.serials += 1
        id = Self.serials
        self.node = node
        children = node.children.map { NodeHandle($0) }
        spec = NodeSpec(node, hasBaseline: Self.hasBaseline(node, children))
        holdsAction = Self.holdsAction(children)
    }

    /// Makes it the handle of `node`. Children that are still there keep theirs.
    func update(to node: RenderNode) {
        guard node != self.node else { return }
        var kept = Dictionary(children.map { ($0.node.id, $0) }, uniquingKeysWith: { first, _ in first })
        let children = node.children.map { child in
            guard let handle = kept.removeValue(forKey: child.id) else { return NodeHandle(child) }
            handle.update(to: child)
            return handle
        }
        let spec = NodeSpec(node, hasBaseline: Self.hasBaseline(node, children)), holdsAction = Self.holdsAction(children)
        if !RenderDiff.sameOwnFields(node, self.node) || !children.elementsEqual(self.children, by: ===)
            || spec != self.spec || holdsAction != self.holdsAction {
            revision += 1
        }
        self.node = node
        self.children = children
        self.spec = spec
        self.holdsAction = holdsAction
    }

    private static func holdsAction(_ children: [NodeHandle]) -> Bool {
        children.contains { $0.node.action || $0.holdsAction }
    }

    /// A text has a first baseline, and so does a stack or grid holding
    /// one (layout rule 6); rings and drawings don't.
    private static func hasBaseline(_ node: RenderNode, _ children: [NodeHandle]) -> Bool {
        switch node.content {
        case .text, .unknown: return true
        case .stack, .grid: return children.contains { $0.spec.hasBaseline }
        default: return false
        }
    }
}

/// The popup being shown: its card width and its tree.
@MainActor
struct PopupState {
    var width: Double
    var handle: NodeHandle
}

@MainActor
public final class RenderStore: ObservableObject {
    /// The last model applied, with patches.
    public private(set) var snapshot: RenderSnapshot?
    @Published private(set) var root: NodeHandle?
    @Published private(set) var popup: PopupState?
    @Published private(set) var style = RenderStyle.default
    /// The theme for the library background, which follows data that
    /// `style` does not (see `setTheme`).
    @Published private(set) var background = RenderStyle.default.theme
    /// The pages and the current one (two or more), for the dots.
    @Published private(set) var pages: RenderPages?
    /// A change of page being drawn: the old page leaving while the new one
    /// comes in. Nil at rest.
    @Published private(set) var pageChange: PageChange?
    /// How far the current page is dragged by a swipe, in points.
    @Published var dragOffset: Double = 0
    /// 0 when a change of page begins, animated to 1 (`runChange`).
    @Published private(set) var pageProgress: Double = 1
    /// Whether changes of view are animated: the app turns it on while the
    /// dashboard is on screen, so the view a show opens on just appears.
    var pagesLive = false
    private var changeSerial = 0
    /// Clicks on `action` nodes (`invoke`), and `escape` for a click on the
    /// popup's scrim. Keys are the host's to send (the key monitor).
    public let send: (RenderInput) -> Void

    public init(send: @escaping (RenderInput) -> Void) {
        self.send = send
        IconFonts.register()
    }

    // MARK: Model

    /// Draws a whole model: theme, the view's tree and the popup.
    public func apply(_ snapshot: RenderSnapshot) {
        let previous = self.snapshot
        if previous?.theme != snapshot.theme { setTheme(snapshot.theme) }
        self.snapshot = snapshot
        if pages != snapshot.pages { pages = snapshot.pages }
        if let root, previous?.view == snapshot.view {
            root.update(to: snapshot.root)
        } else {
            let outgoing = root
            root = NodeHandle(snapshot.root)
            if let outgoing { beginChange(outgoing: outgoing, to: snapshot) }
        }
        if let popup, let new = snapshot.popup, popup.width == new.width {
            popup.handle.update(to: new.node)
        } else if popup != nil || snapshot.popup != nil {
            popup = snapshot.popup.map { PopupState(width: $0.width, handle: NodeHandle($0.node)) }
        }
    }

    /// Applies a patch; rows that come or go ease in and out over 0.3 s.
    /// Returns false, and draws nothing, when the patch doesn't follow the last
    /// applied `seq` (or names an unknown node): the caller should ask for a
    /// snapshot (`{"cmd": "snapshot"}`) and apply it.
    @discardableResult
    public func apply(_ patch: RenderPatch) -> Bool {
        guard var model = snapshot, patch.base == model.seq else { return false }
        do { for op in patch.ops { try model.apply(op) } } catch { return false }
        model.seq = patch.seq
        withAnimation(changesRows(patch) ? .easeInOut(duration: 0.3) : nil) { apply(model) }
        return true
    }

    // MARK: Page changes

    /// Starts drawing the move to `snapshot`'s view: from `outgoing`, the
    /// page that was on screen (still showing the drag offset it was left at).
    private func beginChange(outgoing: NodeHandle, to snapshot: RenderSnapshot) {
        let start = dragOffset
        dragOffset = 0
        guard pagesLive, let pages = snapshot.pages else { return }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let kind = PageMotion.kind(transition: pages.transition, direction: pages.direction, reduceMotion: reduce)
        guard kind != "none" else { return }
        changeSerial += 1
        let change = PageChange(serial: changeSerial, outgoing: outgoing, direction: pages.direction ?? 0, slides: kind == "slide",
                                startOffset: start, duration: kind == "slide" ? PageMotion.slideDuration : PageMotion.fadeDuration)
        pageProgress = 0
        pageChange = change
        DispatchQueue.main.asyncAfter(deadline: .now() + change.duration + 0.1) { [weak self] in
            guard let self, self.pageChange?.serial == change.serial else { return }
            self.pageChange = nil
            self.pageProgress = 1
        }
    }

    /// The stage drew the new page for the first time: animate its change.
    func runChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let change = self.pageChange else { return }
            withAnimation(.easeOut(duration: change.duration)) { self.pageProgress = 1 }
        }
    }

    /// The dashboard is leaving or arriving: nothing animates, and a swipe
    /// in progress is dropped.
    func stopPageAnimations() {
        pageChange = nil
        pageProgress = 1
        dragOffset = 0
    }

    private func setTheme(_ theme: RenderTheme) {
        // What a library background reads from a source changes every few
        // seconds (the load); it must not redraw the nodes, which only the
        // look of the theme does.
        if background != theme { background = theme }
        var rest = theme
        rest.backgroundParams = style.theme.backgroundParams
        if rest != style.theme || snapshot == nil {
            style = RenderStyle(theme)
        }
    }
}
#endif
