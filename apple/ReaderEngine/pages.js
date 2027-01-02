// Lays out a book's chapters as pages, or as one long scroll. The chapters on both sides of the open one are laid out
// ahead, so the next page is there the moment it is asked for, across chapters too.

const important = (element, styles) => { for (const [name, value] of Object.entries(styles)) element.style.setProperty(name, value, 'important'); };
const create = name => { const element = document.createElement('div'); element.className = name; return element; };

/** Some ranges have no boxes of their own, such as a place between two letters; this finds the nearest thing that has. */
function firstBox(target) {
  // A place between two letters may claim the hyphen drawn before it, which belongs to the line above.
  const boxes = target.collapsed ? [] : target.getClientRects?.() ?? [];
  const box = [...boxes].find(({width, height}) => width > 0 && height > 0);
  if (box || !target.startContainer) return box ?? boxes[0] ?? target.getBoundingClientRect?.();
  const {startContainer: node, startOffset: offset} = target;
  if (node.nodeType === Node.ELEMENT_NODE) return firstBox(node.childNodes[offset]?.nodeType === Node.ELEMENT_NODE ? node.childNodes[offset] : node);
  const at = Math.max(0, Math.min(offset, node.length - 1));
  return letterBox(node, boxed(node, at)) ?? letterBox(node, at) ?? node.parentElement?.getBoundingClientRect();
}

/** Where a letter is drawn, or nothing for a space the layout swallowed. */
function letterBox(node, at) {
  if (at >= node.length) return null;
  const range = node.ownerDocument.createRange();
  range.setStart(node, at); range.setEnd(node, at + 1);
  return [...range.getClientRects()].reverse().find(({width, height}) => width > 0 && height > 0) ?? null;
}
/** The first letter from here on that is drawn, or the end of the text. */
function boxed(node, at, end = node.length) {
  while (at < end && (/\s/.test(node.data[at]) || !letterBox(node, at))) at++;
  return at;
}

/** One chapter in a frame as wide as all its pages, behind a window that shows one of them. */
export class Leaf {
  page = 0; pages = 1; columns = 1; top = 0; height = 0; marks = null;
  constructor(index) {
    this.index = index;
    this.window = create('leaf');
    this.window.dataset.index = index;
    this.sheet = create('sheet');
    this.frame = document.createElement('iframe');
    // WebKit needs scripts allowed for events to reach a sandboxed page; the reader's own policy still blocks them.
    this.frame.setAttribute('sandbox', 'allow-same-origin allow-scripts');
    this.frame.setAttribute('scrolling', 'no');
    this.sheet.append(this.frame);
    this.window.append(this.sheet);
  }
  async load(source, prepare) {
    await new Promise(resolve => { this.frame.addEventListener('load', resolve, {once: true}); this.frame.src = source; });
    const doc = this.doc = this.frame.contentDocument;
    if (!doc?.body) throw Error('The chapter has no text');
    this.under = doc.createElement('style'); this.over = doc.createElement('style');
    (doc.head ?? doc.documentElement).prepend(this.under); (doc.head ?? doc.documentElement).append(this.over);
    prepare(doc);
    const {writingMode, direction} = doc.defaultView.getComputedStyle(doc.body);
    this.vertical = writingMode.startsWith('vertical');
    this.rightToLeft = !this.vertical && (direction === 'rtl' || doc.documentElement.dir === 'rtl' || doc.body.dir === 'rtl');
    this.text = doc.createRange(); this.text.selectNodeContents(doc.body);
  }
  style([under, over]) { if (this.under.textContent !== under) this.under.textContent = under; if (this.over.textContent !== over) this.over.textContent = over; }

