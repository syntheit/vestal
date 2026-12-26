// Text to HTML. No imports, so the tests load it as it is.

export function esc(s) {
  return String(s).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));
}

/** `text` as HTML with every one of `words` in it marked, whatever its case. */
export function mark(text, words) {
  // Longest first, so a word that starts another one doesn't cut it short.
  const any = [...words].sort((a, b) => b.length - a.length).map((w) => w.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|");
  // Splitting on a group keeps what it matched, at the odd places.
  return text.split(new RegExp(`(${any})`, "i")).map((s, i) => (i % 2 ? `<mark>${esc(s)}</mark>` : esc(s))).join("");
}
