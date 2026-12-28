import Foundation

// MARK: - Feed and service presets
//
// `headlines`, `cryptoTicker`, `watchlist`, `homeAssistant` and `nowPlaying`,
// with the source templates (data packs) they read: `hackerNews`, `lobsters`,
// `rssFeed`, `coingecko`, `yahooQuotes` and `haStates`. Written in the public
// config language like the rest of DefaultPresets; merged into the same
// registry (DefaultPresets.tree). Nothing here fetches anything by itself: a
// widget that is not on screen reads no source, and the packs are `visible`.
//
// The headlines packs all produce one list shape,
// `[{title, link, published, source, points, comments}]`, so any mix of them
// (and `parse: "feed"` sources, which are mapped on the fly) can be shown by
// one widget.

extension DefaultPresets {
    /// The feed and service templates, name → definition.
    public static let feedsJSON = #"""
    {
      "hackerNews": {
        "description": "Hacker News front page (Algolia API, no key), as headlines with points and comments",
        "params": {
          "count": { "type": "integer", "default": 30, "description": "Stories to keep (at most 100)" }
        },
        "source": {
          "type": "http",
          "url": "https://hn.algolia.com/api/v1/search?tags=front_page&hitsPerPage={{ $count }}",
          "refresh": "15m",
          "when": "visible",
          "transform": ".hits | map({ title, link: (.url // (\"https://news.ycombinator.com/item?id=\" + .objectID)), published: .created_at_i, source: \"HN\", points, comments: .num_comments })"
        }
      },

      "lobsters": {
        "description": "Lobsters hottest stories (lobste.rs JSON, no key), as headlines with score and comments",
        "params": {},
        "source": {
          "type": "http",
          "url": "https://lobste.rs/hottest.json",
          "refresh": "15m",
          "when": "visible",
          "transform": "map({ title, link: (if (.url // \"\") == \"\" then .comments_url else .url end), published: (.created_at | to_epoch), source: \"Lobsters\", points: .score, comments: .comment_count })"
        }
      },

      "rssFeed": {
        "description": "Any RSS 2.0, Atom or JSON Feed URL, as headlines",
        "params": {
          "url": { "type": "string", "required": true, "description": "The address of an RSS 2.0, Atom or JSON Feed document" },
          "name": { "type": "string", "default": "Feed", "description": "The source badge" }
        },
        "source": {
          "type": "http",
          "url": "{{ $url }}",
          "parse": "feed",
          "refresh": "15m",
          "when": "visible",
          "transform": ".items | map({ title, link: .url, published: .date, source: $name, points: null, comments: null })"
        }
      },

      "coingecko": {
        "description": "Prices, 24-hour change and a day of hourly prices for some coins, from CoinGecko (no key; one request for all coins)",
        "params": {
          "coins": { "type": "array", "default": ["bitcoin", "ethereum", "solana"], "description": "CoinGecko coin ids, in the order to show" },
          "currency": { "type": "string", "default": "usd", "description": "The currency of the prices, a code such as eur" }
        },
        "source": {
          "type": "http",
          "url": "https://api.coingecko.com/api/v3/coins/markets?vs_currency={{ $currency }}&ids={{ $coins | map(@uri) | join(\",\") }}&sparkline=true&price_change_percentage=24h&per_page=100",
          "refresh": "5m",
          "when": "visible",
          "transform": "map({ id, symbol: (.symbol | ascii_upcase), name, price: .current_price, currency: $currency, change24h: .price_change_percentage_24h, history: ((.sparkline_in_7d.price // []) | .[-24:]) }) | sort_by(.id as $i | ($coins | index($i)) // 1000)"
        }
      },

      "yahooQuotes": {
        "description": "Intraday quotes for some symbols from Yahoo Finance's unofficial chart endpoint (no key; one request for all symbols)",
        "params": {
          "symbols": { "type": "array", "default": ["AAPL", "MSFT", "GOOGL", "AMZN", "NVDA"], "description": "Tickers, in the order to show" },
          "interval": { "type": "string", "default": "5m", "enum": ["1m", "2m", "5m", "15m"], "description": "The time between the points of history" }
        },
        "source": {
          "type": "http",
          "url": "https://query1.finance.yahoo.com/v8/finance/spark?symbols={{ $symbols | map(@uri) | join(\",\") }}&range=1d&interval={{ $interval }}",
          "headers": { "User-Agent": "Mozilla/5.0 (compatible; vestal)" },
          "refresh": "5m",
          "when": "visible",
          "transform": ". as $d | $symbols | map(select($d[.] != null) | . as $s | $d[$s] | ((.close // []) | map(select(. != null))) as $c | (.chartPreviousClose // .previousClose) as $prev | select(($c | length) > 0) | { symbol: $s, last: ($c | last), previousClose: $prev, change: (if $prev then ((($c | last) - $prev) / $prev * 100) else null end), history: $c, time: ((.timestamp // [] | last) // .end) })"
        }
      },

      "haStates": {
        "description": "Home Assistant entity states (REST /api/states, long-lived token from the secret named homeAssistant), as an object by entity id",
        "params": {
          "url": { "type": "string", "required": true, "description": "The base URL, such as http://homeassistant.local:8123" },
          "entities": { "type": "array", "default": [], "description": "Entity ids (or objects with an id) to keep; empty keeps every entity" }
        },
        "source": {
          "type": "http",
          "url": "{{ $url }}/api/states",
          "headers": { "Authorization": "Bearer {{ $secrets.homeAssistant }}" },
          "refresh": "30s",
          "when": "visible",
          "transform": "($entities | map(if type == \"object\" then .id else . end)) as $ids | map(select(($ids | length) == 0 or (.entity_id as $e | $ids | index($e) != null))) | map({ key: .entity_id, value: { state, attributes, lastChanged: (.last_changed | to_epoch) } }) | from_entries"
        }
      },

      "headlines": {
        "description": "Top stories: key, title, points and comments, source badges and the data's age; a row or its key opens the link",
        "params": {
          "source": { "type": "source", "default": { "type": "hackerNews", "refresh": { "param": "refresh" } }, "description": "hackerNews, lobsters, rssFeed, or any source whose data is [{title, link, published, source, points, comments}] (or a feed's {items}). Default: Hacker News" },
          "refresh": { "type": "duration", "description": "How often the default source is read. Default: 15m" },
          "also": { "type": "array", "default": [], "description": "Names of more sources to interleave with it: [\"lobsters\"]" },
          "limit": { "type": "integer", "default": 5, "description": "Rows shown" },
          "keys": { "type": "boolean", "default": true, "description": "Give each row a key that opens its link (the first free letter of its title); false: row numbers in their place" }
        },
        "widget": {
          "type": "stack", "gap": 8, "width": "fill",
          "source": { "param": "source" },
          "loading": "show",
          "vars": {
            "all": "[., ($also[] | $sources[.])] | map((if type == \"object\" then (.items // []) else (. // []) end) | map({ title, link: (.link // .url), published: (.published // .date), source: (.source // \"Feed\"), points, comments }) | to_entries | map({ rank: .key, v: .value })) | add // [] | sort_by(.rank) | map(.v)",
            "items": "$all | map(select(.title != null and .link != null)) | uniq_by(.link) | .[:$limit]",
            "tags": "$items | map(.source) | unique",
            "fetched": "[$meta.fetchedAt, ($also[] | meta(.).fetchedAt)] | map(select(. != null)) | max"
          },
          "when": "$items | length > 0",
          "children": [
            {
              "type": "list", "gap": 8, "width": "fill",
              "items": "$items",
              "rowId": ".link",
              "row": {
                "type": "row", "gap": 10, "width": "fill",
                "action": { "open": "{{ .link }}" },
                "key": { "expr": "if $keys then \"auto\" else null end" }, "keyHint": "{{ .title }}",
                "children": [
                  { "type": "text", "text": "{{ if $keys then $boundKey else $index + 1 end }}", "width": 14, "align": "end", "style": { "size": 11, "font": "mono", "color": "dim", "case": "upper" } },
                  { "type": "text", "text": "{{ .title }}", "lines": 1, "width": "fill" },
                  { "type": "row", "gap": 6, "width": 70, "justify": "end", "children": [
                    { "type": "text", "text": "{{ .points }}", "when": ".points != null", "width": 34, "align": "end", "style": { "size": 11, "font": "mono", "color": "orange" } },
                    { "type": "text", "text": "{{ .comments }}c", "when": ".comments != null", "width": 30, "align": "end", "style": { "size": 11, "font": "mono", "color": "dim" } },
                    { "type": "text", "text": "{{ .published | fmt_relative }}", "when": ".points == null and .comments == null and .published != null", "width": 70, "align": "end", "style": { "size": 11, "font": "mono", "color": "dim" } }
                  ] }
                ]
              }
            },
            {
              "type": "row", "gap": 8, "children": [
                {
                  "type": "list", "direction": "row", "gap": 8, "items": "$tags",
                  "row": { "type": "text", "text": "{{ . }}", "background": { "expr": "({\"HN\": \"orange\", \"Lobsters\": \"red\"}[.] // \"accent\") | alpha(0.15)" }, "radius": 4, "padding": [2, 6, 2, 6],
                           "style": { "size": 10, "weight": "semibold", "color": { "expr": "{\"HN\": \"orange\", \"Lobsters\": \"red\"}[.] // \"accent\"" } } }
                },
                { "type": "text", "text": "updated {{ $fetched | fmt_relative }}", "when": "$fetched != null", "style": { "size": 11, "color": "dim" } }
              ]
            }
          ]
        }
      },

      "cryptoTicker": {
        "description": "Prices with 24-hour change and a day of history for a few coins (CoinGecko, no key)",
        "params": {
          "source": { "type": "source", "default": { "type": "coingecko", "coins": { "param": "coins" }, "refresh": { "param": "refresh" } }, "description": "A coingecko source, or any with [{id, symbol, name, price, currency, change24h, history}]. Default: a coingecko source of coins" },
          "coins": { "type": "array", "description": "CoinGecko coin ids, in the order to show; for the default source only. Default: bitcoin, ethereum, solana" },
          "refresh": { "type": "duration", "description": "How often the default source is read. Default: 5m" },
          "limit": { "type": "integer", "default": 8, "description": "Rows shown" },
          "currency": { "type": "string", "default": "auto", "description": "Written before each price. auto: the sign of the data's currency ($, €, £, or the code: CHF 84,000), or $ when it names none" }
        },
        "widget": {
          "type": "list", "gap": 10, "width": "fill",
          "source": { "param": "source" },
          "items": ".",
          "limit": { "param": "limit" },
          "rowId": ".id",
          "row": {
            "type": "row", "gap": 12, "width": "fill",
            "vars": {
              "up": "(.change24h // 0) >= 0",
              "sign": "if $currency != \"auto\" then $currency else .currency // \"usd\" | ascii_downcase | {usd: \"$\", eur: \"€\", gbp: \"£\"}[.] // (ascii_upcase + \" \") end",
              "decimals": "if .price > 0 then [4, 2 - (.price | log10 | floor)] | max else 4 end"
            },
            "action": { "open": "https://www.coingecko.com/en/coins/{{ .id }}" },
            "children": [
              { "type": "text", "text": "{{ .symbol }}", "width": 38, "lines": 1, "style": { "size": 13, "weight": "semibold", "font": "mono" } },
              { "type": "text", "text": "{{ .name }}", "width": 64, "lines": 1, "style": { "size": 12, "color": "subtle" } },
              { "type": "sparkline", "values": ".history", "width": 150, "height": 22, "fill": { "expr": "(if $up then \"good\" else \"bad\" end) | alpha(0.15)" },
                "color": { "expr": "if $up then \"good\" else \"bad\" end" } },
              { "type": "spacer" },
              { "type": "text", "text": "{{ if .price == null then \"–\" else $sign + (.price | if . >= 1000 then fmt_thousands elif . >= 1 then fmt_fixed(2) else fmt_fixed($decimals) end) end }}", "lines": 1, "style": { "size": 13, "font": "mono" } },
              { "type": "text", "text": "{{ if $up then \"+\" else \"\" end }}{{ .change24h | fmt_fixed(1) }}%", "when": ".change24h != null", "width": 52, "align": "end", "lines": 1,
                "style": { "size": 12, "font": "mono", "color": { "expr": "if $up then \"good\" else \"bad\" end" } } }
            ]
          }
        }
      },

      "watchlist": {
        "description": "A short stock list with intraday lines and the day's change; the market state under it (Yahoo Finance, no key)",
        "params": {
          "source": { "type": "source", "default": { "type": "yahooQuotes", "symbols": { "param": "symbols" }, "refresh": { "param": "refresh" } }, "description": "A yahooQuotes source, or any with [{symbol, last, change, history, time}]. Default: a yahooQuotes source of symbols" },
          "symbols": { "type": "array", "description": "Tickers, in the order to show; for the default source only. Default: five large caps" },
          "refresh": { "type": "duration", "description": "How often the default source is read. Default: 5m" },
          "limit": { "type": "integer", "default": 8, "description": "Rows shown" },
          "header": { "type": "boolean", "default": true, "description": "The Symbol / Last / Day header row" }
        },
        "widget": {
          "type": "stack", "gap": 8, "width": "fill",
          "source": { "param": "source" },
          "vars": { "quotes": "(. // []) | .[:$limit]", "times": "$quotes | map(.time | select(. != null))", "latest": "[($times | max), now] | min", "fresh": "$times | map(select(now - . < 1800)) | length" },
          "when": "$quotes | length > 0",
          "children": [
            { "type": "row", "gap": 12, "width": "fill", "when": "$header", "children": [
              { "type": "text", "text": "Symbol", "width": 60, "style": { "size": 10, "weight": "semibold", "color": "dim", "case": "upper" } },
              { "type": "spacer" },
              { "type": "text", "text": "Last", "width": 70, "align": "end", "style": { "size": 10, "weight": "semibold", "color": "dim", "case": "upper" } },
              { "type": "text", "text": "Day", "width": 58, "align": "end", "style": { "size": 10, "weight": "semibold", "color": "dim", "case": "upper" } }
            ] },
            {
              "type": "list", "gap": 8, "width": "fill",
              "items": "$quotes",
              "rowId": ".symbol",
              "row": {
                "type": "row", "gap": 12, "width": "fill",
                "vars": { "up": "(.change // 0) >= 0" },
                "action": { "open": "https://finance.yahoo.com/quote/{{ .symbol }}" },
                "children": [
                  { "type": "text", "text": "{{ .symbol }}", "width": 60, "lines": 1, "style": { "size": 13, "weight": "semibold", "font": "mono" } },
                  { "type": "sparkline", "values": ".history", "width": "fill", "height": 18,
                    "color": { "expr": "if $up then \"good\" else \"bad\" end" } },
                  { "type": "text", "text": "{{ .last | fmt_fixed(2) }}", "width": 70, "align": "end", "lines": 1, "style": { "size": 13, "font": "mono" } },
                  { "type": "text", "text": "{{ if $up then \"+\" else \"\" end }}{{ .change | fmt_fixed(2) }}%", "when": ".change != null", "width": 58, "align": "end", "lines": 1,
                    "style": { "size": 12, "font": "mono", "color": { "expr": "if $up then \"good\" else \"bad\" end" } } }
                ]
              }
            },
            { "type": "text", "when": "$latest > 0",
              "text": "{{ if $fresh == 0 then \"market closed\" elif $fresh < ($times | length) then \"some markets open\" else \"market open\" end }} · last quote {{ $latest | _FMT_CLOCK }} · may be delayed 15 min",
              "style": { "size": "sm", "font": "mono", "color": "dim" } }
          ]
        }
      },

      "homeAssistant": {
        "description": "A grid of Home Assistant entities as tiles: icon, label, state with unit, a second line, colored by state or thresholds",
        "params": {
          "entities": { "type": "array", "required": true, "description": "[{id, label, icon, attribute, attributeUnit, attributeLabel, since, precision, unit, thresholds, colors, color, toggle}]; a plain string is an id" },
          "url": { "type": "string", "default": "http://homeassistant.local:8123", "description": "Home Assistant's base URL. toggle sends there, so give it beside a source of your own too, written out" },
          "refresh": { "type": "duration", "default": "30s", "description": "How often the states are read" },
          "columns": { "type": "integer", "default": 3, "description": "Tiles per row" },
          "stateColors": { "type": "object", "default": { "on": "warn", "open": "warn", "unlocked": "warn", "locked": "good", "closed": "good", "connected": "good", "disconnected": "bad", "home": "good", "playing": "accent", "heat": "orange", "cool": "cyan", "unavailable": "dim", "unknown": "dim" }, "description": "Word to color, for entities without numbers: the word shown, in lower case (open), or else Home Assistant's state (on)" }
        },
        "widget": {
          "type": "list", "direction": "grid", "columns": { "param": "columns" }, "gap": 10, "width": "fill",
          "source": { "type": "haStates", "url": { "param": "url" }, "entities": { "param": "entities" }, "refresh": { "param": "refresh" } },
          "items": "$entities | map(if type == \"object\" then . else { id: . } end)",
          "rowId": ".id",
          "row": {
            "type": "switch",
            "on": "if $service == null then null elif $domain == \"lock\" or $domain == \"cover\" then \"ask\" else \"act\" end",
            "vars": {
              "e": "$data[.id]",
              "domain": ".id | split(\".\")[0]",
              "service": "if .toggle != true then null else {lock: {locked: \"unlock\", unlocked: \"lock\"}, cover: {closed: \"open_cover\", open: \"close_cover\"}}[$domain] // (if $domain | IN(\"light\", \"switch\", \"fan\", \"input_boolean\") then {off: \"turn_on\", on: \"turn_off\"} else {} end) | .[$e.state // \"\"] end",
              "thr": ".thresholds",
              "num": "try ($data[.id].state | tonumber) catch null",
              "prec": ".precision // 1",
              "unit": "(.unit // $data[.id].attributes.unit_of_measurement // \"\") | if . == \"\" or test(\"^[°%]\") or test(\"^ \") then . else \" \" + . end",
              "state": "{door: {on: \"open\", off: \"closed\"}, garage_door: {on: \"open\", off: \"closed\"}, window: {on: \"open\", off: \"closed\"}, opening: {on: \"open\", off: \"closed\"}, connectivity: {on: \"connected\", off: \"disconnected\"}, lock: {on: \"unlocked\", off: \"locked\"}, motion: {on: \"detected\", off: \"clear\"}, battery: {on: \"low\", off: \"normal\"}, problem: {on: \"problem\", off: \"OK\"}}[$e.attributes.device_class // \"\"][$e.state // \"\"] // $e.state",
              "word": "if $e.attributes.device_class == \"timestamp\" and ($state | to_epoch) != null then ($state | fmt_relative) else ($state // \"–\" | gsub(\"_\"; \" \") | capitalize) end",
              "shown": "if $e == null then \"–\" elif $num != null then ((($num * pow(10; $prec)) | round) / pow(10; $prec) | tostring) + $unit elif .unit and $e.state != \"unavailable\" and $e.state != \"unknown\" then $word + $unit else $word end",
              "tint": ".color // (if $e == null then \"dim\" elif $num != null then (if $thr then ($num | step($thr)) else \"text\" end) else (($state // \"\" | ascii_downcase) as $w | .colors[$e.state] // .colors[$w] // $stateColors[$w] // $stateColors[$e.state] // \"text\") end)",
              "icon": ".icon // ({temperature: \"thermometer\", humidity: \"drop\", power: \"lightning\", energy: \"lightning\", battery: \"battery-medium\", door: \"door\", garage_door: \"garage\", window: \"door\", motion: \"person-simple-walk\", lock: \"lock\", illuminance: \"sun\", wind_speed: \"wind\", water: \"drop\"}[$e.attributes.device_class // \"\"]) // ({sensor: \"gauge\", light: \"lightbulb\", lock: \"lock\", switch: \"plug\", fan: \"fan\", climate: \"thermometer\", cover: \"garage\", media_player: \"play\", sun: \"sun\", person: \"house\", weather: \"sun\", camera: \"video-camera\", binary_sensor: \"shield-check\", alarm_control_panel: \"shield-check\", automation: \"toggle-left\", input_boolean: \"toggle-left\"}[.id | split(\".\")[0]]) // \"house\"",
              "second": "if .attribute != null then ($e.attributes[.attribute] as $v | if $v == null then null else ((if ($v | type) == \"number\" then (($v * 10 | round) / 10) else $v end | tostring) + (.attributeUnit // \"\") + (if .attributeLabel then \" \" + .attributeLabel else \"\" end)) end) elif .since and $e.lastChanged != null then ((now - $e.lastChanged) / 86400) as $days | \"since \" + ($e.lastChanged | if $days < 6 then (if $days < 1 then \"\" else fmt_time(\"EEE \") end) + _FMT_CLOCK else fmt_time(\"d MMM\") end) else null end"
            },
            "cases": {
              "act": { \#(homeAssistantTile), "action": { \#(homeAssistantRequest) } },
              "ask": { \#(homeAssistantTile), "action": { \#(homeAssistantRequest),
                "confirm": "{{ {lock: \"Lock\", unlock: \"Unlock\", open_cover: \"Open\", close_cover: \"Close\"}[$service] }} {{ .label // $e.attributes.friendly_name // .id }}?" } }
            },
            "default": { \#(homeAssistantTile) }
          }
        }
      },

      "nowPlaying": {
        "description": "Album art, title, artist and album, progress with times, and previous / pause / next",
        "params": {
          "player": { "type": "string", "default": "auto", "description": "A media source player name; auto: the first one playing (Spotify, then Music; MPRIS on Linux)" },
          "hideWhenOff": { "type": "boolean", "default": true, "description": "false keeps the widget, reading Nothing playing" },
          "artSize": { "type": "number", "default": 72, "description": "The cover's side, in points" },
          "refresh": { "type": "duration", "description": "How often the player is asked. Default: as the media source does" }
        },
        "widget": {
          "type": "row", "gap": 16, "width": "fill",
          "source": { "type": "media", "player": { "param": "player" }, "refresh": { "param": "refresh" } },
          "loading": "show",
          "when": "($hideWhenOff | not) or ((.state // \"off\") != \"off\")",
          "vars": {
            "duration": ".duration // 0",
            "pos": "(.position // 0) as $p | (if .state == \"playing\" then $p + ([now - ($meta.fetchedAt // now), 10] | min | if . < 0 then 0 else . end) else $p end) | if $duration > 0 and . > $duration then $duration else . end | floor",
            "posText": "\"\\($pos / 60 | floor):\\($pos % 60 | tostring | if length < 2 then \"0\" + . else . end)\"",
            "durText": "\"\\($duration / 60 | floor):\\($duration % 60 | floor | tostring | if length < 2 then \"0\" + . else . end)\""
          },
          "children": [
            { "type": "image", "src": "{{ .artwork }}", "width": { "param": "artSize" }, "height": { "param": "artSize" }, "radius": 8 },
            { "type": "stack", "gap": 5, "width": "fill", "children": [
              { "type": "text", "text": "{{ if (.state // \"off\") == \"off\" then \"Nothing playing\" else .title end }}", "lines": 1, "style": { "size": 15, "weight": "medium" } },
              { "type": "text", "text": "{{ [.artist, .album] | map(select(. != null and . != \"\")) | join(\" — \") }}", "lines": 1, "style": { "size": 13, "color": "subtle" } },
              { "type": "row", "gap": 8, "spaceBefore": 4, "when": "$duration > 0", "children": [
                { "type": "text", "text": "{{ $posText }}", "style": { "size": 10, "font": "mono", "color": "dim" } },
                { "type": "progress", "value": "$pos", "max": "$duration", "width": "fill", "height": 4, "text": "", "color": "text@0.75", "trackColor": "text@0.12" },
                { "type": "text", "text": "{{ $durText }}", "style": { "size": 10, "font": "mono", "color": "dim" } }
              ] }
            ] },
            { "type": "row", "gap": 12, "children": [
              { "type": "icon", "name": "skip-back", "weight": "fill", "size": 13, "color": "subtle", "action": { "media": "previous" } },
              { "type": "icon", "name": { "expr": "if .state == \"playing\" then \"pause\" else \"play\" end" }, "weight": "fill", "size": 16, "color": "text", "action": { "media": "playPause" } },
              { "type": "icon", "name": "skip-forward", "weight": "fill", "size": 13, "color": "subtle", "action": { "media": "next" } }
            ] }
          ]
        }
      }
    }
    """#

    static let homeAssistantAddress = "{{ $url }}/api/services/{{ $domain }}/{{ $service }}"

    /// The members of an entity's tile, and those of the action that turns it
    /// on or off.
    private static let homeAssistantTile = #"""
    "type": "stack", "gap": 3, "padding": 10, "radius": 8, "background": "text@0.04", "width": "fill",
    "children": [
      { "type": "row", "gap": 6, "children": [
        { "type": "icon", "name": { "expr": "$icon" }, "size": 11, "color": { "expr": "if $tint == \"text\" then \"subtle\" else $tint end" } },
        { "type": "text", "text": "{{ .label // $e.attributes.friendly_name // .id }}", "lines": 1, "style": { "size": 11, "color": "subtle" } }
      ] },
      { "type": "text", "text": "{{ $shown }}", "lines": 1, "style": { "size": 17, "color": { "expr": "$tint" } } },
      { "type": "text", "text": "{{ $second }}", "when": "$second != null", "lines": 1, "style": { "size": "sm", "color": "dim" } }
    ]
    """#
    private static let homeAssistantRequest = #"""
    "request": "\#(homeAssistantAddress)",
    "headers": { "Authorization": "Bearer {{ $secrets.homeAssistant }}" },
    "body": { "entity_id": "{{ .id }}" },
    "optimistic": "$data + {($item.id): ($data[$item.id] + {state: {turn_on: \"on\", turn_off: \"off\", lock: \"locking\", unlock: \"unlocking\", open_cover: \"opening\", close_cover: \"closing\"}[$service]})}"
    """#

    /// `feedsJSON` as a tree.
    static let feedsTree: AnyJSON = {
        guard case .success(let tree) = AnyJSON.parse(Data(feedsJSON.utf8)) else { return .object([:]) }
        return tree
    }()
}