  layout(plan) {
    const {doc, window: pane, frame, sheet, vertical} = this, {documentElement: root, body} = doc;
    this.plan = plan;
    const {width, height, margin, count} = plan;
    important(body, {'max-width': 'none', 'max-height': 'none', margin: '0'});
    important(root, {
      'box-sizing': 'border-box', position: 'static', border: '0', margin: '0', overflow: 'hidden', 'overflow-wrap': 'break-word',
      'max-width': 'none', 'max-height': 'none', 'min-width': '0', 'min-height': '0', '-webkit-line-box-contain': 'block glyphs replaced',
    });
    if (plan.scrolling) {
      Object.assign(pane.style, {left: '', top: '', width: width + 'px', height: ''});
      important(root, {width: width + 'px', height: 'auto', padding: `0 ${margin}px`, 'column-width': 'auto', 'column-gap': 'normal', 'column-fill': 'balance'});
      this.size = height;
    } else {
      Object.assign(pane.style, {left: plan.left + 'px', top: plan.top + 'px', width: width + 'px', height: height + 'px'});
      const between = vertical ? 16 : margin * 2;
      this.size = vertical ? height : width;
      important(root, {
        width: width + 'px', height: height + 'px', padding: vertical ? `${between / 2}px ${margin}px` : `0 ${margin}px`,
        'column-width': Math.floor((vertical ? height : width / count) - between) + 'px', 'column-gap': between + 'px', 'column-fill': 'auto',
      });
    }
    const limit = value => value !== 'none' && value !== '0px' ? value : '';
    this.pictures ??= [...body.querySelectorAll('img,svg,video')].filter(picture => !picture.parentElement?.closest('svg')).map(picture => {
      const {maxWidth, maxHeight} = doc.defaultView.getComputedStyle(picture);
      return {picture, widest: limit(maxWidth), tallest: limit(maxHeight)};
    });
    for (const {picture, widest, tallest} of this.pictures) {
      important(picture, {
        'max-width': vertical ? `${width - margin * 2}px` : widest || '100%', 'max-height': vertical ? tallest || '100%' : `${height}px`,
        'object-fit': 'contain', 'break-inside': 'avoid', 'box-sizing': 'border-box',
      });
    }
    plan.fit?.(doc, this);
    this.measure();
    if (plan.scrolling) Object.assign(frame.style, {width: width + 'px'});
    sheet.style.width = frame.style.width; sheet.style.height = frame.style.height;
  }
  /** Counts the pages the text takes now; true when that changed. */
  measure() {
    const {frame, sheet, plan, vertical, doc} = this, was = `${this.columns}:${this.height}`;
    const root = doc.documentElement.getBoundingClientRect(), text = this.text.getBoundingClientRect();
    if (plan.scrolling) {
      this.pages = this.columns = 1; this.height = Math.ceil(root.height);
      frame.style.height = sheet.style.height = this.height + 'px';
    } else {
      const end = vertical ? text.bottom - root.top : this.rightToLeft ? root.right - text.left : text.right - root.left;
      this.columns = Math.max(1, Math.ceil((end - 1) / this.column));
      this.pages = Math.ceil(this.columns / plan.count);
      const long = this.pages * this.size + 'px', along = vertical ? 'height' : 'width', across = vertical ? 'width' : 'height';
      frame.style[along] = sheet.style[along] = long;
      frame.style[across] = sheet.style[across] = (vertical ? plan.width : plan.height) + 'px';
    }
    this.marks?.redraw();
    return was !== `${this.columns}:${this.height}`;
  }
  /** How far into the chapter a box begins and ends, in reading order. */
  along({left, right, top, bottom}) {
    if (this.plan.scrolling || this.vertical) return [top, bottom];
    const long = this.pages * this.size;
    return this.rightToLeft ? [long - right, long - left] : [left, right];
  }
  /** Where a passage starts, in pixels along the chapter. An anchor is a share of the chapter, an element or a range. */
  offsetOf(anchor) {
    if (typeof anchor === 'number') return Math.min(1, Math.max(0, anchor)) * (this.plan.scrolling ? this.height : this.columns * this.column);
    const box = anchor && firstBox(anchor);
    return box ? Math.max(0, this.along(box)[0]) : 0;
  }
  /** How long one column and the space beside it are. */
  get column() { return this.vertical ? this.size : this.size / this.plan.count; }
  columnOf(anchor) {
    const column = typeof anchor === 'number' ? anchor * this.columns + 1e-6 : (this.offsetOf(anchor) + 1) / this.column;
    return Math.min(this.columns - 1, Math.max(0, Math.floor(column)));
  }
  pageOf(anchor) { return Math.floor(this.columnOf(anchor) / this.plan.count); }
  /** How much of the chapter comes before a passage, down to its line. */
  shareOf(anchor) {
    if (this.plan.scrolling) return this.offsetOf(anchor) / Math.max(1, this.height);
    const box = firstBox(anchor), {width, height} = this.plan, down = box ? this.vertical ? 1 - box.right / width : box.top / height : 0;
    return (this.columnOf(anchor) + Math.min(0.99, Math.max(0, down))) / this.columns;
  }
  turnTo(page) {
    this.page = page;
    const at = page * this.size;
    if (this.vertical) this.window.scrollTop = at;
    else this.window.scrollLeft = this.rightToLeft ? (this.pages - 1) * this.size - at : at;
  }
  /** The page nearest to where something else, such as a screen reader, scrolled the window. */
  get scrolledTo() {
    const at = this.vertical ? this.window.scrollTop : this.window.scrollLeft, page = at / this.size;
    return this.rightToLeft ? this.pages - 1 - page : page;
  }
  /** The text between two distances along the chapter. */
  textBetween(start, end) {
    const {doc} = this;
    const place = target => this.along(target.getBoundingClientRect());
    const whole = doc.createRange();
    const walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {acceptNode: node => {
      if (node.nodeType === Node.ELEMENT_NODE) {
        if (/^(script|style)$/i.test(node.localName)) return NodeFilter.FILTER_REJECT;
        const [from, to] = place(node);
        if (to < start || from > end) return NodeFilter.FILTER_REJECT;
        return from >= start && to <= end && (to > from || /^(img|svg|video|hr)$/i.test(node.localName)) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
      }
      if (!node.nodeValue.trim()) return NodeFilter.FILTER_SKIP;
      whole.selectNodeContents(node);
      const [from, to] = place(whole);
      return to > start && from < end ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
    }});
    let first = null, last = null;
    for (let node; (node = walker.nextNode());) { first ??= node; last = node; }
    const range = doc.createRange();
    if (!first) return this.#textBefore(start);
    // The first letter drawn on the far side of an edge.
    const letter = (node, edge) => {
      let low = 0, high = node.length;
      while (low < high) {
        const middle = (low + high) >> 1, drawn = boxed(node, middle, high);
        if (drawn < high && this.along(letterBox(node, drawn))[0] < edge - 1) low = drawn + 1; else high = middle;
      }
      return boxed(node, low);
    };
    const text = node => node.nodeType === Node.TEXT_NODE;
    if (text(first)) range.setStart(first, Math.min(letter(first, start), Math.max(0, first.length - 1))); else range.setStart(first, 0);
    if (text(last)) range.setEnd(last, letter(last, end)); else range.setEnd(last, last.childNodes.length);
    return range;
  }
  /** The end of the text before a blank stretch, or the start of a chapter without any. */
  #textBefore(start) {
    const {doc} = this, range = doc.createRange(), walker = doc.createTreeWalker(doc.body, NodeFilter.SHOW_TEXT);
    let before = null;
    for (let node; (node = walker.nextNode());) {
      if (!node.nodeValue.trim()) continue;
      range.selectNodeContents(node);
      if (this.along(range.getBoundingClientRect())[1] > start) break;
      before = node;
    }
    if (before) range.setStart(before, before.length); else range.selectNodeContents(doc.body);
    range.collapse(true);
    return range;
  }
  /** Laid out but not on show. */
  get away() { return this.window.classList.contains('away'); }
  set away(away) {
    this.window.classList.toggle('away', away);
    // WebKit would go on telling VoiceOver that a chapter loaded out of sight is empty.
    this.doc?.body.setAttribute('aria-hidden', String(away));
  }
  remove() { this.watch?.disconnect(); this.window.remove(); }
}

