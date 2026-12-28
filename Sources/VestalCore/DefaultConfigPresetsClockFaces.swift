import Foundation

// MARK: - Drawn clock faces
//
// `clockAnalog`, `clockFlip`, `clockMatrix` and `clockRing`: the clock preset's drawn
// faces, picked by its `face` param. Each is a widget of its own so the
// clock preset only names them. Merged into DefaultPresets.tree.

extension DefaultPresets {
    public static let clockFacesJSON = #"""
    {
      "clockAnalog": {
        "description": "The clock's analog faces: a round dial the UI draws and runs, with the date under it",
        "params": {
          "size": { "type": "number", "default": 0, "description": "The dial's diameter; 0 is 236 without ticks and 260 with" },
          "ticks": { "type": "string", "default": "none", "enum": ["none", "hours", "minutes"], "description": "none: a hairline ring and a dot at twelve; hours: twelve marks; minutes: sixty" },
          "seconds": { "type": "any", "default": false, "description": "false, true or \"step\" (once a second), \"sweep\" (every frame while shown)" },
          "dateWindow": { "type": "boolean", "default": false, "description": "The day of the month in a window at three o'clock instead of the date line" },
          "numerals": { "type": "boolean", "default": false, "description": "The numerals 1 to 12" },
          "tz": { "type": "string", "default": { "param": "zone" }, "description": "An IANA time zone; default the system's" },
          "zone": { "type": "string", "default": "", "description": "The older name of tz" },
          "date": { "type": "string", "default": "auto", "enum": ["auto", "full", "words", "none"], "description": "The date line under the dial: none hides it (it is never there with dateWindow); anything else is the locale's full date" }
        },
        "widget": {
          "type": "stack", "gap": { "density": [16, 6] }, "align": "center",
          "children": [
            { "type": "analog", "size": { "density": [{ "param": "size" }, { "expr": "if $size > 0 then $size else 120 end" }] }, "ticks": { "param": "ticks" }, "seconds": { "param": "seconds" },
              "dateWindow": { "param": "dateWindow" }, "numerals": { "param": "numerals" }, "tz": { "param": "tz" } },
            { "type": "text", "when": "$dateWindow != true and $date != \"none\"", "text": "{{ now | fmt_localized(\"EEEEMMMMdy\") }}",
              "style": { "size": { "density": [15, 11] }, "font": "rounded", "color": "subtle" } }
          ]
        }
      },

      "clockFlip": {
        "description": "The clock's split-flap face: tiles that fold over when a digit changes, with the date and am or pm under them",
        "params": {
          "size": { "type": "number", "default": 0, "description": "The big tiles' font size; 0 is 90" },
          "seconds": { "type": "any", "default": false, "description": "true, \"step\" or \"sweep\": seconds on small tiles after the minutes" },
          "animate": { "type": "boolean", "default": true, "description": "Fold changing tiles (never with reduced motion)" },
          "hour12": { "type": "any", "default": false, "description": "true, false or \"auto\" (the system's)" },
          "date": { "type": "string", "default": "auto", "enum": ["auto", "full", "words", "none"], "description": "The date line under the tiles: none hides it" }
        },
        "widget": {
          "type": "stack", "gap": { "density": [16, 6] }, "align": "center",
          "vars": { "h12": "$hour12 == true or ($hour12 == \"auto\" and uses_12h)", "secs": "$seconds == true or $seconds == \"step\" or $seconds == \"sweep\"" },
          "children": [
            { "type": "flip", "size": { "expr": { "density": ["if $size > 0 then $size else 90 end", "if $size > 0 then $size else 60 end"] } }, "animate": { "param": "animate" },
              "text": "{{ now | fmt_time(if $h12 then \"hh:mm\" else \"HH:mm\" end) }}",
              "small": "{{ if $secs then (now | fmt_time(\"ss\")) else \"\" end }}" },
            { "type": "row", "gap": { "density": [12, 8] }, "align": "baseline", "children": [
              { "type": "text", "when": "$date != \"none\"", "text": "{{ now | fmt_localized(\"EEEEMMMMdy\") }}", "style": { "size": { "density": [14, 11] }, "weight": "medium", "color": "subtle" } },
              { "type": "text", "when": "$h12", "text": "{{ now | fmt_time(\"a\") }}", "background": "text@0.1", "radius": { "density": [4, 3] },
                "padding": [{ "density": [3, 2] }, { "density": [6, 5] }, { "density": [3, 2] }, { "density": [6, 5] }], "style": { "size": { "density": [11, 9] }, "weight": "bold", "tracking": { "density": [1.1, 0.9] }, "case": "upper" } }
            ] }
          ]
        }
      },

      "clockMatrix": {
        "description": "The clock's dot-matrix face: a 5 by 7 dot grid or seven-segment digits the UI draws, unlit cells faintly visible, with the date under them",
        "params": {
          "size": { "type": "number", "default": 0, "description": "The height of a dot matrix; 0 is 84" },
          "cells": { "type": "string", "default": "dots", "enum": ["dots", "segments"], "description": "dots: a 5 by 7 grid per digit; segments: seven-segment digits" },
          "color": { "type": "color", "default": "cyan", "description": "The lit cells" },
          "seconds": { "type": "any", "default": true, "description": "Show seconds (the default); false hides them" },
          "hour12": { "type": "any", "default": false, "description": "true, false or \"auto\" (the system's)" },
          "date": { "type": "string", "default": "auto", "enum": ["auto", "full", "words", "none"], "description": "The date line under the digits: none hides it" }
        },
        "widget": {
          "type": "stack", "gap": { "density": [18, 10] }, "align": "center",
          "vars": {
            "h12": "$hour12 == true or ($hour12 == \"auto\" and uses_12h)",
            "secs": "$seconds != false and $seconds != \"none\"",
            "hh": "now | fmt_time(if ($hour12 == true or ($hour12 == \"auto\" and uses_12h)) then \"h\" else \"HH\" end) | if length < 2 then \" \" + . else . end"
          },
          "children": [
            { "type": "matrix", "size": { "expr": { "density": ["if $size > 0 then $size else 84 end", "if $size > 0 then $size else 56 end"] } }, "cells": { "param": "cells" }, "color": { "param": "color" },
              "text": "{{ $hh }}:{{ now | fmt_time(if $secs then \"mm:ss\" else \"mm\" end) }}" },
            { "type": "row", "gap": { "density": [14, 10] }, "align": "baseline", "children": [
              { "type": "text", "when": "$date != \"none\"", "text": "{{ now | fmt_localized(\"EEEMMMd\") }}",
                "style": { "size": { "density": [13, 10] }, "weight": "medium", "font": "mono", "color": "subtle", "tracking": { "density": [2.3, 1.6] }, "case": "upper" } },
              { "type": "text", "when": "$h12", "text": "{{ now | fmt_time(\"a\") }}",
                "style": { "size": { "density": [13, 10] }, "weight": "medium", "font": "mono", "color": { "param": "color" }, "tracking": { "density": [2.3, 1.6] }, "case": "upper" } }
            ] }
          ]
        }
      },

      "clockRing": {
        "description": "The clock's day ring: the time inside a ring that fills from midnight to midnight, or across your working hours",
        "params": {
          "size": { "type": "number", "default": 0, "description": "The ring's diameter; 0 is 272" },
          "span": { "type": "any", "default": "day", "description": "What the ring measures: \"day\", \"work\" (09:00 to 18:00) or [\"09:00\", \"18:00\"]" },
          "hour12": { "type": "any", "default": false, "description": "true, false or \"auto\" (the system's)" }
        },
        "widget": {
          "type": "gauge", "size": { "expr": { "density": ["if $size > 0 then $size else 272 end", "if $size > 0 then $size else 120 end"] } }, "thickness": { "density": [5, 4] }, "sweep": 360, "ticks": 24, "dot": true,
          "color": "accent", "trackColor": "text@0.08", "min": 0, "max": 1,
          "vars": {
            "h12": "$hour12 == true or ($hour12 == \"auto\" and uses_12h)",
            "t": "(now | fmt_time(\"H\") | tonumber) * 3600 + (now | fmt_time(\"m\") | tonumber) * 60 + (now | fmt_time(\"s\") | tonumber)",
            "bounds": "if $span == \"work\" then [32400, 64800] elif ($span | type) == \"array\" and ($span | length) == 2 then ($span | map(split(\":\") | (.[0] | tonumber) * 3600 + ((.[1] // \"0\") | tonumber) * 60)) else [0, 86400] end",
            "len": "[$bounds[1] - $bounds[0], 1] | max",
            "frac": "[[($t - $bounds[0]) / $len, 0] | max, 1] | min",
            "hours": { "density": ["[0, 1, 2, 3] | map((($bounds[0] + . * $len / 4) / 3600 | floor) % 24 | if $h12 then ((. % 12 | if . == 0 then 12 else . end | tostring) + (if . < 12 then \"a\" else \"p\" end)) else (tostring | if length < 2 then \"0\" + . else . end) end)", null] }
          },
          "value": "$frac",
          "labels": { "density": [["{{ $hours[0] }}", "{{ $hours[1] }}", "{{ $hours[2] }}", "{{ $hours[3] }}"], null] },
          "center": {
            "type": "stack", "gap": { "density": [8, 1] }, "align": "center",
            "children": [
              { "type": "row", "gap": { "density": [6, 3] }, "align": "baseline", "children": [
                { "type": "text", "text": "{{ now | fmt_time(if $h12 then \"h:mm\" else \"HH:mm\" end) }}", "style": { "size": { "density": [58, 26] }, "weight": "ultralight" } },
                { "type": "text", "when": "$h12", "text": "{{ now | fmt_time(\"a\") }}", "style": { "size": { "density": [16, 9] }, "weight": "medium", "color": "subtle" } }
              ] },
              { "density": [{ "type": "row", "gap": 4, "align": "baseline", "children": [
                  { "type": "text", "text": "{{ ($frac * 100) | floor }}%", "style": { "size": 12, "weight": "semibold" } },
                  { "type": "text", "text": "of the {{ if $span == \"day\" then \"day\" elif $span == \"work\" then \"workday\" else \"span\" end }} · {{ ($len * (1 - $frac)) | fmt_duration }} left",
                    "style": { "size": 12, "color": "subtle" } }
                ] },
                { "type": "text", "text": "{{ ($len * (1 - $frac)) | fmt_duration }} left", "style": { "size": 9, "color": "subtle" } }] }
            ]
          }
        }
      }
    }
    """#

    /// `clockFacesJSON` as JSON.
    static let clockFacesTree: AnyJSON = {
        guard case .success(let tree) = AnyJSON.parse(Data(clockFacesJSON.utf8)) else { return .object([:]) }
        return tree
    }()
}
