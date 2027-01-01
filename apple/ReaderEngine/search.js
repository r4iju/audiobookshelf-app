const EXCERPT = 48;
const BLOCK = 'p,h1,h2,h3,h4,h5,h6,li,blockquote,pre,figcaption,td,th,dt,dd,div,section,article';

const folded = new Map();
/** One character without case, width or Latin accents, so "cafe" finds "Café". */
function fold(character) {
  let plain = folded.get(character);
  if (plain === undefined) {
    plain = character.normalize('NFKD').replace(/[\u0300-\u036f]/g, '').normalize('NFKC').toLowerCase();
    folded.set(character, plain);
  }
  return plain;
}

export const foldQuery = query => query.trim().replace(/\s+/g, ' ').split('').map(fold).join('');

/** Finds every occurrence in one section, across inline markup and line breaks but not across its paragraphs. */
export function* matches(doc, query) {
  const nodes = [], owners = [], offsets = [], shown = [];
  let text = '', block, spaced = true;
  const add = (plain, original, offset) => {
    for (let i = 0; i < plain.length; i++) { shown.push(i ? '' : original); owners.push(nodes.length - 1); offsets.push(offset); }
    text += plain;
  };
  const walker = doc.createTreeWalker(doc.body ?? doc.documentElement, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
  for (let node; (node = walker.nextNode());) {
    if (node.nodeType === Node.ELEMENT_NODE) {
      if (node.localName === 'br' && !spaced) { add(' ', ' ', offsets[offsets.length - 1]); spaced = true; }
      continue;
    }
    const parent = node.parentElement;
    if (!parent || /^(script|style|rt|rp)$/i.test(parent.localName)) continue;
    const home = parent.closest(BLOCK);
    if (home !== block && text) { add('\n', spaced ? '' : ' ', 0); spaced = true; }
    block = home;
    nodes.push(node);
    const value = node.nodeValue;
    for (let offset = 0; offset < value.length; offset++) {
      if (/\s/.test(value[offset])) {
        if (!spaced) add(' ', ' ', offset);
        spaced = true;
      } else { add(fold(value[offset]), value[offset], offset); spaced = false; }
    }
  }
  const visible = (from, to) => shown.slice(from, to).join('');
  // An excerpt stays in its own paragraph and is cut between words, where the script has spaces.
  const leading = at => {
    const start = text.lastIndexOf('\n', at - 1) + 1, cut = at - EXCERPT;
    if (cut <= start) return visible(start, at);
    const space = text.indexOf(' ', cut);
    return '…' + visible(space >= 0 && space < at - 1 ? space + 1 : cut, at);
  };
  const trailing = end => {
    const stop = text.indexOf('\n', end), last = stop < 0 ? text.length : stop, cut = end + EXCERPT * 2;
    if (cut >= last) return visible(end, last);
    const space = text.lastIndexOf(' ', cut);
    return visible(end, space > end ? space : cut) + '…';
  };
  for (let at = text.indexOf(query); at >= 0; at = text.indexOf(query, at + query.length)) {
    const end = at + query.length;
    const range = doc.createRange();
    range.setStart(nodes[owners[at]], offsets[at]);
    range.setEnd(nodes[owners[end - 1]], offsets[end - 1] + 1);
    yield {range, before: leading(at), match: visible(at, end), after: trailing(end)};
  }
}
