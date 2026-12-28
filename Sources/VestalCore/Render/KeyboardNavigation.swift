import Foundation

// MARK: - The dashboard from the keyboard
//
// `up`, `down` and `enter` pick and open a clickable node, and `?` lists the
// keys that work now. Only the session knows of either: a UI gets a node with
// a background and a popup like any other.

extension RenderSession {
    // MARK: Selection

    /// What `up` and `down` go through, in tree order: the clickable nodes of
    /// the open popup, else of the view. Of a table's row, its first cell.
    var selectable: [String] {
        var ids: [String] = [], rows: Set<String> = []
        for child in popupShows ? [popupChild].compactMap({ $0 }) : children {
            child.node?.walk { node in
                guard node.action else { return }
                if let row = child.actions[node.id]?.row, !rows.insert(row).inserted { return }
                ids.append(node.id)
            }
        }
        return ids
    }

    /// Selects the node before or after the selected one; without one, the
    /// last or the first.
    func select(_ step: Int) -> [RenderActionEffect] {
        let ids = selectable
        guard let first = step > 0 ? ids.first : ids.last else { return [] }
        let next = selected.flatMap(ids.firstIndex).map { ids[min(max($0 + step, 0), ids.count - 1)] } ?? first
        guard next != selected else { return [] }
        selected = next
        return [.selected(next)]
    }

    /// Marks the selected node, or every cell of the selected table row, in
    /// `root`, which is a copy: what the session keeps for the next render
    /// stays as it was.
    func markSelected(in root: inout RenderNode) {
        guard let selected else { return }
        let row = actions[selected]?.row
        for id in row == nil ? [selected] : actions.filter({ $0.value.row == row }).map(\.key) {
            guard var node = root.node(withId: id) else { continue }
            if node.background == nil { node.background = "accent@0.25" } else { node.border = RenderBorder(color: "accent", width: 1.5) }
            if node.radius == 0, !node.drawsRadius { node.radius = 4 }
            root.replace(id: id, with: node)
        }
    }

    // MARK: The list of keys

    /// The keys vestal binds itself, as the list names them. `up`, `down` and
    /// `enter` need something to select, and paging a page to go to.
    private static let ownKeys: KeyValuePairs = [
        "left": "Previous page", "right": "Next page", "tab": "Next page", "shift+tab": "Previous page",
        "up": "Select the one above", "down": "Select the one below", "enter": "Open the selected one",
        "escape": "Close the popup, or hide", "alt+i": "About vestal, and what fails", "?": "This list",
    ]

    /// Every key bound now, with what it does: the widgets' in tree order,
    /// then the view's, the global ones, the views' and vestal's own. Not
    /// those bound to an empty list, which are off.
    func keyList() -> [(key: String, label: String)] {
        let drawn = (popupChild?.keys ?? []) + children.flatMap(\.keys)
        let widgetKeys = self.widgetKeys
        let bound = drawn.compactMap { candidate in widgetKeys.first { $0.value == candidate.nodeId }?.key }
        let configured = (model.views[view]?.keys.keys.sorted() ?? []) + model.keys.keys.sorted() + viewInfos.compactMap(\.key).sorted()
        var seen: Set<String> = []
        return (bound + configured.map(RenderKeyMap.normalize) + Self.ownKeys.map(\.key)).compactMap { key in
            guard seen.insert(key).inserted, let binding = binding(for: key), binding.action != .array([]) else { return nil }
            if ["reserved", "tab", "page", "select", "help"].contains(binding.level) {
                return (key, Self.ownKeys.first { $0.key == key }?.value ?? "")
            }
            let hint = drawn.first { $0.nodeId == binding.id }?.hint ?? ""
            return (key, hint.isEmpty ? describe(binding.action) : hint)
        }
    }

    /// An action in a few words, its texts as `text` makes them (as written);
    /// of a list, its first.
    func describe(_ action: AnyJSON, _ text: (String) -> String = { $0 }) -> String {
        let members = (action.arrayValue?.first ?? action).objectValue ?? [:]
        if let name = members["view"]?.stringValue.map(text) { return "Show \(viewInfos.first { $0.name == name }?.title ?? name)" }
        if members["popup"] != nil { return "Open a popup" }
        guard let verb = WidgetValidator.actionKeys.first(where: { members[$0] != nil }), let value = members[verb] else { return "" }
        return ([verb] + (value.arrayValue ?? [value]).compactMap(\.stringValue).map(text)).joined(separator: " ")
    }

    /// The `?` popup: as many columns as keep it on a 720-point screen.
    func keysPopup() -> (json: String, width: Double) {
        var keys = keyList()
        let rows = max(1, Int(24 / model.scale)), room = rows * max(1, Int(4 / model.scale))
        if keys.count > room { keys[(room - 1)...] = [("…", "\(keys.count - room + 1) more")] }
        let columns = (keys.count + rows - 1) / rows, length = (keys.count + columns - 1) / columns
        let drawn = stride(from: 0, to: keys.count, by: length).map { start in
            let lines = keys[start..<min(start + length, keys.count)].map { key, label in
                """
                { "type": "row", "gap": 10, "width": "fill", "children": [
                  { "type": "text", "text": \(Self.literal(key)), "width": 76, "lines": 1, "style": { "size": 11, "font": "mono", "color": "accent" } },
                  { "type": "text", "text": \(Self.literal(label)), "width": "fill", "lines": 1, "style": { "size": 12 } } ] }
                """
            }
            return #"{ "type": "stack", "gap": 6, "width": "fill", "children": [\#(lines.joined(separator: ", "))] }"#
        }
        return (Self.builtInPopup("KEYS", #"{ "type": "row", "gap": 24, "align": "start", "width": "fill", "children": [\#(drawn.joined(separator: ", "))] }"#),
                300 * Double(columns) + 40)
    }
}
