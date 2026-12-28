import Foundation

// MARK: - Render model: messages
//
// The snapshot, patch and interaction messages, as Swift values. The
// in-process API passes these directly; the socket protocol serializes
// exactly these.

/// The render model's protocol version.
public enum RenderProtocol {
    public static let version = 1
    public static let minor = 3
}

/// JSON coding for the render model: sorted keys, so output is deterministic.
public enum RenderJSON {
    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public static var decoder: JSONDecoder { JSONDecoder() }

    static func tree(_ value: some Encodable) -> AnyJSON? { (try? encoder.encode(value)).flatMap(AnyJSON.decode) }
}

/// An entry of the snapshot's `views` list.
public struct RenderViewInfo: Equatable, Sendable, Codable {
    public var name: String
    public var title: String?
    public var key: String?
}

/// `popup` in a snapshot: one popup at a time.
public struct RenderPopup: Equatable, Sendable, Codable {
    public var id: String
    public var width: Double
    public var node: RenderNode

    public init(id: String = "popup", width: Double = 520, node: RenderNode) {
        self.id = id
        self.width = width
        self.node = node
    }
}

/// One entry of `diagnostics`.
public struct RenderDiagnostic: Equatable, Sendable, Codable {
    public var id: String?
    public var field: String?
    public var severity: String
    public var code: String
    public var message: String
}

/// The whole model at one moment.
public struct RenderSnapshot: Equatable, Sendable, Codable {
    public var type: String = "snapshot"
    public var `protocol`: Int
    public var minor: Int
    public var seq: Int
    public var view: String
    public var views: [RenderViewInfo]
    /// The pages and the current one, when there are two or more.
    public var pages: RenderPages?
    public var visible: Bool
    public var theme: RenderTheme
    public var root: RenderNode
    public var popup: RenderPopup?
    public var diagnostics: [RenderDiagnostic]

    public init(seq: Int = 1, view: String = "main", views: [RenderViewInfo] = [], pages: RenderPages? = nil,
                visible: Bool = true, theme: RenderTheme = RenderTheme(), root: RenderNode, popup: RenderPopup? = nil,
                diagnostics: [RenderDiagnostic] = []) {
        self.protocol = RenderProtocol.version
        self.minor = RenderProtocol.minor
        self.seq = seq
        self.view = view
        self.views = views
        self.pages = pages
        self.visible = visible
        self.theme = theme
        self.root = root
        self.popup = popup
        self.diagnostics = diagnostics
    }

    private enum CodingKeys: String, CodingKey {
        case type, `protocol`, minor, seq, view, views, pages, visible, theme, root, popup, diagnostics
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "snapshot"
        self.protocol = try c.decodeIfPresent(Int.self, forKey: .protocol) ?? RenderProtocol.version
        minor = try c.decodeIfPresent(Int.self, forKey: .minor) ?? 0
        seq = try c.decodeIfPresent(Int.self, forKey: .seq) ?? 0
        view = try c.decodeIfPresent(String.self, forKey: .view) ?? "main"
        views = try c.decodeIfPresent([RenderViewInfo].self, forKey: .views) ?? []
        pages = try c.decodeIfPresent(RenderPages.self, forKey: .pages)
        visible = try c.decodeIfPresent(Bool.self, forKey: .visible) ?? true
        theme = try c.decodeIfPresent(RenderTheme.self, forKey: .theme) ?? RenderTheme()
        root = try c.decode(RenderNode.self, forKey: .root)
        popup = try c.decodeIfPresent(RenderPopup.self, forKey: .popup)
        diagnostics = try c.decodeIfPresent([RenderDiagnostic].self, forKey: .diagnostics) ?? []
    }

    // `popup: null` is written out, as in the protocol.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encode(self.protocol, forKey: .protocol)
        try c.encode(minor, forKey: .minor)
        try c.encode(seq, forKey: .seq)
        try c.encode(view, forKey: .view)
        try c.encode(views, forKey: .views)
        try c.encodeIfPresent(pages, forKey: .pages)
        try c.encode(visible, forKey: .visible)
        try c.encode(theme, forKey: .theme)
        try c.encode(root, forKey: .root)
        try c.encode(popup, forKey: .popup)
        try c.encode(diagnostics, forKey: .diagnostics)
    }
}

// MARK: - Patches

public enum RenderPatchOp: Equatable, Sendable, Codable {
    /// Swap the subtree whose root has `id`.
    case replace(id: String, node: RenderNode)
    /// A new root: a view switch or a reload.
    case root(node: RenderNode, view: String)
    case popup(RenderPopup?)
    case theme(RenderTheme)
    case diagnostics([RenderDiagnostic])
    /// An op this build doesn't know; ignored.
    case unknown(op: String)

    private enum CodingKeys: String, CodingKey { case op, id, node, view, popup, theme, diagnostics }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let op = try c.decode(String.self, forKey: .op)
        switch op {
        case "replace":
            self = .replace(id: try c.decode(String.self, forKey: .id), node: try c.decode(RenderNode.self, forKey: .node))
        case "root":
            self = .root(node: try c.decode(RenderNode.self, forKey: .node),
                         view: try c.decodeIfPresent(String.self, forKey: .view) ?? "main")
        case "popup":
            self = .popup(try c.decodeIfPresent(RenderPopup.self, forKey: .popup))
        case "theme":
            self = .theme(try c.decode(RenderTheme.self, forKey: .theme))
        case "diagnostics":
            self = .diagnostics(try c.decode([RenderDiagnostic].self, forKey: .diagnostics))
        default:
            self = .unknown(op: op)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .replace(let id, let node):
            try c.encode("replace", forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(node, forKey: .node)
        case .root(let node, let view):
            try c.encode("root", forKey: .op)
            try c.encode(node, forKey: .node)
            try c.encode(view, forKey: .view)
        case .popup(let popup):
            try c.encode("popup", forKey: .op)
            try c.encode(popup, forKey: .popup)
        case .theme(let theme):
            try c.encode("theme", forKey: .op)
            try c.encode(theme, forKey: .theme)
        case .diagnostics(let diagnostics):
            try c.encode("diagnostics", forKey: .op)
            try c.encode(diagnostics, forKey: .diagnostics)
        case .unknown(let op):
            try c.encode(op, forKey: .op)
        }
    }
}

