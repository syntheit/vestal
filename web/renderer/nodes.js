// What the core leaves out of a node: the defaults of its fields, as
// `RenderNode` decodes them (Sources/VestalCore/RenderModel/Nodes.swift).
// conformance.test.mjs compares this table with what the core wrote.

const COMMON = { padding: [0, 0, 0, 0], radius: 0, opacity: 1, clip: false, span: 1, action: false };

export const NODE_DEFAULTS = {
  stack: { axis: "v", gap: 0, align: "start", justify: "start", children: [] },
  grid: { columns: [], gap: 0, rowGap: 0, children: [] },
  text: { text: "", size: 13, weight: 400, font: "sans", color: "text", tracking: 0, textAlign: "start" },
  icon: { name: "", weight: "regular", size: 13, color: "text" },
  bar: { value: 0, overlayPosition: "above", radius: 2, start: 0, tickOverhang: 0 },
  ring: { value: 0, sweep: 270, thickness: 6, dot: false, ticks: 0, labels: [] },
  spark: { values: [], strokeWidth: 1.5, dot: false },
  divider: { axis: "h", thickness: 0.5, color: "dim" },
  spacer: { min: 0 },
  bars: { values: [], max: 1, colors: [], gap: 3 },
  stackedBar: { segments: [], trackColor: "track", radius: 4 },
  heatmap: { cells: [], rows: 7, direction: "columns", cell: 8, gap: 2, radius: 2, trackColor: "track" },
  timeline: { items: [], ticks: [], lanes: 1, nowColor: "accent" },
  image: { fit: "cover", radius: 6 },
  analog: { size: 236, ticks: "hours", seconds: "none", dateWindow: false, numerals: false, color: "text", secondsColor: "bad", pivotColor: "accent" },
  flip: { text: "", small: "", size: 90, smallSize: 40, color: "text", tile: "#2a2c35ff", tileBottom: "#1f212aff", animate: true },
  matrix: { text: "", cells: "dots", size: 84, color: "cyan" },
  moon: { phase: 0, size: 22, color: "#e8e4d4ff" },
};

for (const [type, own] of Object.entries(NODE_DEFAULTS)) NODE_DEFAULTS[type] = { ...COMMON, ...own };

export const isKnown = (type) => Object.hasOwn(NODE_DEFAULTS, type);

/** Fills in the fields the core left out of `node`, in place; returns it. */
export function fillDefaults(node) {
  const defaults = isKnown(node.type) ? NODE_DEFAULTS[node.type] : COMMON;
  for (const key in defaults) node[key] ??= defaults[key];
  return node;
}
