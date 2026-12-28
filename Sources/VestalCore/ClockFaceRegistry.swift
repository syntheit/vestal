import Foundation

// MARK: - Clock faces
//
// The `face` parameter of the `clock` preset picks one of these bodies at
// expansion time (TemplateDefinition.variants), so a face is an ordinary
// widget tree built from the primitives, with the clock's parameters bound
// as `$hour12`, `$worldClocks`, `$seconds`, `$date`, … plus these variables
// that every face declares (`vars(seconds:)`):
//
//   $h12     whether times show AM/PM (`hour12`, with "auto" resolved)
//   $secs    whether seconds show (`seconds`, null meaning the face's default)
//   $dm      the date line: full, words or none (`date`, "auto" resolved)
//   $clocks  the world clocks that apply (not the local zone, a known zone)
//
// To add a face, append a `Face` to `registry`: its JSON body is a widget
// using those variables, with `pair` where compact (`theme.density`) differs:
// about two thirds the size, and the date and world clocks on one line. A face
// the renderers draw themselves (analog, flip, ring) registers the same way,
// with its own node type in the body.
//
// Faces name their family as `"display, <default>"`: the theme's `display`
// font when it sets one, else the face's own family from Resources/fonts.

public enum ClockFaces {
    public struct Face: Sendable {
        public let name: String
        public let summary: String
        /// The widget as JSON text.
        let body: String
    }

    /// The face a clock without `face` draws.
    public static let defaultFace = "mono"

    /// In the order the docs list them.
    public static let registry: [Face] = [
        Face(name: "mono", summary: "Local time in ultralight mono with seconds, the date, then world clocks. The default.", body: mono),
        Face(name: "thin", summary: "Huge hairline hours and minutes (Inter Tight), the date in spaced capitals.", body: thin),
        Face(name: "stacked", summary: "Hours over minutes (Space Grotesk), the minutes in an accent color; date, a seconds bar and world clocks in a column beside.", body: stacked),
        Face(name: "serif", summary: "An editorial serif time (Instrument Serif) with the date written out in words.", body: serif),
        Face(name: "condensed", summary: "Narrow tall numerals (Big Shoulders Display) with the seconds beside the minutes.", body: condensed),
        Face(name: "rounded", summary: "Light rounded numerals (Nunito); world clocks as pills with a sun or moon.", body: rounded),
        Face(name: "breathe", summary: "Hours and minutes (Manrope) with a colon that fades in and out.", body: breathe),
        Face(name: "analog", summary: "A round dial the UI draws and runs (clockAnalog): hands, optional ticks, numerals and a date window; seconds \"step\" or \"sweep\".", body: analog),
        Face(name: "flip", summary: "Split-flap tiles that fold over when a digit changes (clockFlip), with the date and am or pm under them.", body: flip),
        Face(name: "ring", summary: "The time inside a ring that fills across the day or the working hours (clockRing).", body: ring),
        Face(name: "matrix", summary: "A 5 by 7 dot grid or seven-segment digits the UI draws, unlit cells faintly visible (clockMatrix); cells \"dots\" or \"segments\", color for the lit cells.", body: matrix),
    ]

    public static var names: [String] { registry.map(\.name) }

    /// The widget bodies by face, at one density.
    static func bodies(compact: Bool) -> [String: AnyJSON] {
        var result: [String: AnyJSON] = [:]
        for face in registry {
            if case .success(let tree) = AnyJSON.parse(Data(face.body.utf8)) { result[face.name] = DefaultPresets.resolved(tree, compact: compact) }
        }
        return result
    }

    // MARK: Pieces

    /// The `vars` every face declares. `seconds` is the face's own default
    /// for the `seconds` parameter.
    static func vars(seconds: Bool) -> String {
        """
        {
          "h12": "if $hour12 == \\"auto\\" then uses_12h else $hour12 end",
          "secs": "if $seconds == null then \(seconds) else $seconds != false and $seconds != \\"none\\" end",
          "dm": "if $date == \\"auto\\" then \\"full\\" else $date end",
          "clocks": "$worldClocks | map(select(.label != null and .tz != null and .tz != $tz and (.tz | tz_valid))) | uniq_by(.label)"
        }
        """
    }

