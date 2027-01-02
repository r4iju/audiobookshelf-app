// Draws highlights over a chapter's text, with a square in the margin for the ones that carry a note, and the match a
// search led to. Colours lie under the page, which has no background of its own, so the letters stay sharp. WebKit does not
// blend what lies over a frame with the text inside it.

const UNREAD = 'rt,rp,script,style';
const BLOCK = 'p,li,h1,h2,h3,h4,h5,h6,div,blockquote,pre,td,th,dt,dd,figcaption,section,article,aside,body';

/** The words of a passage without the readings printed beside them, and the passage drawn in to its first and last letter. */
export function wordsIn(range) {
  const {commonAncestorContainer: shared} = range, doc = shared.ownerDocument;
  const walker = doc.createTreeWalker(shared.nodeType === Node.TEXT_NODE ? shared.parentNode : shared, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT, {acceptNode: node => {
    if (!range.intersectsNode(node)) return NodeFilter.FILTER_REJECT;
    if (node.nodeType === Node.TEXT_NODE) return NodeFilter.FILTER_ACCEPT;
    return node.matches(UNREAD) ? NodeFilter.FILTER_REJECT : node.localName === 'br' ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
  }});
  const passage = doc.createRange(), nodes = [];
  let text = '', block = null, begun = false;
  for (let node; (node = walker.nextNode());) {
    if (node.nodeType === Node.ELEMENT_NODE) { text += '\n'; continue; }
    const from = node === range.startContainer ? range.startOffset : 0, to = node === range.endContainer ? range.endOffset : node.length;
    const words = node.data.slice(from, to);
    if (!words.trim()) { if (words) text += ' '; continue; }
    const home = node.parentElement.closest(BLOCK);
    if (block && home !== block) text += '\n';
    block = home;
    text += words.replace(/\s+/g, ' ');
    if (!begun) { passage.setStart(node, from + words.search(/\S/)); begun = true; }
    passage.setEnd(node, from + words.trimEnd().length);
    nodes.push([node, from, to]);
  }
  if (!begun) return null;
  return {range: passage, text: text.replace(/ *\n\s*/g, '\n').replace(/ {2,}/g, ' ').trim(), nodes};
}

const within = (at, start, size) => at >= start && at <= start + size;

/** One box for each line of a passage, in the chapter's own coordinates. */
function linesOf(range, vertical) {
  const lines = [], piece = range.startContainer.ownerDocument.createRange(), known = new Map();
  for (const [node, from, to] of wordsIn(range)?.nodes ?? []) {
    const {parentElement: home} = node;
    if (!known.has(home)) known.set(home, covered(home));
    piece.setStart(node, from); piece.setEnd(node, to);
    for (const {left, top, width, height} of piece.getClientRects()) {
      if (width < 1 || height < 1) continue;
      const box = {left, top, width, height, covered: known.get(home)}, last = lines[lines.length - 1];
      // Words in italics or a link are boxes of their own, which belong to the line they stand in.
      const [across, size, along, length] = vertical ? ['left', 'width', 'top', 'height'] : ['top', 'height', 'left', 'width'];
      const level = last && within(last[across] + last[size] / 2, box[across], box[size]) && within(box[across] + box[size] / 2, last[across], last[size]);
      if (!level || box[along] > last[along] + last[length] + 2 || last[along] > box[along] + box[length] + 2) { lines.push(box); continue; }
      const end = Math.max(last[along] + last[length], box[along] + box[length]), far = Math.max(last[across] + last[size], box[across] + box[size]);
      last[along] = Math.min(last[along], box[along]); last[length] = end - last[along];
      last[across] = Math.min(last[across], box[across]); last[size] = far - last[across];
      last.covered ||= box.covered;
    }
  }
  return lines;
}

/** Whether the book puts a background of its own between the words of an element and the page. */
const covered = home => {
  const {defaultView, body} = home.ownerDocument;
  for (let element = home; element && element !== body; element = element.parentElement) {
    const {backgroundColor, backgroundImage} = defaultView.getComputedStyle(element);
    if (backgroundImage !== 'none' || !/^(transparent|rgba\(.*, 0\))$/.test(backgroundColor)) return true;
  }
  return false;
};

