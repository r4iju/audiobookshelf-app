// What the reader asks of a book once it is open: where a link, a saved place or a share of the book leads, which
// contents entry a passage falls under, and the marks drawn over passages.
import * as CFI from './vendor/foliate/epubcfi.js';
import { TOCProgress, SectionProgress } from './vendor/foliate/progress.js';
import { Marks } from './marks.js';

function languageOf(book) {
  try {
    const locale = new Intl.Locale([book.metadata?.language].flat()[0]);
    return {code: locale.toString(), direction: /^(ja|zh|ko)$/.test(locale.language) ? '' : (locale.getTextInfo?.() ?? locale.textInfo)?.direction ?? ''};
  } catch { return {code: '', direction: ''}; }
}

export class BookView {
  #contents = new TOCProgress();
  #shares;
  #language;
  #marks = [];
  /** The passage a search led to, while it shows. */
  #found = null;
  constructor(book) { this.book = book; this.#language = languageOf(book); this.#shares = new SectionProgress(book.sections, 1500, 1600); }
  async open() {
    const {book} = this;
    if (book.splitTOCHref && book.getTOCFragment) await this.#contents.init({
      toc: book.toc ?? [], ids: book.sections.map(section => section.id), splitHref: book.splitTOCHref.bind(book), getFragment: book.getTOCFragment.bind(book),
    });
  }
  /** A chapter that names no language of its own is in the book's. */
  speak({documentElement: root}) {
    if (!root.lang) root.lang = this.#language.code;
    if (!root.dir && this.#language.direction) root.dir = this.#language.direction;
  }
  /** Sends a chapter's links here instead of anywhere else. */
  adopt(doc, index, {link, external}) {
    const {book} = this;
    doc.addEventListener('click', event => {
      const a = event.target.closest?.('a[href]');
      if (!a) return;
      event.preventDefault();
      const href = book.sections[index]?.resolveHref?.(a.getAttribute('href')) ?? a.getAttribute('href');
      if (book.isExternal?.(href)) external(href); else link(a, href);
    });
  }

  locationOf(index, range) {
    const base = this.book.sections[index].cfi ?? CFI.fake.fromIndex(index);
    return range ? CFI.joinIndir(base, CFI.fromRange(range)) : base;
  }
  resolve(cfi) {
    if (this.book.resolveCFI) return this.book.resolveCFI(cfi);
    const parts = CFI.parse(cfi), index = CFI.fake.toIndex((parts.parent ?? parts).shift());
    return {index, anchor: doc => CFI.toRange(doc, parts)};
  }
  share(fraction) { const [index, anchor] = this.#shares.getSection(fraction); return {index, anchor}; }
  entryAt(index, range) { return this.#contents.getProgress(index, range); }

  /** The reader's highlights and bookmarks, in the order of the book. They stay with their passage while its chapter comes and goes. */
  set marks(list) {
    this.#marks = list.flatMap(mark => { try { const at = this.resolve(mark.place); return at.index >= 0 ? [{...mark, ...at}] : []; } catch { return []; } })
      .sort((one, other) => CFI.compare(one.place, other.place));
  }
  get marks() { return this.#marks; }
  /** Marks a passage, or none, and says which chapters that changes. */
  find(place) {
    const was = this.#found;
    this.#found = place && {...this.resolve(place), color: 'found'};
    return [was?.index, this.#found?.index];
  }
  /** Draws the marks of a chapter that is open. */
  drawMarks(leaf, look) {
    const mine = [...this.#marks.filter(mark => mark.kind === 'highlight'), this.#found].filter(mark => mark?.index === leaf.index);
    if (!mine.length && !leaf.marks) return;
    leaf.marks ??= new Marks(leaf, look);
    leaf.marks.set(mine.flatMap(({anchor, ...mark}) => {
      // A passage that no longer exists has nothing to mark.
      try { const range = anchor(leaf.doc); return range?.startContainer ? [{...mark, range}] : []; } catch { return []; }
    }));
  }
}