    /// A time of day, 12 or 24 hour, with seconds when `$secs` says so.
    /// `ampm` puts the AM/PM marker in the 12 hour form.
    static func clockText(ampm: Bool = false) -> String {
        let a = ampm ? " a" : ""
        return "{{ now | fmt_time(if $h12 then (if $secs then \\\"h:mm:ss\(a)\\\" else \\\"h:mm\(a)\\\" end) "
            + "else (if $secs then \\\"HH:mm:ss\\\" else \\\"HH:mm\\\" end) end) }}"
    }

    /// A `text` widget. `size` and `tracking` are JSON (a number or an
    /// `{"expr"}`), `color` a palette name or JSON, `extra` more members.
    static func text(_ text: String, size: String, weight: String? = nil, font: String? = nil, color: String? = nil,
                             tracking: String? = nil, textCase: String? = nil, when: String? = nil, extra: String = "") -> String {
        var style = ["\"size\": \(size)"]
        if let weight { style.append("\"weight\": \"\(weight)\"") }
        if let font { style.append("\"font\": \"\(font)\"") }
        if let color { style.append("\"color\": \(color.hasPrefix("{") ? color : "\"\(color)\"")") }
        if let tracking { style.append("\"tracking\": \(tracking)") }
        if let textCase { style.append("\"case\": \"\(textCase)\"") }
        let condition = when.map { ", \"when\": \"\($0.replacingOccurrences(of: "\"", with: "\\\""))\"" } ?? ""
        return "{ \"type\": \"text\", \"text\": \"\(text)\"\(condition)\(extra), \"style\": { \(style.joined(separator: ", ")) } }"
    }

    /// The comfortable and the compact value of something (`theme.density`), as
    /// JSON; "null" leaves it out (`DefaultPresets.resolved`).
    static func pair(_ comfortable: Any, _ compact: Any) -> String { "{ \"density\": [\(comfortable), \(compact)] }" }

    /// `{"expr": "$size // <default>"}`: the `size` parameter or the face's.
    static func sized(_ comfortable: Int, _ compact: Int, scale: Double? = nil) -> String {
        func expr(_ fallback: Int) -> String { scale.map { "\"\($0) * ($size // \(fallback))\"" } ?? "\"$size // \(fallback)\"" }
        return "{ \"expr\": \(pair(expr(comfortable), expr(compact))) }"
    }

    /// The date line in the locale's form (`Sunday, September 27, 2026`).
    static let fullDate = "{{ now | fmt_localized(\\\"EEEEMMMMdy\\\") }}"

    /// The same without the year, for the faces that are not the original ones.
    static let shortDate = "{{ now | fmt_localized(\\\"EEEEMMMMd\\\") }}"

    /// `date: "words"`: "It is Sunday, the twenty-seventh of September".
    static let wordsDate = "It is {{ now | fmt_localized(\\\"EEEE\\\") }}, the {{ $dayWords }} of {{ now | fmt_localized(\\\"MMMM\\\") }}"

    /// `$dayWords`: the day of the month as an ordinal word.
    static let dayWordsVar = "[\\\"\\\", \\\"first\\\", \\\"second\\\", \\\"third\\\", \\\"fourth\\\", \\\"fifth\\\", \\\"sixth\\\", \\\"seventh\\\", "
        + "\\\"eighth\\\", \\\"ninth\\\", \\\"tenth\\\", \\\"eleventh\\\", \\\"twelfth\\\", \\\"thirteenth\\\", \\\"fourteenth\\\", \\\"fifteenth\\\", "
        + "\\\"sixteenth\\\", \\\"seventeenth\\\", \\\"eighteenth\\\", \\\"nineteenth\\\", \\\"twentieth\\\"] as $o | "
        + "(now | fmt_time(\\\"d\\\") | tonumber) as $d | if $d <= 20 then $o[$d] elif $d == 30 then \\\"thirtieth\\\" "
        + "elif $d == 31 then \\\"thirty-first\\\" else \\\"twenty-\\\" + $o[$d - 20] end"