const piece = (parent, {left, top, width, height}, background, radius) => {
  const element = document.createElement('div');
  Object.assign(element.style, {position: 'absolute', left: left + 'px', top: top + 'px', width: width + 'px', height: height + 'px', background, borderRadius: radius + 'px'});
  parent.append(element);
};

const NOTE = 9;
export class Marks {
  #leaf; #look; #marks = []; #under = document.createElement('div'); #over = document.createElement('div');
  /** `look` tells what each colour is on the page that is open. */
  constructor(leaf, look) {
    this.#leaf = leaf; this.#look = look;
    this.#under.className = 'marks under'; this.#over.className = 'marks';
    leaf.sheet.append(this.#under, this.#over);
  }
  /** Each mark has the range it covers, a colour, and says whether it has a note. */
  set(marks) { this.#marks = marks; this.redraw(); }
  redraw() {
    this.#under.replaceChildren(); this.#over.replaceChildren();
    const {vertical} = this.#leaf, colors = this.#look();
    for (const mark of this.#marks) {
      mark.lines = linesOf(mark.range, vertical);
      if (!mark.lines.length) continue;
      const {fill, ink} = colors[mark.color] ?? colors.yellow;
      for (const line of mark.lines) {
        if (mark.color === 'underline') piece(this.#over, vertical ? {...line, left: line.left + line.width, width: 2} : {...line, top: line.top + line.height - 1, height: 2}, ink, 1);
        else if (line.covered) piece(this.#over, line, ink + '55', 2);
        else piece(this.#under, line, fill, 2);
      }
      mark.flag = mark.note ? this.#flag(mark.lines[0]) : null;
      if (mark.flag) piece(this.#over, mark.flag, ink, 2);
    }
  }
  /** Where the square for a note goes: the margin at the end of its first line. */
  #flag(line) {
    const {vertical, rightToLeft, plan, size} = this.#leaf;
    if (vertical) return {left: line.left + (line.width - 6) / 2, top: Math.floor(line.top / size) * size + 1, width: 6, height: 6};
    const column = plan.width / plan.count, start = Math.floor((line.left + 1) / column) * column, room = (plan.margin - NOTE) / 2;
    return {left: rightToLeft ? start + room : start + column - room - NOTE, top: line.top + (line.height - NOTE) / 2, width: NOTE, height: NOTE};
  }
  /** The mark at a point of the chapter. */
  at(x, y) {
    const near = (box, slack) => box && within(x, box.left - slack, box.width + slack * 2) && within(y, box.top - slack, box.height + slack * 2);
    return this.#marks.filter(mark => mark.id && (mark.lines?.some(line => near(line, 3)) || near(mark.flag, 14))).pop();
  }
  /** The part of a mark that is on the display, in its coordinates. */
  shown(id) {
    const {left, top} = this.#leaf.sheet.getBoundingClientRect();
    const boxes = (this.#marks.find(mark => mark.id === id)?.lines ?? []).map(line => ({left: line.left + left, top: line.top + top, right: line.left + left + line.width, bottom: line.top + top + line.height}))
      .filter(box => box.right > 0 && box.left < innerWidth && box.bottom > 0 && box.top < innerHeight);
    if (!boxes.length) return null;
    const x = Math.min(...boxes.map(box => box.left)), y = Math.min(...boxes.map(box => box.top));
    return {x, y, width: Math.max(...boxes.map(box => box.right)) - x, height: Math.max(...boxes.map(box => box.bottom)) - y};
  }
  /** The marks that share letters with a passage. */
  over(range) {
    return this.#marks.filter(mark => mark.id && range.compareBoundaryPoints(Range.START_TO_END, mark.range) > 0 && range.compareBoundaryPoints(Range.END_TO_START, mark.range) < 0);
  }
}
