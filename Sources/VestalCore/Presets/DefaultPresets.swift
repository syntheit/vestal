import Foundation

// MARK: - Built-in presets
//
// The built-in templates, written in the public config language: `section`,
// `stat` and `badge`, the 8 legacy widget types (`clock`, `systemBar`,
// `media`, `agendaList`, `systemHealth`, `keyValueList`, `weatherCard`,
// `claudeUsage`), their helpers `claudeItem` and `hostDetail` (the host
// popup), `aiUsage` with its parts `aiService` and `aiWindow` (Claude and
// Codex plan usage), and the `foyer` source template. They live in their own
// registry (TemplateRegistry), not in the merged config layers.
//
// `{"density": [a, b]}` in a widget, here only, is `a` when `theme.density` is
// `comfortable` and `b` when it is `compact`. Compact: about half the space
// between blocks, a clock about two thirds the size with the date and world
// clocks on one line under it, shorter and thinner bars, and no section titles
// or rules where the rows explain themselves: systemHealth, keyValueList and
// weatherCard accept a title and don't draw it.
//
// Icons are Phosphor names: nothing here may use `sf:` icons, and nothing
// personal belongs here.

public enum DefaultPresets {
    /// The templates, name → definition.
    public static let json = #"""
    {
      "section": {
        "description": "A titled block: upper-case header with a rule, then the children. Hidden when none of them is drawn",
        "params": {
          "title": { "type": "text", "default": "", "description": "The header's text; without one only the children. Default: none" },
          "children": { "type": "widgets", "default": [], "description": "The widgets under it" },
          "gap": { "type": "number", "default": 8, "description": "The space between the header and the children, and between them" }
        },
        "widget": {
          "type": "stack", "gap": { "param": "gap" }, "align": "start", "width": "fill", "hideEmpty": true,
          "children": [
            { "density": [
              { "type": "row", "gap": 8, "width": "fill", "children": [
                { "type": "text", "text": { "param": "title" }, "style": { "size": 11, "weight": "bold", "color": "dim", "tracking": 1.5, "case": "upper" } },
                { "type": "divider" }
              ] },
              { "type": "text", "text": { "param": "title" }, "style": { "size": 9, "weight": "semibold", "color": "dim", "tracking": 1.2, "case": "upper" } }
            ] },
            { "param": "children" }
          ]
        }
      },

      "stat": {
        "description": "A big value, a label and an optional colored delta",
        "params": {
          "label": { "type": "text", "default": "", "description": "Shown over the value. Default: none" },
          "value": { "type": "expr", "required": true, "description": "The value" },
          "format": { "type": "string", "description": "A text format name: int, number, fixed:N, percent, thousands, compact, bytes, ... Default: the value as it is" },
          "prefix": { "type": "text", "default": "", "description": "Before the value, such as $. Default: none" },
          "suffix": { "type": "text", "default": "", "description": "After the value, such as °C. Default: none" },
          "delta": { "type": "expr", "default": "null", "description": "A change to show after the value with ▲ or ▼, colored by trend. Default: none" },
          "deltaFormat": { "type": "string", "default": "fixed:2", "description": "The delta's format, as format" },
          "deltaSuffix": { "type": "text", "default": "%", "description": "After the delta" },
          "trend": { "type": "string", "default": "up-good", "enum": ["up-good", "up-bad", "none"], "description": "up-good: up is good and down is bad; up-bad: the other way round; none: no color" },
          "size": { "type": "string", "default": "md", "enum": ["sm", "md", "lg"], "description": "The value's size: sm 14, md 24, lg 36" },
          "color": { "type": "color", "default": "text", "description": "The value's color" }
        },
        "widget": {
          "type": "stack", "gap": 2,
          "children": [
            { "type": "text", "text": { "param": "label" },
              "style": { "size": { "expr": "{sm: 10, md: 11, lg: 12}[$size] // 11" }, "weight": "semibold", "color": "subtle" } },
            { "type": "row", "gap": 6, "align": "baseline", "children": [
              { "type": "text", "value": { "param": "value" }, "format": { "param": "format" },
                "prefix": { "param": "prefix" }, "suffix": { "param": "suffix" },
                "style": {
                  "size": { "expr": "{sm: 14, md: 24, lg: 36}[$size] // 24" },
                  "weight": { "expr": "{sm: \"regular\", md: \"medium\", lg: \"light\"}[$size] // \"medium\"" },
                  "color": { "param": "color" }
                } },
              { "type": "text", "vars": { "d": { "param": "delta" } }, "when": "$d != null",
                "value": "$d | tonumber | fabs", "format": { "param": "deltaFormat" },
                "prefix": "{{ if ($d | tonumber) > 0 then \"▲\" elif ($d | tonumber) < 0 then \"▼\" else \"\" end }}",
                "suffix": { "param": "deltaSuffix" },
                "style": {
                  "size": { "expr": "{sm: 10, md: 11, lg: 13}[$size] // 11" },
                  "color": { "expr": "($d | tonumber) as $n | if $trend == \"none\" or $n == 0 then \"subtle\" elif ($n > 0) == ($trend == \"up-good\") then \"good\" else \"bad\" end" }
                } }
            ] }
          ]
        }
      },

      "badge": {
        "description": "A small pill of text",
        "params": {
          "text": { "type": "text", "default": "", "description": "The text in the pill. Default: none" },
          "icon": { "type": "icon", "description": "A Phosphor icon before the text. Default: none" },
          "color": { "type": "color", "default": "accent", "description": "The text's color; the pill is the same at 15%" }
        },
        "widget": {
          "type": "text", "text": { "param": "text" }, "icon": { "param": "icon" }, "gap": 4,
          "background": { "expr": "$color | alpha(0.15)" }, "radius": 4, "padding": [2, 6, 2, 6],
          "style": { "size": 10, "weight": "semibold", "color": { "param": "color" } }
        }
      },

      "clock": {
        "description": "Local time and date, with world clocks under them. The face parameter picks the look (vestal docs presets); mono is the default",
        "params": {
          "face": { "type": "string", "default": "mono", "description": "The look: mono, thin, stacked, serif, condensed, rounded, breathe, or a drawn one: analog, flip, ring, matrix. A theme.typeface, or theme.fonts.display, replaces the font of its own that a face has" },
          "worldClocks": { "type": "array", "default": [], "description": "[{\"label\": \"NYC\", \"tz\": \"America/New_York\"}]; clocks in the local zone or with an unknown zone are skipped" },
          "hour12": { "type": "any", "default": null, "description": "true: 12-hour times with AM/PM (1:46:38 PM, world clocks 1:46 PM); false: 24-hour (13:46:38, 13:46); \"auto\": the config's hour12, else whichever the system is set to. Default: the config's hour12, else 24-hour" },
          "seconds": { "type": "any", "default": null, "description": "Show seconds. analog: false, true or \"step\" (once a second) or \"sweep\" (every frame); flip: true shows small seconds tiles. Default: the face's own (mono, condensed, rounded and matrix show them)" },
          "date": { "type": "string", "default": "auto", "enum": ["auto", "full", "words", "none"], "description": "The date line: full (the locale's), none, or words (\"It is Sunday, the twenty-seventh of September\", the serif face). auto: full" },
          "size": { "type": "any", "default": null, "description": "The time's point size; the drawn faces' size: the dial's diameter (analog), the big tiles' font size (flip) or the ring's diameter (ring). Default: the face's own" },
          "minutesColor": { "type": "color", "default": "accent", "description": "stacked: the minutes' color" },
          "secondsBar": { "type": "boolean", "default": true, "description": "stacked: a bar of the minute's seconds" },
          "worldStyle": { "type": "string", "default": "row", "enum": ["row", "chips"], "description": "rounded: world clocks as a row, or as pills with a sun or moon for day and night there" },
          "colon": { "type": "string", "default": "auto", "enum": ["auto", "static", "breathe"], "description": "breathe: the colon fades over four seconds (stepping each second); auto: on in the breathe face, off elsewhere" },
          "ticks": { "type": "string", "default": "none", "enum": ["none", "hours", "minutes"], "description": "analog: none, hours or minutes" },
          "dateWindow": { "type": "boolean", "default": false, "description": "analog: the day of the month in a window at three o'clock" },
          "numerals": { "type": "boolean", "default": false, "description": "analog: the numerals 1 to 12" },
          "cells": { "type": "string", "default": "dots", "enum": ["dots", "segments"], "description": "matrix: dots (a 5 by 7 grid per digit) or segments (seven-segment digits)" },
          "color": { "type": "color", "default": "cyan", "description": "matrix: the lit cells' color" },
          "subdials": { "type": "string", "default": "none", "enum": ["none", "worldClocks"], "description": "analog: worldClocks puts a small dial under the face for each world clock, filled light by day and dark by night there, with the offset from here and day or night; none: the row of times" },
          "span": { "type": "any", "default": "day", "description": "ring: \"day\", \"work\" or [\"09:00\", \"18:00\"]" }
        }
      },

      "claudeItem": {
        "description": "An icon and 'session% / weekly%' from a claude or codex source ('–' for a window it doesn't report; only weekly% without a 5-hour window)",
        "params": {
          "icon": { "type": "icon", "default": "hourglass", "description": "A Phosphor icon before the percentages" }
        },
        "widget": {
          "type": "row", "gap": { "density": [5, 4] },
          "children": [
            { "type": "icon", "name": { "param": "icon" }, "size": { "density": [10, 9] }, "color": "dim" },
            { "type": "text", "text": "{{ (if .session == null and .weekly != null then [.weekly] else [.session, .weekly] end) | map(if . == null then \"–\" else \"\\(.percent)%\" end) | join(\" / \") }}", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } }
          ]
        }
      },