    /// The ISO 8601 week of the local date: the week of that week's Thursday.
    static let isoWeek = "(now | fmt_time(\\\"yyyy\\\") | tonumber) as $y | (now | fmt_time(\\\"D\\\") | tonumber) as $doy | "
        + "(((now | fmt_time(\\\"e\\\") | tonumber) + 5) % 7 + 1) as $wd | "
        + "def days($y): if ($y % 4 == 0 and ($y % 100 != 0 or $y % 400 == 0)) then 366 else 365 end; "
        + "($doy + 4 - $wd) as $th | "
        + "if $th < 1 then (($th + days($y - 1)) / 7 | ceil) elif $th > days($y) then 1 else ($th / 7 | ceil) end"

    /// The world clocks as a list; `row` is one item's widget.
    static func world(direction: String, gap: String, spaceBefore: String, id: String? = nil, when: String? = nil, row: String) -> String {
        let ident = id.map { "\"id\": \"\($0)\", " } ?? ""
        let condition = when.map { "\"when\": \"\($0)\", " } ?? ""
        return """
        { "type": "list", \(ident)\(condition)"spaceBefore": \(spaceBefore), "direction": "\(direction)", "gap": \(gap),
          "items": "$clocks", "rowId": ".label",
          "empty": { "type": "spacer", "height": 0 },
          "row": \(row) }
        """
    }

    /// A world clock's time of day (`$item.tz`), in `style`.
    static func zoneTime(_ style: String) -> String {
        "{ \"type\": \"text\", \"text\": \"{{ now | fmt_time(if $h12 then \\\"h:mm a\\\" else \\\"HH:mm\\\" end; $item.tz) }}\", \"style\": \(style) }"
    }

    /// The world clocks as a row of labels and times.
    static func worldTimes(gap: String, spaceBefore: String, size: String, itemGap: Int = 4, font: String? = nil,
                           id: String? = nil, when: String? = nil) -> String {
        world(direction: "row", gap: gap, spaceBefore: spaceBefore, id: id, when: when, row: """
        { "type": "row", "gap": \(itemGap), "children": [
          \(text("{{ .label }}", size: size, weight: "semibold", font: font, color: "dim")),
          \(zoneTime("{ \"size\": \(size), \"font\": \"\(font ?? "mono")\", \"color\": \"subtle\" }"))
        ] }
        """)
    }

    /// What is under the time: the date, then `worlds`. Compact, whose numbers
    /// the other arguments are: both on one line, or more than three world
    /// clocks on a second.
    static func footer(date: String, worlds: String, spaceBefore: Int? = nil, size: Int, labelFont: String? = nil, timeFont: String,
                       upper: Bool = false, tracking: String? = nil) -> String {
        func compactWorlds(_ when: String) -> String {
            """
            { "type": "list", "direction": "row", "gap": 12, "align": "baseline", "when": "\(when)", "items": "$clocks", "rowId": ".label",
              "row": { "type": "row", "gap": 4, "align": "baseline", "children": [
                \(text("{{ .label }}", size: "\(size)", weight: "semibold", font: labelFont, color: "dim", tracking: tracking,
                       textCase: upper ? "upper" : nil)),
                \(zoneTime("{ \"size\": \(size), \"font\": \"\(timeFont)\", \"color\": \"subtle\"\(tracking.map { ", \"tracking\": \($0)" } ?? "") }"))
              ] } }
            """
        }
        let line = """
        { "type": "row", "gap": 16, "align": "baseline"\(spaceBefore.map { ", \"spaceBefore\": \($0)" } ?? ""),
          "when": "$dm != \\"none\\" or ($clocks | length) > 0",
          "children": [ \(date), \(compactWorlds("$clocks | length > 0 and length <= 3")) ] }
        """
        return pair(date, line) + ", " + pair(worlds, compactWorlds("$clocks | length > 3"))
    }