public struct RenderPatch: Equatable, Sendable, Codable {
    public var type: String = "patch"
    public var `protocol`: Int
    public var seq: Int
    /// The `seq` this patch applies to.
    public var base: Int
    public var ops: [RenderPatchOp]

    public init(seq: Int, base: Int, ops: [RenderPatchOp]) {
        self.protocol = RenderProtocol.version
        self.seq = seq
        self.base = base
        self.ops = ops
    }

    private enum CodingKeys: String, CodingKey { case type, `protocol`, seq, base, ops }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "patch"
        self.protocol = try c.decodeIfPresent(Int.self, forKey: .protocol) ?? RenderProtocol.version
        seq = try c.decode(Int.self, forKey: .seq)
        base = try c.decode(Int.self, forKey: .base)
        ops = try c.decode([RenderPatchOp].self, forKey: .ops)
    }
}

public enum RenderPatchError: Error, Equatable, CustomStringConvertible {
    /// `base` isn't the last applied `seq`: ask for a fresh snapshot.
    case baseMismatch(expected: Int, got: Int)
    /// A `replace` names an id that isn't in the tree.
    case unknownId(String)

    public var description: String {
        switch self {
        case .baseMismatch(let expected, let got): return "patch base \(got) does not follow seq \(expected)"
        case .unknownId(let id): return "patch replaces unknown node \(id)"
        }
    }
}

extension RenderSnapshot {
    /// This snapshot with `patch` applied, ops in order. Throws when
    /// the patch doesn't follow this snapshot or names a missing node; the
    /// client then asks for a fresh snapshot.
    public func applying(_ patch: RenderPatch) throws -> RenderSnapshot {
        guard patch.base == seq else { throw RenderPatchError.baseMismatch(expected: seq, got: patch.base) }
        var next = self
        for op in patch.ops { try next.apply(op) }
        next.seq = patch.seq
        return next
    }

    /// Applies one op in place.
    public mutating func apply(_ op: RenderPatchOp) throws {
        switch op {
        case .replace(let id, let node):
            if root.replace(id: id, with: node) { return }
            if var popup, popup.node.replace(id: id, with: node) {
                self.popup = popup
                return
            }
            throw RenderPatchError.unknownId(id)
        case .root(let node, let view):
            root = node
            self.view = view
        case .popup(let popup):
            self.popup = popup
        case .theme(let theme):
            self.theme = theme
        case .diagnostics(let diagnostics):
            self.diagnostics = diagnostics
        case .unknown:
            break
        }
    }
}

// MARK: - Interaction

/// UI → core. The in-process UI hands these to the core; over the socket
/// they are `{"cmd": …}` lines.
public enum RenderInput: Equatable, Sendable, Codable {
    /// A click on a node with `action: true`.
    case invoke(id: String)
    /// A key press the UI didn't consume, in the hotkey grammar. `isRepeat`:
    /// the key is being held, and this is the keyboard's repeat of it.
    case key(String, isRepeat: Bool = false)
    /// The window went away on its own.
    case hide
    /// A UI-provided view switcher.
    case view(name: String)
    /// Go `step` pages on (+1) or back (-1), as a swipe does; nothing past
    /// an end unless `pages.wrap`.
    case page(step: Int)
    /// Resync: the UI wants a fresh snapshot.
    case snapshot

    private enum CodingKeys: String, CodingKey { case cmd, id, key, name, step, `repeat` }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .cmd) {
        case "invoke": self = .invoke(id: try c.decode(String.self, forKey: .id))
        case "key":
            self = .key(try c.decode(String.self, forKey: .key), isRepeat: try c.decodeIfPresent(Bool.self, forKey: .repeat) ?? false)
        case "hide": self = .hide
        case "view": self = .view(name: try c.decode(String.self, forKey: .name))
        case "page": self = .page(step: try c.decode(Int.self, forKey: .step))
        case "snapshot": self = .snapshot
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .cmd, in: c, debugDescription: "unknown cmd \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .invoke(let id):
            try c.encode("invoke", forKey: .cmd)
            try c.encode(id, forKey: .id)
        case .key(let key, let isRepeat):
            try c.encode("key", forKey: .cmd)
            try c.encode(key, forKey: .key)
            if isRepeat { try c.encode(true, forKey: .repeat) }
        case .hide:
            try c.encode("hide", forKey: .cmd)
        case .view(let name):
            try c.encode("view", forKey: .cmd)
            try c.encode(name, forKey: .name)
        case .page(let step):
            try c.encode("page", forKey: .cmd)
            try c.encode(step, forKey: .step)
        case .snapshot:
            try c.encode("snapshot", forKey: .cmd)
        }
    }
}

/// Core → UI, besides snapshots and patches: an effect the UI carries out.
public enum RenderEffect: Equatable, Sendable {
    /// Put text on the clipboard.
    case copy(String)
    /// An optional transient message; UIs may ignore it.
    case notify(level: String, text: String)
}