export class Pages extends EventTarget {
  #leaves = new Map();
  #loading = new Map();
  #plan; #css = ['', ''];
  #move = 0;
  #held = null;
  #touching = false;
  #idle;
  anchor = 0;
  current = null;
  constructor(host, sections, {prepare, fit, plan}) {
    super();
    this.host = host; this.sections = sections; this.prepare = prepare; this.fit = fit; this.makePlan = plan;
    this.#listen(window, true);
    addEventListener('scroll', this.#scrolled, {passive: true});
  }
  #listen(target, on) {
    for (const name of ['touchstart', 'touchend', 'touchcancel']) target[on ? 'addEventListener' : 'removeEventListener'](name, this.#touched, {passive: true});
  }
  #touched = ({touches}) => { this.#touching = touches.length > 0; if (!this.#touching) this.#rest(); };
  /** Whether work that can wait should. */
  get busy() { return this.#touching || !!this.#held; }
  open(index) { return this.#dressed(this.#leaves.get(index)); }
  get leaves() { return this.#leaves.values(); }
  #dress(leaf) {
    leaf.stale = false;
    leaf.style(this.#css); leaf.layout({...this.makePlan(leaf.vertical), fit: this.fit});
    if (leaf !== this.current && !this.scrolling) leaf.turnTo(Math.min(leaf.page, leaf.pages - 1));
  }
  #dressed(leaf) { if (leaf?.stale) this.#dress(leaf); return leaf; }
  /** The chapter on show changes at once; the ones around it follow when there is a moment, or when they are asked for. */
  #catchUp() {
    clearTimeout(this.#late);
    const stale = [...this.#leaves.values()].find(leaf => leaf.stale);
    if (stale) this.#late = setTimeout(() => { if (!this.busy) this.#dressed(stale); this.#catchUp(); }, 120);
  }
  #late;

  get index() { return this.current?.index ?? -1; }
  get scrolling() { return !!this.#plan?.scrolling; }
  neighbour(index, step) {
    for (let at = index + step; at >= 0 && at < this.sections.length; at += step) if (this.sections[at].linear !== 'no' && !(this.scrolling && this.#broken.has(at))) return at;
    return -1;
  }
  get atStart() { return !this.current || this.neighbour(this.index, -1) < 0 && (this.scrolling ? scrollY <= 1 : this.current.page === 0); }
  get atEnd() {
    if (!this.current) return false;
    if (!this.scrolling) return this.neighbour(this.index, 1) < 0 && this.current.page >= this.current.pages - 1;
    // After a jump, chapters from the place before can still be below this one.
    for (let at = this.index; (at = this.neighbour(at, 1)) >= 0;) if (!this.#shown(at)) return false;
    return scrollY + innerHeight >= document.documentElement.scrollHeight - 2;
  }

  // MARK: Chapters

  /** The chapter, loaded and laid out. */
  async leaf(index) {
    const ready = this.open(index);
    if (ready) return ready;
    if (!this.#loading.has(index)) this.#loading.set(index, this.#open(index).finally(() => this.#loading.delete(index)));
    return this.#loading.get(index);
  }
  async #open(index) {
    const source = await this.sections[index].load();
    const leaf = new Leaf(index);
    leaf.away = true;
    this.#place(leaf);
    try { await leaf.load(source, doc => this.prepare(doc, index, true)); } catch (error) { leaf.remove(); throw error; }
    this.#listen(leaf.doc, true);
    this.#dress(leaf);
    // Pictures and fonts can still change how long a chapter is.
    leaf.watch = new ResizeObserver(() => { if (!leaf.stale && leaf.measure()) this.#settle(leaf); });
    leaf.watch.observe(leaf.doc.body);
    leaf.doc.fonts?.ready.then(() => { if (!leaf.stale && leaf.measure()) this.#settle(leaf); });
    leaf.window.addEventListener('scroll', () => this.#nudged(leaf));
    this.#leaves.set(index, leaf);
    this.dispatchEvent(new CustomEvent('leaf', {detail: leaf}));
    return leaf;
  }
  /** In a long scroll the chapters follow one another; as pages they lie on top of one another. */
  #place(leaf) {
    this.host.insertBefore(leaf.window, [...this.host.children].find(other => Number(other.dataset.index) > leaf.index) ?? null);
  }
  #settle(leaf) {
    if (leaf === this.current && !this.#held) this.#return(); else if (!this.scrolling) leaf.turnTo(Math.min(leaf.page, leaf.pages - 1));
    this.dispatchEvent(new CustomEvent('leaf', {detail: leaf}));
  }
  /** Keeps the chapters around the open one and lets the others go. */
  #tend() {
    const index = this.index;
    if (index < 0) return;
    const before = this.neighbour(index, -1), after = this.neighbour(index, 1), keep = this.#near();
    if (this.#held) keep.add(this.#held.index);
    for (const [other, leaf] of this.#leaves) if (!keep.has(other)) {
      if (this.scrolling) { if (this.#touching) continue; this.#shift(() => leaf.remove()); } else leaf.remove();
      this.#leaves.delete(other);
    }
    const open = async other => {
      if (other < 0 || (this.scrolling ? this.#shown(other) : this.#leaves.has(other))) return;
      const leaf = await this.leaf(other);
      if (this.scrolling && this.#near().has(other)) this.#shift(() => { leaf.away = false; });
    };
    if (!this.scrolling || !this.#touching) open(before).catch(() => {});
    if (!this.scrolling) { open(after).catch(() => {}); return; }
    this.#fill(open);
  }
  #shown(index) { return this.#leaves.get(index)?.away === false; }
  #near() {
    const {index} = this;
    return new Set(index < 0 ? [] : [index, this.neighbour(index, -1), ...this.scrolling ? this.#ahead() : [this.neighbour(index, 1)]]);
  }
  #filling = 0; #broken = new Set();
  async #fill(open) {
    const run = ++this.#filling;
    for (let next; run === this.#filling && this.scrolling && (next = this.#ahead().find(other => !this.#shown(other))) !== undefined;) {
      await open(next).catch(() => this.#broken.add(next));
    }
  }
  /** The chapters to have ready below the open one: two, or as many short ones as it takes to have somewhere to scroll to. */
  #ahead() {
    const list = [];
    let room = 0;
    for (let at = this.index; (at = this.neighbour(at, 1)) >= 0 && (list.length < 2 || room < innerHeight * 2);) {
      list.push(at);
      // One chapter at a time, so none shows up below a gap.
      if (!this.#shown(at)) break;
      const leaf = this.#leaves.get(at);
      room += leaf.height + parseFloat(getComputedStyle(leaf.window).marginBottom);
    }
    return list;
  }
  /** Chapters that come or go above the page must not move the text being read. */
  #shift(change) {
    const {current} = this, was = current?.window.getBoundingClientRect().top ?? 0;
    change();
    const moved = (current?.window.getBoundingClientRect().top ?? 0) - was;
    if (moved) scrollBy(0, moved);
  }

  // MARK: Layout

  /** Applies a style or a new size and comes back to the passage that was open. */
  arrange(css) {
    this.return();
    if (css) this.#css = css;
    this.#plan = this.makePlan(false);
    document.documentElement.classList.toggle('scrolling', this.scrolling);
    for (const leaf of this.#leaves.values()) {
      if (this.scrolling || leaf === this.current) this.#dress(leaf); else leaf.stale = true;
      leaf.away = !this.scrolling && leaf !== this.current;
    }
    this.#catchUp();
    if (this.current) { this.#return(); this.#tend(); this.#moved('layout'); }
  }
  #return() { this.#show(this.current, this.anchor); }

  // MARK: Moving

  async goTo({index, anchor = 0}, reason = 'jump') {
    const move = ++this.#move;
    const leaf = await this.leaf(index);
    if (move !== this.#move) return;
    this.#held = null;
    const target = (typeof anchor === 'function' ? anchor(leaf.doc) : anchor) ?? 0;
    this.#show(leaf, target);
    this.anchor = target;
    this.#moved(reason);
    this.#tend();
  }
  #show(leaf, anchor) {
    const before = this.current;
    this.current = leaf;
    if (this.scrolling) {
      leaf.away = false;
      this.#expected = Math.max(0, leaf.window.getBoundingClientRect().top + scrollY + leaf.offsetOf(anchor) - this.#plan.top);
      scrollTo(0, this.#expected);
      return;
    }
    leaf.turnTo(leaf.pageOf(anchor));
    if (before !== leaf) { leaf.away = false; if (before) before.away = true; }
  }
  #expected = -1;

  /**
   * Shows the next or previous page without going there yet, for a page that turns under a finger. `keep` makes it the
   * place of the reader and `return` takes it back.
   */
  async peek(step) {
    if (this.scrolling || !this.current) return false;
    const {current} = this, page = current.page + step;
    if (page >= 0 && page < current.pages) { this.#hold(); current.turnTo(page); return true; }
    const index = this.neighbour(current.index, step);
    if (index < 0) return false;
    const move = ++this.#move;
    const leaf = this.open(index) ?? await this.leaf(index);
    if (move !== this.#move) return false;
    this.#hold();
    leaf.turnTo(step > 0 ? 0 : leaf.pages - 1);
    leaf.away = false; current.away = true;
    this.current = leaf;
    return true;
  }
  #hold() { this.#held ??= {index: this.index, page: this.current.page}; }
  keep() {
    if (!this.#held) return;
    this.#held = null;
    this.anchor = this.visible();
    this.#moved('page');
    this.#tend();
  }
  return() {
    const held = this.#held, leaf = held && this.#leaves.get(held.index);
    this.#held = null;
    if (!leaf) return;
    if (leaf !== this.current) { this.current.away = true; leaf.away = false; this.current = leaf; }
    leaf.turnTo(Math.min(held.page, leaf.pages - 1));
  }
  /** The text on the page, or on the screen in a long scroll. */
  visible() {
    const {current} = this;
    if (!this.scrolling) return current.textBetween(current.page * current.size, (current.page + 1) * current.size);
    const top = -current.window.getBoundingClientRect().top + this.#plan.top;
    return current.textBetween(Math.max(0, top), top + this.#plan.height);
  }
  /** How much of the chapter comes before this page. */
  get fraction() {
    const {current} = this;
    if (!this.scrolling) return current.page * current.plan.count / current.columns;
    return Math.min(1, Math.max(0, (this.#plan.top - current.window.getBoundingClientRect().top) / Math.max(1, current.height)));
  }
  #moved(reason) { this.dispatchEvent(new CustomEvent('moved', {detail: {reason, index: this.index}})); }

  /** A screen reader, a hardware keyboard or a growing selection scrolls to what it needs; the page there opens instead. */
  #nudged(leaf) {
    if (this.scrolling || leaf !== this.current || Math.abs(leaf.scrolledTo - leaf.page) * leaf.size < 2) return;
    const offset = leaf.scrolledTo - leaf.page;
    const page = Math.min(leaf.pages - 1, Math.max(0, leaf.page + (Math.abs(offset) < 0.02 ? 0 : offset > 0 ? Math.ceil(offset - 0.02) : Math.floor(offset + 0.02))));
    const changed = page !== leaf.page;
    leaf.turnTo(page);
    if (changed && !this.#held) { this.anchor = this.visible(); this.#moved('page'); }
  }
  #scrolled = () => {
    if (!this.scrolling) { if (scrollX || scrollY) scrollTo(0, 0); return; }
    if (Math.abs(scrollY - this.#expected) < 1) return;
    this.#expected = -1;
    const line = this.#plan.top + 1;
    const shown = [...this.#leaves.values()].filter(leaf => !leaf.away).sort((one, other) => one.index - other.index);
    this.current = shown.find(leaf => leaf.window.getBoundingClientRect().bottom > line) ?? shown[shown.length - 1] ?? this.current;
    this.#rest();
  };
  #rest() {
    if (!this.scrolling) return;
    clearTimeout(this.#idle);
    this.#idle = setTimeout(() => {
      if (this.#touching || !this.current || this.#expected >= 0) return;
      this.anchor = this.visible();
      this.#moved('scroll');
      this.#tend();
    }, 200);
  }
  destroy() {
    this.#listen(window, false); removeEventListener('scroll', this.#scrolled); clearTimeout(this.#idle); clearTimeout(this.#late); this.#move++; this.#filling++;
    for (const leaf of this.#leaves.values()) leaf.remove();
    this.#leaves.clear(); this.current = null;
    document.documentElement.classList.remove('scrolling');
  }
}