    // MARK: Faces

    /// Today's clock, node for node.
    static let mono = """
    {
      "type": "stack", "gap": \(pair(4, 2)), "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: true)),
      "children": [
        \(text(clockText(ampm: true), size: sized(56, 38), weight: "ultralight", font: "display, mono")),
        \(footer(date: text(fullDate, size: pair(15, 13), font: "rounded", color: "subtle", when: "$dm != \"none\""),
                 worlds: worldTimes(gap: "16", spaceBefore: "10", size: "11"), size: 11, timeFont: "mono"))
      ]
    }
    """

    static let thin = """
    {
      "type": "stack", "gap": 0, "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: false)),
      "children": [
        { "type": "row", "gap": 0, "align": "start", "children": [
          \(text(clockText(), size: sized(168, 112), weight: "ultralight", font: "display, Inter Tight", tracking: sized(168, 112, scale: -0.035))),
          \(text("{{ now | fmt_time(\\\"a\\\") }}", size: pair(24, 16), weight: "light", font: "display, Inter Tight", color: "subtle",
                 tracking: pair(2.4, 1.6), when: "$h12", extra: ", \"padding\": \(pair("[20, 0, 0, 12]", "[13, 0, 0, 8]"))"))
        ] },
        \(footer(date: text("{{ now | fmt_localized(\\\"EEEEMMMMd\\\") }}", size: pair(14, 10), weight: "light", font: "sans", color: "subtle",
                            tracking: pair(4.5, 3), textCase: "upper", when: "$dm != \"none\"", extra: ", \"spaceBefore\": \(pair(16, "null"))"),
                 worlds: worldTimes(gap: "24", spaceBefore: "20", size: "12", itemGap: 5, font: "sans"),
                 spaceBefore: 8, size: 10, labelFont: "sans", timeFont: "sans"))
      ]
    }
    """

    static let stacked = """
    {
      "type": "row", "gap": \(pair(26, 18)), "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: false)),
      "children": [
        { "type": "stack", "gap": \(pair(-34, -23)), "align": "end", "children": [
          \(text("{{ now | fmt_time(if $h12 then \\\"h\\\" else \\\"HH\\\" end) }}", size: sized(128, 85), weight: "light",
                 font: "display, Space Grotesk", tracking: sized(128, 85, scale: -0.045))),
          \(text("{{ now | fmt_time(\\\"mm\\\") }}", size: sized(128, 85), weight: "light", font: "display, Space Grotesk",
                 color: "{ \"expr\": \"$minutesColor\" }", tracking: sized(128, 85, scale: -0.045)))
        ] },
        { "type": "divider", "axis": "v", "height": \(pair(112, 75)), "thickness": 1, "color": "text@0.14" },
        { "type": "stack", "gap": \(pair(6, 3)), "align": "start", "minWidth": \(pair(160, 110)), "children": [
          \(text("{{ now | fmt_localized(\\\"EEEE\\\") }}", size: pair(18, 13), weight: "semibold", font: "sans", when: "$dm != \"none\"")),
          \(text("{{ now | fmt_localized(\\\"dMMMM\\\") }}", size: pair(15, 11), font: "sans", color: "subtle", when: "$dm != \"none\"")),
          \(text("{{ now | fmt_time(\\\"a\\\") }}", size: pair(11, 9), weight: "semibold", font: "sans", color: "dim", tracking: pair(1.5, 1), when: "$h12")),
          { "type": "progress", "when": "$secondsBar", "height": \(pair(3, 2)), "width": \(pair(120, 80)), "spaceBefore": \(pair(8, 4)),
            "value": "((now | fmt_time(\\"s\\") | tonumber) + 1) / 60 * 100", "text": "", "color": "accent" },
          \(world(direction: "column", gap: pair(5, 3), spaceBefore: pair(6, 3), row: """
          { "type": "row", "gap": \(pair(6, 5)), "children": [
            { "type": "text", "width": \(pair(34, 26)), "text": "{{ .label }}", "style": { "size": \(pair(12, 10)), "weight": "semibold", "font": "sans", "color": "dim" } },
            \(zoneTime("{ \"size\": \(pair(12, 10)), \"font\": \"sans\", \"color\": \"subtle\" }"))
          ] }
          """))
        ] }
      ]
    }
    """

