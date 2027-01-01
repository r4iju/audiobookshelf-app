// Lays out EPUB, MOBI and AZW3 books and tells the native reader where the reader is. Saved places keep the formats
// every client already understands: a CFI for EPUB and mobi:1:<section>:<block> for MOBI and AZW3.
import './vendor/foliate/view.js';
import { isCFI } from './vendor/foliate/epubcfi.js';
import { Overlayer } from './vendor/foliate/overlayer.js';
import { openEPUB, openMOBI } from './archives.js';
import { foldQuery, matches } from './search.js';

const BLOCKS = 'p,h1,h2,h3,h4,h5,h6,li,blockquote,pre,figure,img,table,dt,dd';
const blocksOf = doc => [...doc.body.querySelectorAll(BLOCKS)].filter(block => !block.querySelector(BLOCKS));
const LONGEST_NOTE = 2000;
const MOST_RESULTS = 200;
/** How many pages the way back to where a jump started stays on offer. */
const RETURN_PAGES = 5;

const report = value => window.webkit.messageHandlers.reader.postMessage(value);
const failed = error => report({error: String(error?.message || error)});

let book, view, format, style, sizes, total, vertical, paired;
let opened = false, last = null, home = null, pagesSinceJump = 0;
let moving = Promise.resolve(), turning = Promise.resolve(), searching = 0, marked = null;

const fixed = () => view.isFixedLayout;
const host = () => document.getElementById('viewer');

export async function openBook(file, options) {
  opened = false; last = home = marked = null; searching++;
  view?.close(); view?.remove(); book?.destroy?.();
  ({format, style} = options);
  book = format === 'epub' ? await openEPUB(file) : await openMOBI(file);
  // The paginator's own style sheet rewriting needs regular expressions the oldest supported systems cannot compile.
  const styles = book.transformTarget;
  if (styles) {
    styles.addEventListener('data', ({detail}) => {
      if (detail.type === 'text/css') detail.data = Promise.resolve(detail.data).then(columnCSS);
    });
    book.transformTarget = null;
  }
  for (const section of book.sections) keepLoaded(section);
  if (!book.sections.some(section => section.linear !== 'no')) throw Error('No readable sections');
  sizes = book.sections.map(section => section.linear !== 'no' && section.size > 0 ? section.size : 0);
  total = sizes.reduce((sum, size) => sum + size, 0) || 1;
  // Upright Japanese and Chinese run down the page; their column length is the page height, not a measure to limit.
  vertical = book.dir === 'rtl' && /^(ja|zh)/i.test([book.metadata?.language].flat()[0] ?? '');
  paired = columns() === 2;
  await mount();

  const saved = options.location ? resolveLocation(options.location) : null;
  let known = !options.location;
  if (saved) {
    try { await view.renderer.goTo(saved); known = !!view.renderer.getContents().length; }
    catch { known = false; }
  }
  if (!saved || !known) await view.renderer.goTo({index: book.sections.findIndex(section => section.linear !== 'no'), anchor: 0});
  report({contents: await contents(), rightToLeft: book.dir === 'rtl', warning: !known});
  opened = true;
  measure({save: known, location: known ? options.location : null});
  report({ready: true});
  prefetch();
}

async function mount() {
  view?.close(); view?.remove();
  if (book.rendition?.layout === 'pre-paginated') book.rendition.spread = paired ? (book.rendition.spread === 'none' ? undefined : book.rendition.spread) : 'none';
  view = document.createElement('foliate-view');
  host().replaceChildren(view);
  view.addEventListener('load', ({detail: {doc}}) => sectionLoaded(doc));
  view.addEventListener('link', followLink);
  view.addEventListener('external-link', event => { event.preventDefault(); report({link: event.detail.href}); });
  view.addEventListener('draw-annotation', ({detail: {draw}}) => draw(Overlayer.highlight, {color: style.highlight}));
  await view.open(book);
  view.renderer.addEventListener('relocate', relocated);
  view.renderer.addEventListener('create-overlayer', ({detail: {doc}}) => countPages(doc));
  layout();
}

let damaged;
/** Stands in for a chapter that cannot be read, so the book can still be turned past it. */
const damagedPage = () => damaged ||= URL.createObjectURL(new Blob(['<!DOCTYPE html><title></title><p style="text-align: center">\u26a0\ufe0e</p>'], {type: 'text/html'}));

