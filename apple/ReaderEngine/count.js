import { Leaf } from './pages.js';

const pause = milliseconds => new Promise(resolve => setTimeout(resolve, milliseconds));

/**
 * Counts the pages of the whole book behind the scenes, a chapter at a time, because only laying a chapter out tells how
 * long it is. Counts belong to one look and size of page, which `key` names.
 */
export class PageCount {
  #run = 0;
  constructor(book) { Object.assign(this, book); }
  stop() { this.#run++; this.host.replaceChildren(); this.key = null; this.pages = null; }
  async start(key, {css, plan, fit, known}) {
    if (key === this.key) return;
    this.stop();
    const run = this.#run;
    this.key = key;
    const earlier = known?.find(counted => counted.key === key && counted.pages.length === this.sections.length);
    if (earlier) { this.#finish(earlier); return; }
    await pause(600);
    const pages = this.sections.map(() => 0), places = {};
    for (const [index, section] of this.sections.entries()) {
      if (section.linear === 'no') continue;
      while (run === this.#run && (this.busy() || document.hidden)) await pause(120);
      if (run !== this.#run) return;
      try {
        let leaf = this.nearby(index), own = false;
        if (!leaf) {
          own = true;
          leaf = new Leaf(index);
          this.host.append(leaf.window);
          await leaf.load(await section.load(), doc => this.prepare(doc, index));
          if (run !== this.#run) { leaf.remove(); return; }
          leaf.style(css); leaf.layout({...plan(leaf.vertical), fit});
          await Promise.race([leaf.doc.fonts?.ready, pause(400)]);
          if (run !== this.#run) { leaf.remove(); return; }
          leaf.measure();
        }
        pages[index] = leaf.columns;
        for (const {id, anchor} of this.entries(index)) {
          const place = anchor?.(leaf.doc);
          places[id] = place ? leaf.columnOf(place) : 0;
        }
        if (own) { leaf.remove(); this.release(index); }
      } catch { pages[index] = 1; this.host.replaceChildren(); }
      if (run !== this.#run) return;
      await pause(0);
      if (run !== this.#run) return;
    }
    this.#finish({key, pages, places});
  }
  #finish(counted) {
    let sum = 0;
    this.before = counted.pages.map(count => { const before = sum; sum += count; return before; });
    this.pages = counted.pages; this.places = counted.places; this.total = sum;
    this.counted(counted);
  }
}