    static let serif = """
    {
      "type": "stack", "gap": \(pair(8, 4)), "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: false)),
      "children": [
        { "type": "row", "gap": \(pair(10, 7)), "align": "baseline", "children": [
          \(text(clockText(), size: sized(136, 90), weight: "regular", font: "display, Instrument Serif", tracking: sized(136, 90, scale: -0.015))),
          \(text("{{ now | fmt_time(\\\"a\\\") | ascii_downcase }}", size: pair(46, 30), weight: "regular", font: "display, Instrument Serif",
                 color: "subtle", when: "$h12"))
        ] },
        \(footer(date: """
        { "type": "switch", "on": "$dm", "vars": { "dayWords": "\(dayWordsVar)" },
          "default": \(text(shortDate, size: pair(24, 16), weight: "regular", font: "display, Instrument Serif", color: "subtle")),
          "cases": { "none": { "type": "spacer", "height": 0 },
                     "words": \(text(wordsDate, size: pair(24, 16), weight: "regular", font: "display, Instrument Serif", color: "subtle")) } }
        """, worlds: world(direction: "row", gap: "26", spaceBefore: "18", row: """
        { "type": "row", "gap": 7, "children": [
          \(text("{{ .label }}", size: "17", weight: "regular", font: "display, Instrument Serif", color: "subtle")),
          \(zoneTime("{ \"size\": 17, \"weight\": \"regular\", \"font\": \"display, Instrument Serif\" }"))
        ] }
        """), spaceBefore: 6, size: 12, labelFont: "display, Instrument Serif", timeFont: "display, Instrument Serif"))
      ]
    }
    """

    static let condensed = """
    {
      "type": "stack", "gap": 0, "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: true)),
      "children": [
        { "type": "row", "gap": \(pair(12, 8)), "align": "end", "children": [
          \(text("{{ now | fmt_time(if $h12 then \\\"h:mm\\\" else \\\"HH:mm\\\" end) }}", size: sized(212, 140), weight: "thin",
                 font: "display, Big Shoulders Display", tracking: pair(-1, -0.7))),
          { "type": "stack", "gap": \(pair(6, 4)), "align": "start", "padding": [0, 0, \(pair(8, 5)), 0], "children": [
            \(text("{{ now | fmt_time(\\\"ss\\\") }}", size: pair(46, 30), weight: "thin", font: "display, Big Shoulders Display", color: "subtle",
                   when: "$secs")),
            \(text("{{ now | fmt_time(\\\"a\\\") }}", size: pair(18, 12), weight: "semibold", font: "display, Big Shoulders Display", color: "subtle",
                   tracking: pair(2.5, 1.7), when: "$h12"))
          ] }
        ] },
        \(footer(date: text("{{ now | fmt_time(\\\"EEE dd MMM\\\") }} · week {{ $week }}", size: pair(17, 12), weight: "semibold",
                            font: "display, Big Shoulders Display", color: "subtle", tracking: pair(5.1, 3.4), textCase: "upper",
                            when: "$dm != \"none\"", extra: ", \"spaceBefore\": \(pair(18, "null")), \"vars\": { \"week\": \"\(isoWeek)\" }"),
                 worlds: world(direction: "row", gap: "26", spaceBefore: "12", row: """
        { "type": "row", "gap": 6, "children": [
          \(text("{{ .label }}", size: "16", weight: "semibold", font: "display, Big Shoulders Display", tracking: "1.9", textCase: "upper")),
          \(zoneTime("{ \"size\": 16, \"weight\": \"regular\", \"font\": \"display, Big Shoulders Display\", \"tracking\": 1.9 }"))
        ] }
        """), spaceBefore: 8, size: 11, labelFont: "display, Big Shoulders Display", timeFont: "display, Big Shoulders Display",
                 upper: true, tracking: "1.3"))
      ]
    }
    """