/** Keeps the sections around the page ready, so turning into the next chapter does not wait for it. */
function keepLoaded(section) {
  const {load, unload} = section;
  if (!load) { section.linear = 'no'; section.load = () => null; return; }
  let loaded;
  section.load = () => loaded ||= Promise.resolve(load.call(section)).then(page => {
    section.damaged = false;
    return page;
  }, error => {
    loaded = null;
    if (!opened) throw error;
    section.damaged = true;
    return damagedPage();
  });
  section.unload = () => {};
  section.release = () => { if (loaded) { loaded = null; unload?.call(section); } };
}
let prefetching;
function prefetch() {
  clearTimeout(prefetching);
  prefetching = setTimeout(() => {
    if (!last) return;
    book.sections.forEach((section, index) => {
      if (Math.abs(index - last.index) > 2) section.release?.();
      else if (section.linear !== 'no') section.load().catch(() => {});
    });
  }, 250);
}

const columnCSS = css => css
  .replace(/([{\s;])-epub-/gi, '$1')
  .replace(/(\d*\.?\d+)vw/gi, (_, share) => share * innerWidth / 100 + 'px')
  .replace(/(\d*\.?\d+)vh/gi, (_, share) => share * innerHeight / 100 + 'px')
  .replace(/page-break-(after|before|inside)\s*:/gi, '-webkit-column-break-$1:')
  .replace(/break-(after|before|inside)\s*:\s*(avoid-)?page/gi, (_, side, avoid) => `break-${side}: ${avoid ?? ''}column`);

// MARK: Appearance

function columns() {
  if (style.spread === 'none' || innerWidth <= innerHeight || vertical) return 1;
  return style.spread === 'always' || innerWidth >= 680 ? 2 : 1;
}

function layout() {
  const {renderer} = view;
  if (fixed()) {
    renderer.setAttribute('zoom', 'fit-page');
    return;
  }
  const count = columns(), long = Math.max(innerWidth, innerHeight);
  const measureWidth = Math.max(480, Math.round(36 * 18 * style.scale / 100));
  const set = (name, value) => { if (renderer.getAttribute(name) !== value) renderer.setAttribute(name, value); };
  set('margin', '8px');
  set('gap', style.gap + '%');
  set('max-block-size', long + 'px');
  set('max-inline-size', (vertical ? long : count === 2 ? Math.ceil(innerWidth / 2) : measureWidth) + 'px');
  set('max-column-count', String(count));
  if (style.animated) renderer.setAttribute('animated', ''); else renderer.removeAttribute('animated');
  renderer.setStyles(css());
  // A new size reaches the columns a frame or two after the window.
  requestAnimationFrame(() => requestAnimationFrame(() => { for (const {doc} of renderer.getContents()) if (doc) fitColumn(doc); }));
}

let counting = false;
/**
 * Runs when a chapter first has its columns, before it is drawn. The paginator counts that chapter's pages
 * before its page width applies, so it counts again here; otherwise the place it goes to next is measured wrong.
 */
function countPages(doc) {
  if (fixed()) return;
  fitColumn(doc);
  counting = true;
  try { view.renderer.render(); } finally { counting = false; }
}

function fitColumn(doc) {
  if (!doc?.body || fixed() || vertical) return;
  const available = parseFloat(doc.defaultView.getComputedStyle(doc.documentElement).columnWidth);
  if (!available) return;
  fitProse(doc, available);
  fitHeadings(doc, available);
}

/** Few words fit a line of large text, so justifying one tears holes in it. Scripts without spaces have no such holes. */
function fitProse(doc, available) {
  const prose = doc.querySelector('[data-reader-prose]');
  const spaced = !/^(ja|zh|ko|th)\b/i.test(prose?.closest('[lang]')?.lang || [book.metadata?.language].flat()[0] || '');
  doc.documentElement.toggleAttribute('data-reader-narrow', !!prose && spaced && available < 16 * parseFloat(doc.defaultView.getComputedStyle(prose).fontSize));
}

/** Large display titles shrink until their longest word fits the column, so no title breaks inside a word. */
function fitHeadings(doc, available) {
  const {getComputedStyle} = doc.defaultView;
  for (const heading of doc.body.querySelectorAll('h1,h2,h3')) {
    const set = (name, value) => value ? heading.style.setProperty(name, value, 'important') : heading.style.removeProperty(name);
    if (heading.hasAttribute('data-reader-fitted')) { set('font-size'); heading.removeAttribute('data-reader-fitted'); }
    set('width', 'min-content'); set('overflow-wrap', 'normal');
    let wide = parseFloat(getComputedStyle(heading).width), size = parseFloat(getComputedStyle(heading).fontSize);
    for (let pass = 0; pass < 3 && wide > available; pass++) {
      size *= available / wide * 0.98;
      set('font-size', size + 'px'); heading.setAttribute('data-reader-fitted', '');
      wide = parseFloat(getComputedStyle(heading).width);
    }
    set('width'); set('overflow-wrap');
  }
}

function css() {
  const {foreground, link, override, font, scale, spacing, stroke, justified} = style;
  const text = 'html,body,p,li,blockquote,dd,dt,td,th,div,span,section,article,h1,h2,h3,h4,h5,h6,a,em,i,b,strong,cite,small';
  return [`
    html { font: 18px/1.5 ui-serif, "New York", Georgia, "Hiragino Mincho ProN", serif; }
    :lang(zh) { font-family: ui-serif, "New York", Georgia, "Songti SC", serif; }
    h1, h2, h3, h4, h5, h6 { line-height: 1.25; text-align: start; break-after: avoid; break-inside: avoid; text-wrap: balance; }
    p { orphans: 2; widows: 2; }
    pre { white-space: pre-wrap; }
  `, `
    html { -webkit-text-size-adjust: ${scale}% !important; color: ${foreground}; color-scheme: ${override ? 'dark' : 'light'}; }
    html, body { background: none !important; }
    body, p, li, blockquote, dd, dt { line-height: ${spacing / 100} !important; }
    [data-reader-plate] body, [data-reader-wrapper] { display: flex !important; align-items: center !important; justify-content: center !important; float: none !important; position: static !important; break-before: auto !important; break-after: auto !important; width: 100% !important; height: 100% !important; max-width: none !important; max-height: none !important; margin: 0 !important; padding: 0 !important; border: 0 !important; background: none !important; }
    [data-reader-picture] { width: auto !important; height: 100% !important; max-width: 100% !important; margin: 0 !important; object-fit: contain; }
    svg[data-reader-picture] { width: 100% !important; }
    a:any-link { color: ${link} !important; }
    [data-reader-prose] { text-align: ${justified ? 'justify' : 'start'} !important; -webkit-hyphens: ${justified ? 'auto' : 'manual'} !important; hyphens: ${justified ? 'auto' : 'manual'} !important; -webkit-hyphenate-limit-before: 3; -webkit-hyphenate-limit-after: 3; hyphenate-limit-chars: 6 3 3; }
    [data-reader-narrow] [data-reader-prose] { text-align: start !important; }
    ${override ? `body, body *:not(a):not(a *):not(svg):not(svg *) { color: ${foreground} !important; background-color: transparent !important; border-color: currentColor !important; }` : ''}
    ${font ? `${text} { font-family: ${font} !important; }` : ''}
    ${stroke > 0 ? `body { -webkit-text-stroke: ${stroke / 100}px currentColor; }` : ''}
  `];
}

export function setStyle(next) {
  if (!view) { style = next; return; }
  style = next;
  arrange();
}

/** Fixed pages are laid out for one page or two when the book opens, so changing that opens them again in place. */
function arrange() {
  if (!opened) return;
  const pair = columns() === 2;
  if (fixed() && pair !== paired) {
    paired = pair;
    const index = last?.index ?? 0;
    opened = false;
    moving = moving.then(async () => { await mount(); await view.renderer.goTo({index}); opened = true; measure({}); })
      .catch(error => report({stopped: String(error?.message || error)}));
    return;
  }
  paired = pair;
  layout();
}
addEventListener('resize', arrange);
addEventListener('scroll', () => { if (scrollX || scrollY) scrollTo(0, 0); });

function sectionLoaded(doc) {
  if (!doc.body) return;
  plate(doc);
  // Centred and right-aligned passages keep their alignment; only running prose follows the reader's choice.
  for (const block of doc.body.querySelectorAll('p,li,dd,blockquote,div')) {
    const {textAlign, direction} = doc.defaultView.getComputedStyle(block);
    const start = direction === 'rtl' ? 'right' : 'left';
    if (['start', 'justify', start, '-webkit-auto'].includes(textAlign)) block.setAttribute('data-reader-prose', '');
  }
  listen(doc);
}

/** A page holding one picture and no words, such as a cover, shows it whole in the middle of the page. */
function plate(doc) {
  const pictures = [...doc.body.querySelectorAll('img,svg')].filter(picture => !picture.parentElement.closest('svg'));
  if (fixed() || pictures.length !== 1 || doc.body.textContent.trim()) return;
  doc.documentElement.setAttribute('data-reader-plate', '');
  pictures[0].setAttribute('data-reader-picture', '');
  for (let parent = pictures[0].parentElement; parent !== doc.body; parent = parent.parentElement) parent.setAttribute('data-reader-wrapper', '');
}

// MARK: Place

function resolveLocation(location) {
  if (format === 'epub') {
    const place = isCFI.test(location) ? view.resolveNavigation(location) : null;
    return place && place.index >= 0 ? place : null;
  }
  const [, section, block] = location.match(/^mobi:1:(\d+):(\d+)$/) ?? [];
  if (section === undefined || !book.sections[section] || book.sections[section].linear === 'no') return null;
  return {index: Number(section), anchor: doc => {
    const found = blocksOf(doc)[block];
    if (!found && block > 0) throw Error('Unknown block');
    return found ?? 0;
  }};
}

function locationOf(index, range) {
  if (format === 'epub') {
    const start = range?.cloneRange();
    start?.collapse(true);
    return view.getCFI(index, start);
  }
  // The first passage that begins on this page reopens this page; one continued from the page before would reopen that.
  const blocks = range ? blocksOf(range.startContainer.ownerDocument) : [];
  const starts = blocks.findIndex(block => range.comparePoint(block, 0) >= 0);
  const within = starts >= 0 && range.comparePoint(blocks[starts], 0) === 0;
  return `mobi:1:${index}:${Math.max(0, within ? starts : starts < 0 ? blocks.length - 1 : starts - 1)}`;
}

let shown;
function relocated({detail}) {
  const {page, pages} = view.renderer;
  // On the way to another chapter the paginator passes an empty page that is no place in the book.
  if (counting || !fixed() && pages > 2 && (page < 1 || page > pages - 2)) return;
  shown = detail;
  if (!opened) return;
  const key = placeKey();
  const jump = detail.reason === 'navigation' || !detail.reason;
  if (key === last?.key && !jump) return;
  const resized = detail.reason === 'anchor';
  if (!resized && !jump && home && ++pagesSinceJump > RETURN_PAGES) home = null;
  if (!resized && marked && !jump) unmark();
  measure({save: !resized, touched: detail.reason === 'snap'});
  prefetch();
}
const placeKey = () => `${shown?.index}:${fixed() ? '' : view.renderer.page + '/' + view.renderer.pages}`;

/** Two fixed pages side by side are one place, whichever of them the layout names. */
const sharesSpread = (index, other) => view.renderer.getSpreadOf(book.sections[index])?.index === view.renderer.getSpreadOf(book.sections[other])?.index;

function measure({save = false, touched = false, location = null}) {
  if (!shown) return;
  const {index, range, fraction = 0} = shown, {renderer} = view;
  // A chapter that could not be shown is no place to come back to.
  if (book.sections[index].damaged) save = false;
  const before = sizes.slice(0, index).reduce((sum, size) => sum + size, 0);
  const end = fixed() ? sharesSpread(index, book.sections.length - 1) : renderer.atEnd;
  const read = end ? 1 : Math.min(1, Math.max(0, (before + (Number.isFinite(fraction) ? fraction : 0) * sizes[index]) / total));
  const chapter = view.lastLocation?.tocItem;
  last = {key: placeKey(), index, location: location ?? locationOf(index, range), fraction: read};
  if (save) report({warning: false});
  report({
    place: {
      fraction: read, chapter: chapter?.label?.trim() ?? '', chapterID: chapter?.id ?? -1, left: fixed() ? -1 : pagesLeft(index, chapter),
      atStart: fixed() ? sharesSpread(index, 0) : renderer.atStart, atEnd: end, touched, back: home && home.key !== last.key ? home.fraction : -1,
      ...(save ? {location: last.location} : {}),
    },
  });
}

/** Pages after this one in the chapter, which ends at the next contents entry in this section or at the section's end. Unknown is -1. */
function pagesLeft(index, chapter) {
  const {renderer} = view, {doc} = renderer.getContents()[0] ?? {};
  const lastPage = renderer.pages - 2;
  const entries = entriesIn.get(index) ?? [];
  const next = entries[entries.findIndex(entry => entry.id === chapter?.id) + 1];
  const start = chapter && next && doc && next.anchor?.(doc);
  const rect = start?.getBoundingClientRect?.();
  if (!rect) return Math.max(0, lastPage - renderer.page);
  if (vertical || book.dir === 'rtl') return -1;
  const page = Math.floor(rect.left / renderer.size) + 1;
  return Math.max(0, (page > renderer.page ? page - 1 : lastPage) - renderer.page);
}

// MARK: Contents

let entriesIn = new Map();
async function contents() {
  entriesIn = new Map();
  const list = [];
  const visit = async (items, level) => {
    for (const item of items ?? []) {
      let place = null;
      try { place = item.href ? await book.resolveHref(item.href) : null; } catch { /* A broken entry stays listed but leads nowhere. */ }
      const known = place && place.index >= 0;
      if (known) entriesIn.set(place.index, [...entriesIn.get(place.index) ?? [], {id: item.id, anchor: place.anchor}]);
      const start = known ? sizes.slice(0, place.index).reduce((sum, size) => sum + size, 0) / total : -1;
      list.push({id: item.id, title: item.label?.trim() || '', level, start});
      await visit(item.subitems, level + 1);
    }
  };
  await visit(book.toc, 0);
  return list;
}

// MARK: Moving

function jump(to) {
  moving = moving.then(async () => {
    if (!opened) return;
    await turning;
    if (!home || pagesSinceJump > 0) home = last;
    pagesSinceJump = 0;
    unmark();
    await to();
  }).catch(failed);
}

export function goToChapter(id) {
  const find = items => { for (const item of items ?? []) { const found = item.id === id ? item : find(item.subitems); if (found) return found; } };
  const href = find(book.toc)?.href;
  if (href) jump(() => follow(href));
}
async function follow(href) {
  const place = await book.resolveHref(href);
  if (place && place.index >= 0) await view.renderer.goTo(place);
}
export function goToFraction(fraction) {
  const readable = [...book.sections.keys()].filter(index => book.sections[index].linear !== 'no');
  jump(() => fraction <= 0 ? view.renderer.goTo({index: readable[0], anchor: 0})
    : fraction >= 1 ? view.renderer.goTo({index: readable[readable.length - 1], anchor: 1})
    : view.goToFraction(fraction));
}
export function goToResult(cfi) {
  jump(async () => {
    await view.goTo(cfi);
    if (!fixed()) { marked = cfi; await view.addAnnotation({value: cfi}); }
  });
}
export function goBack() {
  const target = home;
  if (!target) return;
  moving = moving.then(async () => { await turning; home = null; unmark(); await view.renderer.goTo(resolveLocation(target.location)); }).catch(failed);
}
function unmark() {
  if (marked) view.deleteAnnotation({value: marked}).catch(() => {});
  marked = null;
}
export function turn(forward) { if (opened) turning = Promise.resolve(forward ? view.next() : view.prev()).catch(failed); }
const turnToward = right => turn(right !== (book.dir === 'rtl'));

// MARK: Touch

/** Where an event happened across the whole page, from 0 to 1. */
function across(event, doc) {
  const frame = doc.defaultView?.frameElement;
  if (!frame) return event.clientX / innerWidth;
  const box = frame.getBoundingClientRect();
  return (box.left + event.clientX * (box.width / (frame.offsetWidth || box.width))) / innerWidth;
}

function listen(doc) {
  let start = null, swiped = false, selecting = false;
  doc.addEventListener('touchstart', event => {
    const selection = doc.getSelection?.();
    selecting = !!selection && !selection.isCollapsed;
    swiped = false;
    start = event.touches.length === 1 ? {x: event.touches[0].screenX, y: event.touches[0].screenY} : null;
  }, {passive: true});
  doc.addEventListener('touchend', event => {
    const touch = event.changedTouches[0];
    if (!start || !touch || selecting || !doc.getSelection?.()?.isCollapsed) return;
    const x = touch.screenX - start.x, y = touch.screenY - start.y;
    swiped = Math.hypot(x, y) > 10;
    // The paginator follows the finger itself except where pages run down or are fixed.
    if ((fixed() || vertical) && visualViewport.scale <= 1.01 && Math.abs(x) > 40 && Math.abs(x) > Math.abs(y)) settle(() => { turnToward(x < 0); report({tapped: 'edge'}); });
  }, {passive: true});
  doc.addEventListener('click', event => {
    if (swiped || selecting || event.target.closest?.('a[href]')) return;
    const at = across(event, doc);
    settle(() => {
      if (at < 0.25) { turnToward(false); report({tapped: 'edge'}); }
      else if (at > 0.75) { turnToward(true); report({tapped: 'edge'}); }
      else report({tapped: 'middle'});
    });
  });
}
/** The paginator settles on a page in the frame after a touch ends; acting before that would be undone by it. */
const settle = action => requestAnimationFrame(() => setTimeout(action));
listen(document);

// MARK: Links and notes

function followLink(event) {
  event.preventDefault();
  const {a, href} = event.detail;
  note(a, href).then(text => text ? report({note: {text, href}}) : jump(() => follow(href))).catch(failed);
}
export function openNote(href) { jump(() => follow(href)); }

const typesOf = element => `${element?.getAttributeNS?.('http://www.idpf.org/2007/ops', 'type') ?? ''} ${element?.getAttribute?.('role') ?? ''}`;
const isRaised = element => !!element && (element.localName === 'sup' || /super|top/.test(element.ownerDocument.defaultView.getComputedStyle(element).verticalAlign));

/** The text a note reference points to, or nothing when the link leads somewhere to read instead. */
async function note(link, href) {
  const types = typesOf(link);
  if (/backlink/.test(types)) return null;
  const marker = link.textContent.trim();
  const declared = /noteref|glossref|biblioref/.test(types);
  if (!declared && !(marker.length <= 6 && (isRaised(link) || isRaised(link.parentElement) || isRaised(link.firstElementChild)))) return null;
  const place = await book.resolveHref(href);
  const doc = place && await book.sections[place.index]?.createDocument?.();
  let element = doc && place.anchor?.(doc);
  if (!element?.closest) return null;
  element = element.closest('li,aside,p,dd,blockquote,div') ?? element;
  if (element.matches('body,section,article')) return null;
  const copy = element.cloneNode(true);
  for (const extra of copy.querySelectorAll('a')) if (/backlink/.test(typesOf(extra)) || extra.textContent.trim() === marker || /^[\u2190-\u21ff\ufe0e\ufe0f\s]+$/.test(extra.textContent)) extra.remove();
  const text = copy.textContent.replace(/\s+/g, ' ').trim();
  return text && text.length <= LONGEST_NOTE ? text : null;
}

// MARK: Search

export async function search(id, text) {
  const current = ++searching;
  const query = foldQuery(text);
  let found = 0;
  if (query) for (const [index, section] of book.sections.entries()) {
    if (section.linear === 'no' || !section.createDocument) continue;
    let results = [];
    try {
      const doc = await section.createDocument();
      if (current !== searching) return;
      for (const {range, before, match, after} of matches(doc, query)) {
        results.push({place: view.getCFI(index, range), chapter: view.getProgressOf(index, range).tocItem?.label?.trim() ?? '', before, match, after});
        if (++found >= MOST_RESULTS) break;
      }
    } catch { /* One damaged section does not hide the matches in the rest of the book. */ }
    if (results.length) report({results, search: id});
    if (found >= MOST_RESULTS) break;
    await new Promise(resolve => setTimeout(resolve));
    if (current !== searching) return;
  }
  report({searched: id});
}
export function stopSearch() { searching++; }