      "claudeUsage": {
        "description": "Claude plan usage as a status row, from the claude source",
        "params": {
          "path": { "type": "any", "description": "Ignored (no longer used)" },
          "fiveHourLimit": { "type": "any", "description": "Ignored (no longer used)" },
          "weeklyLimit": { "type": "any", "description": "Ignored (no longer used)" }
        },
        "widget": {
          "type": "row", "spaceBefore": { "density": [28, 8] }, "height": { "density": [24, 18] }, "gap": { "density": [16, 14] }, "width": "fill",
          "source": "claude", "loading": "show",
          "children": [ { "type": "claudeItem" }, { "type": "spacer" } ]
        }
      },

      "aiWindow": {
        "description": "One plan-usage window: a small bar with its percentage, then when it resets",
        "params": {
          "label": { "type": "text", "required": true, "description": "Shown before the bar, such as 5h" },
          "window": { "type": "expr", "required": true, "description": "The window: .session or .weekly of a claude or codex source" },
          "color": { "type": "color", "default": "accent", "description": "The bar's color below 90%" }
        },
        "widget": {
          "type": "row", "gap": 5, "align": "center",
          "vars": {
            "w": { "param": "window" },
            "p": "if $w == null then null elif $w.resetsAt != null and $w.resetsAt <= now then 0 else $w.percent end"
          },
          "children": [
            { "type": "progress", "label": { "param": "label" }, "value": "$p // 0",
              "width": { "density": [32, 28] }, "height": { "density": [5, 4] }, "textWidth": { "density": [28, 24] },
              "text": "{{ if $p == null then \"–\" else \"\\($p)%\" end }}",
              "color": { "expr": "if ($p // 0) >= 90 then \"bad\" else $color end" } },
            { "type": "text", "when": "$w != null and ((($w.resetsAt // 0) > now) or $p == 0)",
              "text": "{{ if ($w.resetsAt // 0) > now then \"in \" + (($w.resetsAt - now) | fmt_duration(1)) else \"new\" end }}",
              "style": { "size": 9, "font": "mono", "color": "dim" } }
          ]
        }
      },