    static let rounded = """
    {
      "type": "stack", "gap": 0, "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: true)),
      "children": [
        { "type": "row", "gap": \(pair(4, 3)), "align": "baseline", "children": [
          \(text("{{ now | fmt_time(if $h12 then \\\"h:mm\\\" else \\\"HH:mm\\\" end) }}", size: sized(108, 72), weight: "light",
                 font: "display, Nunito", tracking: sized(108, 72, scale: -0.02))),
          \(text(":{{ now | fmt_time(\\\"ss\\\") }}", size: pair(40, 27), weight: "light", font: "display, Nunito", color: "subtle", when: "$secs")),
          \(text("{{ now | fmt_time(\\\"a\\\") }}", size: pair(20, 13), weight: "bold", font: "display, Nunito", color: "subtle", tracking: pair(0.8, 0.5),
                 when: "$h12", extra: ", \"padding\": [0, 0, 0, \(pair(6, 4))]"))
        ] },
        \(footer(date: text(shortDate, size: pair(17, 12), weight: "medium", font: "display, Nunito", color: "subtle", when: "$dm != \"none\"",
                            extra: ", \"spaceBefore\": \(pair(8, "null"))"), worlds: """
        { "type": "switch", "on": "$worldStyle",
          "default": \(worldTimes(gap: "16", spaceBefore: "20", size: "11", font: "sans")),
          "cases": { "chips": \(world(direction: "row", gap: "8", spaceBefore: "20", row: """
          { "type": "row", "gap": 7, "height": 30, "padding": [0, 13, 0, 10], "radius": 15, "background": "text@0.08",
            "vars": { "day": "(now | fmt_time(\\"H\\"; $item.tz) | tonumber) as $h | $h >= 7 and $h < 19" },
            "children": [
              { "type": "icon", "name": { "expr": "if $day then \\"sun\\" else \\"moon\\" end" }, "size": 13, "color": "subtle" },
              \(text("{{ .label }}", size: "13", weight: "heavy", font: "display, Nunito", color: "subtle")),
              \(zoneTime("{ \"size\": 13, \"weight\": \"semibold\", \"font\": \"display, Nunito\" }"))
          ] }
          """)) } }
        """, spaceBefore: 6, size: 10, labelFont: "sans", timeFont: "sans"))
      ]
    }
    """

    static let breathe = """
    {
      "type": "stack", "gap": \(pair(12, 6)), "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: false)),
      "children": [
        { "type": "row", "gap": 0, "align": "baseline", "children": [
          \(text("{{ now | fmt_time(if $h12 then \\\"h\\\" else \\\"HH\\\" end) }}", size: sized(132, 88), weight: "thin",
                 font: "display, Manrope", tracking: sized(132, 88, scale: -0.03))),
          \(text(":", size: sized(132, 88), weight: "thin", font: "display, Manrope",
                 color: "{ \"expr\": \"if $colon == \\\"static\\\" then \\\"text\\\" else [\\\"text@0.9\\\", \\\"text@0.62\\\", \\\"text@0.35\\\", \\\"text@0.62\\\"][(now | floor) % 4] end\" }")),
          \(text("{{ now | fmt_time(if $secs then \\\"mm:ss\\\" else \\\"mm\\\" end) }}", size: sized(132, 88), weight: "thin",
                 font: "display, Manrope", tracking: sized(132, 88, scale: -0.03))),
          \(text("{{ now | fmt_time(\\\"a\\\") }}", size: pair(22, 15), weight: "medium", font: "display, Manrope", color: "subtle", tracking: pair(0.9, 0.6),
                 when: "$h12", extra: ", \"padding\": [0, 0, 0, \(pair(12, 8))]"))
        ] },
        \(footer(date: text(shortDate, size: pair(16, 11), font: "sans", color: "subtle", when: "$dm != \"none\""),
                 worlds: worldTimes(gap: "20", spaceBefore: "16", size: "12", itemGap: 5, font: "sans"),
                 spaceBefore: 2, size: 10, labelFont: "sans", timeFont: "sans"))
      ]
    }
    """