      "aiService": {
        "description": "One service's plan usage: its name and the 5-hour and weekly windows of a claude or codex source",
        "params": {
          "name": { "type": "text", "required": true, "description": "The service's name" },
          "color": { "type": "color", "default": "accent", "description": "The bars' color below 90%" }
        },
        "widget": {
          "type": "row", "gap": 8, "height": 18,
          "children": [
            { "type": "text", "text": { "param": "name" }, "style": { "size": 11, "weight": "semibold", "color": "subtle" } },
            { "type": "aiWindow", "label": "5h", "window": ".session", "color": { "param": "color" }, "when": ".session != null" },
            { "type": "aiWindow", "label": "wk", "window": ".weekly", "color": { "param": "color" } }
          ]
        }
      },

      "aiUsage": {
        "description": "Claude and Codex plan usage in one row: the 5-hour and weekly windows as small bars, with when each resets",
        "params": {
          "show": { "type": "array", "default": ["claude", "codex"], "description": "claude, codex: which services, in order" },
          "claudeSource": { "type": "source", "default": "claude", "description": "What the Claude cells read" },
          "codexSource": { "type": "source", "default": "codex", "description": "What the Codex cells read" }
        },
        "widget": {
          "type": "row", "gap": { "density": [18, 16] }, "width": "fill", "spaceBefore": { "density": [14, 4] },
          "children": [
            { "type": "list", "direction": "row", "gap": { "density": [18, 16] }, "rowId": ".",
              "items": "$show | map(select(. == \"claude\" or . == \"codex\")) | uniq_by(.)",
              "row": { "type": "switch", "on": ".", "cases": {
                "claude": { "type": "_aiService", "name": "Claude", "color": "orange", "source": { "param": "claudeSource" } },
                "codex": { "type": "_aiService", "name": "Codex", "color": "teal", "source": { "param": "codexSource" } }
              } }
            },
            { "type": "spacer" }
          ]
        }
      },

      "keyValueList": {
        "description": "Labeled values picked from JSON sources. New configs: use keyValue.",
        "params": {
          "source": { "type": "string", "default": "", "description": "The items' default source" },
          "items": { "type": "array", "required": true, "description": "The items: label, source, match, pick, picks, format" },
          "title": { "type": "text", "default": "{{ $widget | capitalize }}" }
        },
        "widget": { "density": [{
            "type": "section", "title": { "param": "title" }, "spaceBefore": 24,
            "vars": { "rows": "\#(OriginalWidgets.keyValueRows)" },
            "when": "$rows | length > 0",
            "children": [
              {
                "type": "list", "items": "$rows", "direction": "row", "gap": 24, "rowId": ".label",
                "row": { "type": "stack", "gap": 3, "align": "center", "children": [
                  { "type": "text", "text": "{{ .label }}", "style": { "size": 10, "weight": "semibold", "color": "subtle" } },
                  { "type": "text", "text": "{{ .text }}", "style": { "size": 14 } }
                ] }
              }
            ]
          }, {
            "type": "list", "items": "$rows", "direction": "row", "gap": 20, "rowId": ".label", "spaceBefore": 14, "width": "fill",
            "vars": { "rows": "\#(OriginalWidgets.keyValueRows)" },
            "when": "$rows | length > 0",
            "row": { "type": "row", "gap": 6, "align": "baseline", "children": [
              { "type": "text", "text": "{{ .label }}", "style": { "size": 11, "weight": "semibold", "color": "dim" } },
              { "type": "text", "text": "{{ .text }}", "style": { "size": 13 } }
            ] }
          }] }
      },