    // MARK: Drawn faces

    /// The faces the renderers draw: each names one of the presets in
    /// DefaultConfigPresetsClockFaces.swift, so the clock's `size`,
    /// `seconds`, `hour12` and so on reach it as that preset's parameters.
    /// The world clocks stay a row of text under it.
    static func drawn(_ node: String) -> String {
        """
        {
          "type": "stack", "gap": \(pair(4, 3)), "align": "center", "spaceBefore": 0,
          "vars": \(vars(seconds: false)),
          "children": [ \(node), \(drawnWorldTimes()) ]
        }
        """
    }

    static func drawnWorldTimes(when: String? = nil) -> String {
        worldTimes(gap: pair(16, 12), spaceBefore: pair(10, 3), size: pair(11, 10), id: "2", when: when)
    }

    /// The hours from here to a world clock: "+4h", "local".
    static let zoneOffset = "{{ if $delta == 0 then \\\"local\\\" else (if $delta > 0 then \\\"+\\\" else \\\"−\\\" end) + ($delta | fabs | tostring) + \\\"h\\\" end }}"

    /// The analog face; `subdials: "worldClocks"` puts a small dial per world
    /// clock under it instead of the row of times.
    static let analog = """
    {
      "type": "stack", "gap": \(pair(4, 3)), "align": "center", "spaceBefore": 0,
      "vars": \(vars(seconds: false)),
      "children": [
        { "id": "analog", "type": "clockAnalog", "size": { "param": "size" }, "ticks": { "param": "ticks" }, "dateWindow": { "param": "dateWindow" },
          "numerals": { "param": "numerals" }, "seconds": { "param": "seconds" }, "date": { "param": "date" } },
        \(drawnWorldTimes(when: "$subdials != \\\"worldClocks\\\"")),
        \(world(direction: "row", gap: pair(22, 14), spaceBefore: pair(14, 4), id: "3", when: "$subdials == \\\"worldClocks\\\"", row: """
          { "type": "row", "gap": \(pair(10, 6)), "align": "center",
            "vars": {
              "day": "(now | fmt_time(\\"H\\"; $item.tz) | tonumber) as $h | $h >= 7 and $h < 19",
              "delta": "((now | tz_offset($item.tz)) - (now | tz_offset(null))) / 3600"
            },
            "children": [
              { "type": "analog", "size": \(pair(64, 40)), "ticks": "dots", "zone": "{{ $item.tz }}", "faceColor": "text@0.12", "nightFaceColor": "#00000052" },
              { "type": "stack", "gap": \(pair(2, 1)), "align": "start", "children": [
                \(text("{{ .label }}", size: pair(12, 10), weight: "semibold", font: "sans")),
                \(zoneTime("{ \"size\": \(pair(12, 10)), \"font\": \"mono\", \"color\": \"subtle\" }")),
                { "type": "text", "text": \(pair("\"\(zoneOffset) · {{ if $day then \\\"day\\\" else \\\"night\\\" end }}\"", "\"\(zoneOffset)\"")),
                  "style": { "size": \(pair(10, 9)), "font": "mono", "color": "dim" } }
              ] }
            ] }
          """))
      ]
    }
    """

    static let flip = drawn("""
    { "id": "flip", "type": "clockFlip", "size": { "param": "size" },
      "seconds": { "param": "seconds" }, "hour12": { "param": "hour12" }, "date": { "param": "date" } }
    """)

    static let ring = drawn("""
    { "id": "ring", "type": "clockRing", "size": { "param": "size" }, "span": { "param": "span" }, "hour12": { "param": "hour12" } }
    """)

    static let matrix = drawn("""
    { "id": "matrix", "type": "clockMatrix", "size": { "param": "size" }, "cells": { "param": "cells" }, "color": { "param": "color" },
      "seconds": { "param": "seconds" }, "hour12": { "param": "hour12" }, "date": { "param": "date" } }
    """)
}