      "media": {
        "description": "What a music player is playing, with play/pause and the output volume",
        "params": {
          "player": { "type": "string", "default": "auto", "description": "A media source player name; auto: the first one playing (Spotify, then Music; MPRIS on Linux)" },
          "hideWhenOff": { "type": "boolean", "default": true },
          "refresh": { "type": "duration", "description": "How often the player is asked. Default: as the media source does" }
        },
        "widget": {
          "type": "row", "gap": { "density": [12, 10] }, "height": { "density": [20, 18] }, "clip": true, "width": "fill", "spaceBefore": { "density": [20, 4] },
          "source": { "type": "media", "player": { "param": "player" }, "refresh": { "param": "refresh" } },
          "loading": "show",
          "when": "($hideWhenOff | not) or ((.state // \"off\") != \"off\")",
          "children": [
            { "type": "icon", "name": { "expr": "if .state == \"playing\" then \"play\" else \"pause\" end" },
              "weight": "fill", "size": { "density": [13, 11] }, "color": "good",
              "alt": "{{ if .state == \"playing\" then \"pause\" else \"play\" end }}", "action": { "media": "playPause" } },
            { "type": "switch", "width": "fill", "on": "if (.state // \"off\") == \"off\" then \"off\" else \"on\" end",
              "cases": {
                "off": { "type": "text", "text": "{{ if $player == \"auto\" then \"Nothing playing\" else $player end }}", "lines": 1, "style": { "size": { "density": [14, 12] }, "weight": "medium", "color": "subtle" } },
                "on": { "type": "row", "gap": 4, "children": [
                  { "type": "text", "text": "{{ .title }}", "lines": 1, "style": { "size": { "density": [14, 12] }, "weight": "medium" } },
                  { "type": "text", "text": "— {{ .artist }}", "lines": 1, "style": { "size": { "density": [14, 12] }, "color": "subtle" } }
                ] }
              } },
            { "type": "row", "width": { "density": [70, 60] }, "justify": "end", "gap": { "density": [6, 5] }, "source": "system", "input": ".audio", "loading": "show",
              "alt": "volume {{ if .muted then \"muted\" elif .volume == null then \"unknown\" else \"\\(.volume)%\" end }}",
              "action": { "audio": "toggleMute" },
              "children": [
                { "type": "icon", "size": { "density": [12, 10] }, "weight": "fill", "color": "subtle",
                  "name": { "expr": "if .muted then \"speaker-x\" else ((.volume // 0) | step([[0, \"speaker-none\"], [1, \"speaker-low\"], [66, \"speaker-high\"]])) end" } },
                { "type": "text", "text": "{{ .volume }}%", "when": "(.muted | not) and .volume != null", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } }
              ] }
          ]
        }
      },

      "agendaList": {
        "description": "The next events of a calendar source",
        "params": {
          "source": { "type": "source", "required": true },
          "limit": { "type": "integer", "default": { "param": "maxEvents" }, "description": "At most this many events" },
          "maxEvents": { "type": "integer", "default": 5, "description": "The older name of limit" },
          "title": { "type": "text", "default": "Today" },
          "hour12": { "type": "any", "default": null, "description": "12-hour times with AM/PM: true, false or \"auto\". Default: the config's hour12" }
        },
        "widget": {
          "type": "section", "title": { "param": "title" }, "gap": { "density": [null, 4] }, "spaceBefore": { "density": [24, 14] },
          "source": { "param": "source" },
          "vars": { "events": "[.[]? | select(.end > now)] | sort_by(.start) | .[:$limit]", "today": "now | fmt_time(\"yyyy-MM-dd\") | to_epoch" },
          "when": "$events | length > 0",
          "children": [
            {
              "type": "list", "gap": { "density": [8, 3] },
              "items": "([$events | to_entries[] | select(.value.allDay | not) | .key] | first) as $ft | $events | to_entries | map(.value + {firstTimed: (.key == $ft), day: (((.value.start | fmt_time(\"yyyy-MM-dd\") | to_epoch // $today) - $today) / 86400)}) | . as $rows | [range(length) | $rows[.] as $e | (if $e.day > 0 and (. == 0 or $rows[. - 1].day != $e.day) then {heading: (if $e.day == 1 then \"Tomorrow\" else $e.start | fmt_localized(\"EEEd\") end), start: $e.start} else empty end), $e]",
              "rowId": "(.heading // .title) + \"@\" + (.start | tostring)",
              "row": { "type": "row", "spaceBefore": { "expr": { "density": ["if .heading then 14 else null end", "if .heading then 9 else null end"] } }, "gap": { "density": [10, 8] }, "children": [
                { "type": "text", "text": "{{ .start | _FMT_CLOCK(null; $hour12) }}", "when": "(.heading // .allDay) | not", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } },
                { "type": "text", "text": "{{ .title }}", "when": ".heading | not", "lines": 1, "style": { "size": { "density": [13, 12] }, "weight": "medium" } },
                { "type": "switch", "on": "if .allDay then \"allDay\" elif .firstTimed then \"next\" else \"\" end",
                  "cases": {
                    "allDay": { "type": "text", "text": "{{ if .day > 0 then \"all day\" else \"today\" end }}", "style": { "size": { "density": [12, 11] }, "weight": "medium", "color": "accent" } },
                    "next": { "type": "text", "vars": { "mins": "(.start - now) / 60 | if . < 0 then ceil else floor end" },
                              "text": "{{ $mins | starts_in }}",
                              "style": { "size": { "density": [12, 11] }, "weight": "medium", "color": { "expr": "if $mins <= 15 then \"warn\" else \"accent\" end" } } }
                  } },
                { "type": "text", "text": "{{ .heading }}", "when": ".heading", "style": { "size": { "density": [11, 10] }, "weight": "semibold", "color": "subtle" } }
              ] }
            }
          ]
        }
      },

      "weatherCard": {
        "description": "Current weather and sun times from a JSON source",
        "params": {
          "source": { "type": "source", "required": true },
          "fields": { "type": "object", "default": \#(DefaultConfig.weatherFields), "description": "Legacy paths: location, region, condition, temp, sunrise, sunset. Default: those of wttr.in's JSON; given ones are not filled up from it" },
          "units": { "type": "string", "default": "metric", "enum": ["metric", "imperial"] },
          "title": { "type": "text", "default": "Weather" }
        },
        "widget": { "density": [{
            "type": "section", "title": { "param": "title" }, "spaceBefore": 24,
            "source": { "param": "source" },
            "input": "weather_legacy($fields; $units)",
            "when": ". != null",
            "children": [
              { "type": "row", "gap": 12, "children": [
                { "type": "text", "text": "{{ .location | titlecase }}", "lines": 1, "style": { "size": 13, "weight": "medium" } },
                { "type": "text", "text": "{{ .condition }}", "lines": 1, "style": { "size": 13, "color": "subtle" } },
                { "type": "text", "text": "{{ .temp }}", "style": { "size": 13, "weight": "semibold", "font": "mono" } }
              ] },
              \#(sunTimes)
            ]
          }, {
            "type": "row", "gap": 10, "spaceBefore": 8, "width": "fill",
            "source": { "param": "source" },
            "input": "weather_legacy($fields; $units)",
            "when": ". != null",
            "children": [
              { "type": "text", "text": "{{ .location | titlecase }}", "lines": 1, "style": { "size": 12, "weight": "medium" } },
              { "type": "text", "text": "{{ .condition }}", "lines": 1, "style": { "size": 12, "color": "subtle" } },
              { "type": "text", "text": "{{ .temp }}", "style": { "size": 12, "weight": "semibold", "font": "mono" } },
              \#(sunTimes),
              { "type": "spacer" }
            ]
          }] }
      },

      "systemBar": {
        "description": "A row of system stats, with the privacy toggle at the right end",
        "params": {
          "show": { "type": "array", "default": [], "description": "uptime, disk, battery, cpu, memory, temperature, claudeUsage, codexUsage, network, privacy; empty shows uptime, disk, battery, claudeUsage, network and privacy" },
          "privacy": { "type": "object", "default": {}, "description": "{command: [argv], stateFile: path}" },
          "claudeSource": { "type": "source", "default": "claude", "description": "What the claudeUsage item reads" },
          "codexSource": { "type": "source", "default": "codex", "description": "What the codexUsage item reads" },
          "privacyKey": { "type": "string", "description": "The privacy toggle's key. Default: p for the first system bar of the default view, none for another" },
          "trailing": { "type": "widgets", "default": [], "description": "Extra widgets at the right end, after the privacy toggle (e.g. per-device mic and camera toggles)" }
        },
        "widget": {
          "type": "row", "gap": { "density": [16, 14] }, "height": { "density": [24, 18] }, "width": "fill", "spaceBefore": { "density": [28, 16] },
          "source": "system", "loading": "show",
          "vars": { "items": "(if ($show | length) == 0 then [\"uptime\", \"disk\", \"battery\", \"claudeUsage\", \"network\", \"privacy\"] else $show end) | uniq_by(.)" },
          "children": [
            {
              "type": "list", "direction": "row", "gap": { "density": [16, 14] },
              "items": "$items | map(select(. != \"privacy\"))",
              "rowId": ".",
              "row": { "type": "switch", "on": ".", "cases": {
                "uptime": { "type": "row", "gap": { "density": [5, 4] }, "input": "$data", "children": [
                  { "type": "icon", "name": "clock", "size": { "density": [10, 9] }, "color": "dim" },
                  { "type": "text", "text": "{{ .uptime | fmt_uptime_long }}", "style": { "size": { "density": [12, 11] }, "color": "subtle" } }
                ] },
                "disk": { "type": "row", "gap": { "density": [5, 4] }, "input": "$data", "children": [
                  { "type": "icon", "name": "hard-drives", "size": { "density": [10, 9] }, "color": "dim" },
                  { "type": "text", "when": ".disks[0] != null",
                    "text": "{{ .disks[0].used / 1073741824 | fmt_fixed(0) }}/{{ .disks[0].total / 1073741824 | fmt_fixed(0) }}GB",
                    "style": { "size": { "density": [12, 11] }, "color": "subtle" } }
                ] },
                "battery": { "type": "row", "gap": { "density": [5, 4] }, "input": "$data.battery", "when": ". != null", "children": [
                  { "type": "icon", "size": { "density": [10, 9] },
                    "name": { "expr": "if .charging then \"battery-charging\" else (.percent | step([[0, \"battery-empty\"], [13, \"battery-low\"], [38, \"battery-medium\"], [63, \"battery-high\"], [88, \"battery-full\"]])) end" },
                    "color": { "expr": "if .charging then \"warn\" else (.percent | step([[0, \"bad\"], [21, \"warn\"], [51, \"good\"]])) end" } },
                  { "type": "text", "text": "{{ .percent }}%", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } },
                  { "type": "text", "when": ".charging or .remaining != null",
                    "text": "{{ if .charging then \"charging\" else (.remaining / 60 | floor | if . >= 60 then \"\\(. / 60 | floor)h \\(. % 60)m\" else \"\\(.)m\" end) end }}",
                    "style": { "size": { "density": [11, 10] }, "color": "dim" } }
                ] },
                "cpu": { "type": "row", "gap": { "density": [5, 4] }, "input": "$data", "children": [
                  { "type": "icon", "name": "cpu", "size": { "density": [10, 9] }, "color": "dim" },
                  { "type": "text", "text": "{{ if .cpu.percent == null then \"–\" else \"\\(.cpu.percent | round)%\" end }}", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } }
                ] },
                "memory": { "type": "row", "gap": { "density": [5, 4] }, "input": "$data", "children": [
                  { "type": "icon", "name": "memory", "size": { "density": [10, 9] }, "color": "dim" },
                  { "type": "text", "text": "{{ if .memory.percent == null then \"–\" else \"\\(.memory.percent | round)%\" end }}", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } }
                ] },
                "temperature": { "type": "row", "gap": { "density": [5, 4] }, "input": "$data", "when": ".temperature.cpu != null", "children": [
                  { "type": "icon", "name": "thermometer-simple", "size": { "density": [10, 9] }, "color": "dim" },
                  { "type": "text", "text": "{{ .temperature.cpu | round }}°", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": { "expr": "if .temperature.cpu >= 80 then \"bad\" else \"subtle\" end" } } }
                ] },
                "claudeUsage": { "type": "claudeItem", "source": { "param": "claudeSource" }, "loading": "show" },
                "codexUsage": { "type": "claudeItem", "icon": "terminal-window", "source": { "param": "codexSource" }, "loading": "show" },
                "network": { "type": "row", "gap": { "density": [5, 4] }, "input": "$data", "children": [
                  { "type": "icon", "name": "arrow-down", "size": { "density": [9, 8] }, "color": "dim" },
                  { "type": "text", "text": "{{ if .network.rx == null then \"–\" else (.network.rx | fmt_rate) end }}", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } },
                  { "type": "icon", "name": "arrow-up", "size": { "density": [9, 8] }, "color": "dim" },
                  { "type": "text", "text": "{{ if .network.tx == null then \"–\" else (.network.tx | fmt_rate) end }}", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } }
                ] }
              } }
            },
            { "type": "spacer" },
            {
              "type": "row", "width": { "density": [40, 36] }, "height": { "density": [20, 18] }, "gap": 6, "justify": "center",
              "when": "($items | any(. == \"privacy\")) and (($privacy.command // []) | length > 0) and (($privacy.stateFile // \"\") | length > 0)",
              "source": { "type": "file", "path": { "param": "privacy.stateFile" }, "parse": "exists", "watch": true, "when": "visible" },
              "loading": "show",
              "action": { "run": { "param": "privacy.command" }, "optimistic": ". + {exists: (.exists | not)}" },
              "key": { "param": "privacyKey" }, "keyHint": "Privacy",
              "alt": "microphone and camera {{ if .exists then \"off\" else \"on\" end }}",
              "children": [
                { "type": "icon", "size": { "density": [11, 10] }, "weight": "fill",
                  "name": { "expr": "if .exists then \"microphone-slash\" else \"microphone\" end" },
                  "color": { "expr": "if .exists then \"good\" else \"bad\" end" } },
                { "type": "icon", "size": { "density": [11, 10] }, "weight": "fill",
                  "name": { "expr": "if .exists then \"video-camera-slash\" else \"video-camera\" end" },
                  "color": { "expr": "if .exists then \"good\" else \"bad\" end" } }
              ]
            },
            { "param": "trailing" }
          ]
        }
      },

      "systemHealth": {
        "description": "CPU, memory, temperature and uptime of hosts; a row or its key opens the host's popup",
        "params": {
          "hosts": { "type": "array", "required": true, "description": "[{name, url | source, key, interval}]; source \"local\" is this machine" },
          "provider": { "type": "string", "default": "foyer", "description": "A source template with a url parameter" },
          "title": { "type": "text", "default": "Systems" }
        },
        "widget": { "density": [
          { "type": "section", "title": { "param": "title" }, "spaceBefore": 24, "children": [\#(healthList)] },
          \#(healthList)
        ] }
      },

      "hostDetail": {
        "description": "A host's detail popup: CPU, RAM, GPU, pools or mounts, network and services",
        "params": {
          "host": { "type": "object", "required": true, "description": "A systemHealth host" },
          "provider": { "type": "string", "default": "foyer", "description": "As systemHealth's" }
        },
        "widget": {
          "type": "stack", "gap": 16, "padding": 20, "width": "fill",
          "vars": { "h": "\#(OriginalWidgets.hostDetails)" },
          "children": [
            { "type": "row", "align": "baseline", "width": "fill", "children": [
              { "type": "text", "text": "{{ $host.name }}", "style": { "size": 18, "weight": "semibold", "font": "mono" } },
              { "type": "text", "text": "offline", "when": "$h.seen and ($h.ok | not)", "style": { "size": 11, "weight": "medium", "color": "bad" } },
              { "type": "spacer" },
              { "type": "text", "text": "esc", "background": "track", "radius": 4, "padding": [2, 6, 2, 6], "style": { "size": 10, "weight": "medium", "color": "dim" } }
            ] },
            { "type": "text", "text": "loading…", "when": "$h.seen | not", "style": { "size": 12, "color": "subtle" } },
            { "type": "text", "text": "Unable to reach {{ $host.name }}.", "when": "$h.seen and ($h.ok | not)", "style": { "size": 12, "color": "subtle" } },
            { "type": "stack", "gap": 16, "width": "fill", "input": "$h.data", "when": "$h.ok and . != null", "children": [
              { "type": "stack", "gap": 6, "width": "fill", "children": [
                \#(metricRow("CPU", ".cpu.percent", "cyan", note: #"if .temperature.cpu != null then "\(.temperature.cpu)°" else null end"#)),
                \#(metricRow("RAM", ".memory.percent", "purple", overlay: ".memory.pressure", note: #"if .uptime != null then "up \(.uptime | fmt_uptime)" else null end"#))
              ] },
              { "type": "stack", "gap": 6, "width": "fill", "when": ".gpu != null", "children": [
                \#(metricRow("GPU", ".gpu.percent", "teal", note: #""\(.gpu.temperature // 0)° · \(.gpu.power // 0 | floor)W""#)),
                { "type": "row", "gap": 10, "width": "fill", "children": [
                  { "type": "spacer", "width": 84 },
                  { "type": "text", "text": "{{ .gpu.name }}", "style": { "size": 11, "font": "mono", "color": "dim" } },
                  { "type": "spacer" },
                  { "type": "text", "text": "{{ .gpu.memUsed // 0 | \#(jsonEscaped(megabytes)) }} / {{ .gpu.memTotal // 0 | \#(jsonEscaped(megabytes)) }}", "style": { "size": 11, "font": "mono", "color": "subtle" } }
                ] }
              ] },
              { "type": "list", "gap": 6, "width": "fill", "items": "(.disks // []) | map(select(.pool == true))", "rowId": ".mount",
                "row": { "type": "row", "gap": 6, "width": "fill", "children": [
                  \#(metricRow("{{ .mount }}", ".percent", "cyan", note: usedOfTotal)),
                  { "type": "text", "text": "{{ .health }}", "when": ".health != \"ONLINE\"", "style": { "size": 11, "weight": "medium", "color": "warn" } }
                ] } },
              { "type": "list", "gap": 6, "width": "fill", "when": "(.disks // []) | map(select(.pool == true)) | length == 0",
                "items": "(.disks // []) | map(select(.pool != true))", "rowId": ".mount",
                "row": \#(metricRow("{{ .mount }}", ".percent", "cyan", note: usedOfTotal)) },
              { "type": "row", "gap": 12, "width": "fill", "children": [
                { "type": "text", "text": "net", "lines": 1, "minWidth": 84, "style": { "size": 11, "weight": "semibold", "font": "mono", "color": "dim" } },
                { "type": "icon", "name": "arrow-down", "size": 9, "color": "dim" },
                { "type": "text", "text": "{{ .network.rx // 0 | fmt_rate }}", "style": { "size": 12, "font": "mono", "color": "subtle" } },
                { "type": "icon", "name": "arrow-up", "size": 9, "color": "dim" },
                { "type": "text", "text": "{{ .network.tx // 0 | fmt_rate }}", "style": { "size": 12, "font": "mono", "color": "subtle" } },
                { "type": "spacer" }
              ] },
              \#(labeledRow("docker", when: "(.services.docker.running // 0) > 0", "{{ .services.docker.running }} running")),
              { "type": "stack", "gap": 6, "width": "fill", "when": ".services.jellyfin != null or .services.minecraft != null", "children": [
                \#(labeledRow("jellyfin", when: ".services.jellyfin != null", #"{{ if .services.jellyfin.streams == 0 then "idle" else "\(.services.jellyfin.streams) streaming" end }}"#)),
                \#(labeledRow("minecraft", when: ".services.minecraft != null", #"{{ .services.minecraft | if .online then "\(.players)/\(.max) players" else "offline" end }}"#))
              ] }
            ] }
          ]
        }
      },

      "foyer": {
        "description": "Host health from foyer (foyer-api signs the request), mapped to the system shape",
        "params": { "url": { "type": "string", "required": true, "description": "The host's address, such as https://box.example.com" } },
        "source": {
          "type": "command",
          "argv": ["foyer-api", "--host", "{{ $url }}", "/api/health"],
          "timeout": "10s",
          "refresh": "5s",
          "when": "visible",
          "maxAge": "30m",
          "transform": "foyer_health"
        }
      }
    }
    """#

    /// A row of the host popup: a label, a bar with the `overlay` under it,
    /// the percentage and a note, hidden when null. All but the label and the
    /// color are expressions.
    static func metricRow(_ label: String, _ value: String, _ color: String, overlay: String? = nil, note: String) -> String {
        #"""
        { "type": "row", "gap": 10, "width": "fill", "vars": { "note": "\#(jsonEscaped(note))" }, "children": [
          { "type": "text", "text": "\#(label)", "lines": 1, "minWidth": 84, "style": { "size": 11, "weight": "semibold", "font": "mono", "color": "dim" } },
          { "type": "progress", "value": "\#(value)"\#(overlay.map { ", \"overlay\": \"\($0)\"" } ?? ""), "width": "fill", "height": 6, "text": "", "trackColor": "track", "overlayPosition": "below", "overlayColor": "bad@0.4", "color": "\#(color)" },
          { "type": "text", "text": "{{ \#(value) // 0 | floor }}%", "lines": 1, "minWidth": 38, "align": "end", "style": { "size": 11, "font": "mono", "color": "subtle" } },
          { "type": "text", "text": "{{ $note }}", "when": "$note != null", "style": { "size": 11, "font": "mono", "color": "dim" } }
        ] }
        """#
    }

    /// A label as wide as those of `metricRow`, and a value.
    static func labeledRow(_ label: String, when: String, _ text: String) -> String {
        #"""
        { "type": "row", "width": "fill", "when": "\#(jsonEscaped(when))", "children": [
          { "type": "text", "text": "\#(label)", "lines": 1, "minWidth": 84, "style": { "size": 11, "weight": "semibold", "font": "mono", "color": "dim" } },
          { "type": "text", "text": "\#(jsonEscaped(text))", "style": { "size": 12, "font": "mono", "color": "subtle" } },
          { "type": "spacer" }
        ] }
        """#
    }

    /// A pool's or mount's space ("1.2T / 14.5T", "0.5G / 12G").
    static let usedOfTotal: String = {
        let size = #"((. / 1073741824) as $g | if $g >= 1024 then "\($g / 1024 | fmt_fixed(1))T" elif $g >= 10 then "\($g | fmt_fixed(0))G" else "\($g | fmt_fixed(1))G" end)"#
        return #""\(.used // 0 | \#(size)) / \(.total // 0 | \#(size))""#
    }()

    /// Bytes of GPU memory ("512M", "7.8G").
    static let megabytes = #"((. / 1048576 | floor) as $m | if $m >= 1024 then "\($m / 1024 | fmt_fixed(1))G" else "\($m)M" end)"#

    /// An expression as it appears inside a JSON string, on one line.
    static func jsonEscaped(_ text: String) -> String {
        String(AnyJSON.quoted(text.replacingOccurrences(of: "\n", with: " ")).dropFirst().dropLast())
    }

    /// A time of `weather_legacy` ("18:24") on the clock the config asks for.
    private static func sunTime(_ field: String) -> String {
        #"{{ .\#(field) | if uses_12h(null) then (strptime(\"%H:%M\") | mktime | fmt_time(\"h:mm a\"; \"UTC\"))? // . else . end }}"#
    }

    /// The sunrise and sunset of weatherCard.
    static let sunTimes = #"""
    { "type": "row", "gap": { "density": [16, 10] }, "spaceBefore": { "density": [null, 14] }, "when": ".sunrise != null or .sunset != null", "children": [
      { "type": "row", "gap": 4, "when": ".sunrise != null", "children": [
        { "type": "icon", "name": "sunrise", "weight": "fill", "size": { "density": [10, 9] }, "color": "warn" },
        { "type": "text", "text": "\#(sunTime("sunrise"))", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } }
      ] },
      { "type": "row", "gap": 4, "when": ".sunset != null", "children": [
        { "type": "icon", "name": "sunset", "weight": "fill", "size": { "density": [10, 9] }, "color": "warn" },
        { "type": "text", "text": "\#(sunTime("sunset"))", "style": { "size": { "density": [12, 11] }, "font": "mono", "color": "subtle" } }
      ] },
      { "type": "text", "vars": { "ctx": "sun_context(.sunrise; .sunset)" }, "when": "$ctx != null",
        "text": "{{ $ctx }}", "style": { "size": { "density": [12, 11] }, "color": "dim" } }
    ] }
    """#

    /// The rows of systemHealth, whose title only the comfortable one draws.
    static let healthList = #"""
    {
      "type": "list", "gap": { "density": [8, 3] }, "width": "fill", "spaceBefore": { "density": [null, 16] },
      "vars": {
        "rows": "\#(OriginalWidgets.healthRows)",
        "nameWidth": { "density": ["[60, ($rows | map(.name | tostring | length) | max // 0) * 8 | ceil] | max", "[52, ($rows | map(.name | tostring | length) | max // 0) * 7.5 | ceil] | max"] }
      },
      "items": "$rows",
      "rowId": ".name",
      "row": {
        "type": "row", "gap": { "density": [10, 8] }, "width": "fill",
        "key": { "expr": ".key // \"auto\"" }, "keyHint": "{{ .name }}",
        "action": { "popup": { "type": "hostDetail", "host": { "expr": "." }, "provider": "{{ $provider }}" } },
        "children": [
          { "type": "icon", "name": "circle", "weight": "fill", "size": { "density": [6, 5] }, "color": "bad", "when": ".ok | not" },
          { "type": "text", "text": "{{ .name }}", "lines": 1, "minWidth": { "expr": "$nameWidth" }, "style": { "size": { "density": [13, 12] }, "weight": "semibold", "font": "mono" } },
          { "type": "row", "gap": { "density": [10, 8] }, "input": ".data", "when": ".cpu.percent != null and .memory.percent != null", "children": [
            { "type": "progress", "label": "CPU", "labelWidth": { "density": [24, 20] }, "value": ".cpu.percent", "width": { "density": [48, 36] }, "height": { "density": [6, 4] }, "textWidth": { "density": [30, 28] }, "color": "cyan" },
            { "type": "progress", "label": "RAM", "labelWidth": { "density": [24, 20] }, "value": ".memory.percent", "overlay": ".memory.pressure", "width": { "density": [48, 36] }, "height": { "density": [6, 4] }, "textWidth": { "density": [30, 28] }, "color": "purple" },
            { "type": "text", "when": "(.temperature.cpu // 0) > 0", "text": "{{ .temperature.cpu }}°",
              "style": { "size": { "density": [11, 10] }, "font": "mono", "color": { "expr": "if .temperature.cpu >= 80 then \"bad\" else \"subtle\" end" } } },
            { "type": "text", "when": ".uptime != null", "text": "{{ .uptime | fmt_uptime }}", "style": { "size": { "density": [11, 10] }, "font": "mono", "color": "dim" } }
          ] },
          { "type": "spacer" }
        ]
      }
    }
    """#

    /// The templates, parsed, with the presets of the other files in this enum.
    private static let tree: AnyJSON = {
        guard case .success(.object(var tree)) = AnyJSON.parse(Data(json.utf8)) else { return .object([:]) }
        for extra in [systemTree, timeTree, clockFacesTree, devTree, homelabTree, feedsTree, personalTree] { tree.merge(extra.objectValue ?? [:]) { first, _ in first } }
        return .object(tree)
    }()

    /// The templates, name → definition, at one density.
    static func templates(compact: Bool) -> [String: AnyJSON] { resolved(tree, compact: compact)?.objectValue ?? [:] }

    /// `json` with one value of each `{"density": [comfortable, compact]}`; one
    /// that is null leaves its key out.
    static func resolved(_ json: AnyJSON, compact: Bool) -> AnyJSON? {
        switch json {
        case .array(let items): return .array(items.compactMap { resolved($0, compact: compact) })
        case .object(let members):
            guard let pair = members["density"]?.arrayValue else { return .object(members.compactMapValues { resolved($0, compact: compact) }) }
            let value = pair[compact ? 1 : 0]
            return value == .null ? nil : resolved(value, compact: compact)
        default: return json
        }
    }
}
