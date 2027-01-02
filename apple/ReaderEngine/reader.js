// Lays out EPUB, MOBI and AZW3 books and tells the native reader where the reader is. Saved places keep the formats
// every client already understands: a CFI for EPUB and mobi:1:<section>:<block> for MOBI and AZW3.
import './vendor/foliate/fixed-layout.js';
import { isCFI } from './vendor/foliate/epubcfi.js';
import { openEPUB, openMOBI } from './archives.js';
import { foldQuery, matches } from './search.js';
import { BookView } from './view.js';
import { Pages } from './pages.js';
import { PageCount } from './count.js';
import { wordsIn } from './marks.js';

const BLOCKS = 'p,h1,h2,h3,h4,h5,h6,li,blockquote,pre,figure,img,table,dt,dd';
const blocksOf = doc => [...doc.body.querySelectorAll(BLOCKS)].filter(block => !block.querySelector(BLOCKS));
const LONGEST_NOTE = 2000;
const MOST_RESULTS = 200;
/** How many pages the way back to where a jump started stays on offer. */
const RETURN_PAGES = 5;

const report = value => window.webkit.messageHandlers.reader.postMessage(value);
const failed = error => report({error: String(error?.message || error)});

let book, view, format, style, sizes, total, vertical, paired;
/** The chapters as pages, or `fixed` for a book whose pages are finished drawings. Only one of them is there. */
let pages, fixed, count;
/** Counting pages means loading every chapter, and Kindle books only let go of one when they close. */
const MOST_COUNTED = 64 << 20;
let heavy = false;
let opened = false, last = null, home = null, pagesSinceJump = 0, known = [];
let moving = Promise.resolve(), searching = 0;

const host = () => document.getElementById('viewer');
const painted = () => Promise.race([
  new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))), new Promise(resolve => setTimeout(resolve, 200)),
]);

export async function openBook(file, options) {
  opened = false; last = home = null; searching++;
  clear(); book?.destroy?.();
  ({format, style} = options); heavy = format !== 'epub' && file.size > MOST_COUNTED; known = options.counted ?? [];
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
  view = new BookView(book);
  await view.open();
  view.marks = options.marks ?? [];
  const list = await contents();
  mount();

  const saved = options.location ? resolveLocation(options.location) : null;
  let understood = !options.location;
  if (saved) try { await goTo(saved); understood = true; } catch { understood = false; }
  if (!saved || !understood) await goTo({index: book.sections.findIndex(section => section.linear !== 'no'), anchor: 0});
  report({contents: list, rightToLeft: book.dir === 'rtl', scrolls: !fixed && !vertical, highlights: !fixed, order: view.marks.map(mark => mark.id), warning: !understood});
  if (fixed) numberDrawings();
  opened = true;
  measure({save: understood, location: understood ? options.location : null});
  await painted();
  report({ready: true});
  tidy();
}

function clear() {
  count?.stop(); pages?.destroy();
  pages = fixed = count = null;
  host().replaceChildren();
}

function mount() {
  clear();
  if (book.rendition?.layout === 'pre-paginated') {
    book.rendition.spread = paired ? (book.rendition.spread === 'none' ? undefined : book.rendition.spread) : 'none';
    fixed = document.createElement('foliate-fxl');
    fixed.addEventListener('load', ({detail: {doc, index}}) => prepare(doc, index, true));
    fixed.addEventListener('relocate', ({detail}) => { drawnIndex = detail.index; });
    fixed.setAttribute('zoom', 'fit-page');
    fixed.open(book);
    host().append(fixed);
    layout();
    return;
  }
  pages = new Pages(host(), book.sections, {prepare, fit, plan});
  pages.addEventListener('leaf', ({detail}) => view.drawMarks(detail, look));
  pages.addEventListener('moved', ({detail}) => relocated(detail.reason));
  count = new PageCount({
    sections: book.sections, host: document.getElementById('measure'), prepare,
    nearby: index => pages.open(index), busy: () => !opened || pages.busy, entries: index => entriesIn.get(index) ?? [],
    release: index => { if (Math.abs(index - (last?.index ?? 0)) > 2) book.sections[index].release?.(); },
    counted,
  });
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
function tidy() {
  for (const [index, section] of book.sections.entries()) if (Math.abs(index - last.index) > 2) section.release?.();
}

const columnCSS = css => css
  .replace(/([{\s;])-epub-/gi, '$1')
  .replace(/(\d*\.?\d+)vw/gi, (_, share) => share * display().width / 100 + 'px')
  .replace(/(\d*\.?\d+)vh/gi, (_, share) => share * display().height / 100 + 'px')
  .replace(/page-break-(after|before|inside)\s*:/gi, '-webkit-column-break-$1:')
  .replace(/break-(after|before|inside)\s*:\s*(avoid-)?page/gi, (_, side, avoid) => `break-${side}: ${avoid ?? ''}column`);

// MARK: Appearance

/** The size the page is laid out at. While a phone turns, WebKit can go on giving the window the size it had before. */
const display = () => ({width: document.documentElement.clientWidth, height: document.documentElement.clientHeight});

function columns() {
  const {width, height} = display();
  if (style.spread === 'none' || width <= height || vertical) return 1;
  return style.spread === 'always' || width >= 680 ? 2 : 1;
}

/** The part of the screen text is laid out in, which leaves the margins and everything around the page alone. */
function plan(upright) {
  const {insets} = style, scrolling = style.flow === 'scroll' && !vertical;
  const beside = upright || scrolling ? 1 : columns();
  const whole = display(), available = whole.width - insets.left - insets.right, height = whole.height - insets.top - insets.bottom;
  const margin = Math.max(16, Math.round(available / beside * style.margin / 100));
  const measureWidth = Math.max(480, Math.round(36 * 18 * style.scale / 100)) + margin * 2;
  const width = Math.floor((upright ? available : Math.min(available, beside * measureWidth)) / beside) * beside;
  return {scrolling, count: beside, width, height: Math.max(120, height), left: insets.left + Math.round((available - width) / 2), top: insets.top, margin};
}

function layout() {
  const {insets} = style, {documentElement: root} = document;
  for (const [side, size] of Object.entries(insets)) root.style.setProperty('--' + side, size + 'px');
  root.style.setProperty('--secondary', style.secondary);
  root.style.setProperty('--page', style.page);
  if (fixed) return;
  pages.arrange(css());
  const {scrolling, ...shape} = plan(vertical), numbered = count.pages;
  if (scrolling || heavy) count.stop();
  else {
    const {font, scale, spacing, stroke, letters, words, justified} = style;
    count.start(JSON.stringify([LAYOUT, shape, font, scale, spacing, stroke, letters, words, justified]), {css: css(), plan, fit, known}).catch(failed);
  }
  // Numbers of the earlier layout are wrong in this one.
  if (numbered && !count.pages) { report({pages: {total: 0, sections: [], chapters: []}}); if (opened) measure({}); }
  drawNumbers();
}

function counted(result) {
  if (!known.includes(result)) { known = [result, ...known].slice(0, 4); report({counted: result}); }
  const starts = sizes.map((size, index) => [sizes.slice(0, index).reduce((sum, value) => sum + value, 0) / total, count.before[index], count.pages[index]]);
  const chapters = [...entriesIn].flatMap(([index, entries]) => entries.map(({id}) => [id, count.before[index] + (count.places[id] ?? 0) + 1]));
  report({pages: {total: count.total, sections: starts.filter((_, index) => count.pages[index]), chapters}});
  drawNumbers();
  if (opened) measure({});
}

/** A book of finished drawings has one page to a section. */
function numberDrawings() {
  const sections = sizes.map((_, index) => [sizes.slice(0, index).reduce((sum, value) => sum + value, 0) / total, index, 1]);
  report({pages: {total: sizes.length, sections, chapters: [...entriesIn].flatMap(([index, entries]) => entries.map(({id}) => [id, index + 1]))}});
}

/** The number of the first page on show, counted from one, or nothing while the book is still being counted. */
const pageNumber = () => fixed ? drawnIndex + 1 : pages && !pages.scrolling && count.pages ? count.before[pages.index] + pages.current.page * plan(pages.current.vertical).count + 1 : 0;

/** What is printed around the text turns with its page: the numbers under it, like in print, and the ribbon of a bookmark. */
function drawNumbers() {
  drawRibbon();
  const row = document.getElementById('numbers'), number = pages?.current ? pageNumber() : 0;
  if (!number) { row.replaceChildren(); return; }
  const {count: beside, left, width} = plan(pages.current.vertical), digits = new Intl.NumberFormat(style.locale, {useGrouping: false});
  Object.assign(row.style, {left: left + 'px', width: width + 'px'});
  const numbers = Array.from({length: beside}, (_, side) => {
    const label = document.createElement('span');
    const filled = pages.current.page * beside + side < pages.current.columns;
    label.textContent = filled ? digits.format(number + side) : '';
    return label;
  });
  row.style.direction = book.dir === 'rtl' ? 'rtl' : 'ltr';
  row.replaceChildren(...numbers);
}

/** The controls stand where the ribbon hangs, and say themselves that the page is marked. */
let controls = false;
export function setControls(shown) { controls = shown; drawRibbon(); }
function drawRibbon() {
  const ribbon = document.getElementById('ribbon'), shown = !controls && !!pages?.current && !pages.scrolling && bookmarksHere().length > 0;
  ribbon.hidden = !shown;
  if (!shown) return;
  const {left, width, margin} = plan(pages.current.vertical), {insets, ribbon: clear} = style;
  const side = book.dir === 'rtl'
    ? Math.max(clear.left, left + Math.max(4, margin - 22))
    : Math.min(display().width - clear.right - 18, left + width - Math.max(22, margin));
  Object.assign(ribbon.style, {left: side + 'px', height: Math.max(20, Math.min(54, insets.top - 8)) + 'px'});
}

/** What a chapter needs each time its columns change. */
function fit(doc, leaf) {
  fitSize(doc);
  if (leaf.vertical) return;
  const {width, count: beside, margin} = leaf.plan, available = width / beside - margin * 2;
  fitProse(doc, available);
  fitHeadings(doc, available);
}

const roots = new WeakMap();
/** The size of the text hangs on the chapter's base size. WebKit's own text scaling enlarges anything in italics twice. */
function fitSize(doc) {
  const {documentElement: root} = doc;
  if (!roots.has(doc)) roots.set(doc, parseFloat(doc.defaultView.getComputedStyle(root).fontSize));
  root.style.setProperty('--reader-scale', style.scale / 100);
  root.style.setProperty('font-size', `${roots.get(doc) * style.scale / 100}px`, 'important');
}

const KEYWORDS = {'xx-small': 9, 'x-small': 10, small: 13, medium: 16, large: 18, 'x-large': 24, 'xx-large': 32, 'xxx-large': 48};
const SCALED = 'calc($& * var(--reader-scale, 1))';
/** Sizes the publisher fixed follow the reader's text size too, like the ones that hang on the base size do by themselves. */
function freeSizes(doc) {
  const free = declared => {
    for (const name of ['font-size', 'line-height']) {
      const value = declared.getPropertyValue(name), length = KEYWORDS[value] ? KEYWORDS[value] + 'px' : value;
      const freed = length.replace(/\d*\.?\d+(px|pt|pc|in|cm|mm|q)\b/gi, SCALED);
      if (freed !== length || length !== value) declared.setProperty(name, freed, declared.getPropertyPriority(name));
    }
  };
  const visit = sheet => {
    let rules = [];
    try { rules = sheet?.cssRules ?? []; } catch { /* A sheet that cannot be read keeps its sizes. */ }
    for (const rule of rules) { if (rule.style) free(rule.style); visit(rule.styleSheet ?? rule); }
  };
  for (const sheet of doc.styleSheets) visit(sheet);
  for (const font of doc.querySelectorAll('font[size]')) {
    const size = font.getAttribute('size').trim(), step = (/^[+-]/.test(size) ? 3 : 0) + parseInt(size, 10);
    if (step) font.style.fontSize = Object.keys(KEYWORDS)[Math.min(7, Math.max(1, step))];
  }
  for (const element of doc.querySelectorAll('[style]')) free(element.style);
}

/** Few words fit a line of large text, so justifying one tears holes in it. Scripts without spaces have no such holes. */
function fitProse(doc, available) {
  const prose = doc.querySelector('[data-reader-prose]');
  const spaced = !/^(ja|zh|ko|th)\b/i.test(prose?.closest('[lang]')?.lang || [book.metadata?.language].flat()[0] || '');
  doc.documentElement.toggleAttribute('data-reader-narrow', !!prose && spaced && available < 16 * parseFloat(doc.defaultView.getComputedStyle(prose).fontSize));
}

/** Large display titles shrink until their longest word fits the column, so no title breaks inside a word. */
function fitHeadings(doc, available) {
  const {getComputedStyle} = doc.defaultView, headings = [...doc.body.querySelectorAll('h1,h2,h3')];
  const set = (heading, name, value) => value ? heading.style.setProperty(name, value, 'important') : heading.style.removeProperty(name);
  for (const heading of headings) {
    if (heading.hasAttribute('data-reader-fitted')) { set(heading, 'font-size'); heading.removeAttribute('data-reader-fitted'); }
    set(heading, 'width', 'min-content'); set(heading, 'overflow-wrap', 'normal');
  }
  // Measured together, since each look after a change lays the whole chapter out again.
  for (let pass = 0, wide = headings; pass < 3 && wide.length; pass++) {
    wide = wide.map(heading => { const {width, fontSize} = getComputedStyle(heading); return {heading, width: parseFloat(width), size: parseFloat(fontSize)}; })
      .filter(({width}) => width > available);
    for (const {heading, width, size} of wide) { set(heading, 'font-size', size * available / width * 0.98 + 'px'); heading.setAttribute('data-reader-fitted', ''); }
    wide = wide.map(({heading}) => heading);
  }
  for (const heading of headings) { set(heading, 'width'); set(heading, 'overflow-wrap'); }
}

function css() {
  const {foreground, link, dark, override, font, spacing, stroke, letters, words, justified} = style;
  const text = 'html,body,p,li,blockquote,dd,dt,td,th,div,span,section,article,h1,h2,h3,h4,h5,h6,a,em,i,b,strong,cite,small';
  return [`
    html { font: 18px/1.5 ui-serif, "New York", Georgia, "Hiragino Mincho ProN", serif; }
    :lang(zh) { font-family: ui-serif, "New York", Georgia, "Songti SC", serif; }
    h1, h2, h3, h4, h5, h6 { line-height: 1.25; text-align: start; break-after: avoid; break-inside: avoid; text-wrap: balance; }
    p { orphans: 2; widows: 2; }
    figure { margin-inline: 0; }
    svg { --reader-scale: 1; }
    pre { white-space: pre-wrap; }
  `, `
    html { -webkit-text-size-adjust: none !important; color: ${foreground}; color-scheme: ${dark ? 'dark' : 'light'}; }
    html, body { background: none !important; }
    body, p, li, blockquote, dd, dt { line-height: ${spacing / 100} !important; }
    ${letters ? `body, body * { letter-spacing: ${letters / 100}em !important; }` : ''}
    ${words ? `body, body * { word-spacing: ${words / 100}em !important; }` : ''}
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
  if (fixed && pair !== paired) {
    paired = pair;
    const index = last?.index ?? 0;
    opened = false;
    moving = moving.then(async () => { mount(); await goTo({index}); opened = true; measure({}); })
      .catch(error => report({stopped: String(error?.message || error)}));
    return;
  }
  paired = pair;
  layout();
}
/** A phone that turns passes through other sizes, and WebKit does not always send an event for the last of them. */
let measured = '';
function resized() {
  const {width, height} = display(), size = `${width} ${height}`;
  if (size === measured) return;
  measured = size;
  arrange();
}
addEventListener('resize', resized);
new ResizeObserver(resized).observe(document.documentElement);

/** Readies a chapter once its text is there. One that is only measured needs no answer to touches. */
function prepare(doc, index, live) {
  if (!doc.body) return;
  view.speak(doc);
  if (live) view.adopt(doc, index, {link: followLink, external: href => report({link: href})});
  plate(doc);
  if (!fixed) { freeSizes(doc); joinBreaks(doc); }
  // Centred and right-aligned passages keep their alignment; only running prose follows the reader's choice.
  for (const block of doc.body.querySelectorAll('p,li,dd,blockquote,div')) {
    const {textAlign, direction} = doc.defaultView.getComputedStyle(block);
    const start = direction === 'rtl' ? 'right' : 'left';
    if (['start', 'justify', start, '-webkit-auto'].includes(textAlign)) block.setAttribute('data-reader-prose', '');
  }
  if (live) listen(doc);
}

/** Changes with what decides where pages end, so that counts a device kept from an earlier version are not trusted. */
const LAYOUT = 2;

/** Where the break after one block meets the break before the next, WebKit makes both and leaves an empty page between. */
function joinBreaks(doc) {
  const {body, defaultView} = doc, forced = /^(always|all|page|column|left|right|recto|verso)$/;
  const breaks = (element, side) => forced.test(defaultView.getComputedStyle(element)[side]);
  const beside = (element, step) => {
    let node = element[step];
    while (node && !(node.nodeType === Node.ELEMENT_NODE || node.nodeType === Node.TEXT_NODE && node.data.trim())) node = node[step];
    return node;
  };
  for (const block of body.querySelectorAll('h1,h2,h3,h4,h5,h6,p,div,section,article,figure,hr')) {
    if (!breaks(block, 'breakBefore')) continue;
    let first = block, twice = false;
    while (!twice && first !== body && !beside(first, 'previousSibling')) { first = first.parentElement; twice = breaks(first, 'breakBefore'); }
    if (twice) { block.style.setProperty('break-before', 'auto', 'important'); continue; }
    if (first === body) continue;
    for (let last = beside(first, 'previousSibling'); last?.nodeType === Node.ELEMENT_NODE; last = last.lastElementChild && !beside(last.lastElementChild, 'nextSibling') ? last.lastElementChild : null) {
      if (breaks(last, 'breakAfter')) last.style.setProperty('break-after', 'auto', 'important');
    }
  }
}

/** A page holding one picture and no words, such as a cover, shows it whole in the middle of the page. */
function plate(doc) {
  const pictures = [...doc.body.querySelectorAll('img,svg')].filter(picture => !picture.parentElement.closest('svg'));
  if (fixed || pictures.length !== 1 || doc.body.textContent.trim()) return;
  doc.documentElement.setAttribute('data-reader-plate', '');
  pictures[0].setAttribute('data-reader-picture', '');
  for (let parent = pictures[0].parentElement; parent !== doc.body; parent = parent.parentElement) parent.setAttribute('data-reader-wrapper', '');
}

// MARK: Place

function resolveLocation(location) {
  if (format === 'epub') {
    try {
      const place = isCFI.test(location) ? view.resolve(location) : null;
      return place && place.index >= 0 ? place : null;
    } catch { return null; }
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
    return view.locationOf(index, start);
  }
  // The first passage that begins on this page reopens this page; one continued from the page before would reopen that.
  const blocks = range ? blocksOf(range.startContainer.ownerDocument) : [];
  const starts = blocks.findIndex(block => range.comparePoint(block, 0) >= 0);
  const within = starts >= 0 && range.comparePoint(blocks[starts], 0) === 0;
  return `mobi:1:${index}:${Math.max(0, within ? starts : starts < 0 ? blocks.length - 1 : starts - 1)}`;
}

let drawnIndex = 0;
const indexNow = () => fixed ? drawnIndex : pages.index;
async function goTo(place) {
  if (fixed) await fixed.goTo(place); else await pages.goTo(place);
  drawNumbers();
}

function relocated(reason) {
  drawNumbers();
  if (!opened) return;
  if (reason === 'page' || reason === 'scroll') {
    if (home && ++pagesSinceJump > RETURN_PAGES) home = null;
    find(null);
  }
  measure({save: reason !== 'layout'});
  tidy();
}
const placeKey = () => fixed ? String(drawnIndex) : pages.scrolling ? `${pages.index}:${Math.round(pages.fraction * 1e4)}` : `${pages.index}:${pages.current.page}/${pages.current.pages}`;

/** Two fixed pages side by side are one place, whichever of them the layout names. */
const sharesSpread = (index, other) => fixed.getSpreadOf(book.sections[index])?.index === fixed.getSpreadOf(book.sections[other])?.index;

function measure({save = false, location = null}) {
  const index = indexNow();
  // A chapter that could not be shown is no place to come back to.
  if (book.sections[index].damaged) save = false;
  const before = sizes.slice(0, index).reduce((sum, size) => sum + size, 0), range = fixed ? null : pages.visible();
  const end = fixed ? sharesSpread(index, book.sections.length - 1) : pages.atEnd;
  const read = end ? 1 : Math.min(1, Math.max(0, (before + (fixed ? 0 : pages.fraction) * sizes[index]) / total));
  const chapter = view.entryAt(index, range);
  last = {key: placeKey(), index, location: location ?? locationOf(index, range), fraction: read, page: pageNumber(), numbering: count?.pages};
  if (save) report({warning: false});
  report({
    bookmarks: bookmarksHere(),
    place: {
      fraction: read, chapter: chapter?.label?.trim() ?? '', chapterID: chapter?.id ?? -1, left: fixed || pages.scrolling ? -1 : pagesLeft(index, chapter),
      atStart: fixed ? sharesSpread(index, 0) : pages.atStart, atEnd: end, back: home && home.key !== last.key ? home.fraction : -1, backPage: home && home.numbering === count?.pages ? home.page : 0,
      page: pageNumber(), pages: fixed ? sizes.length : count?.total ?? 0, paired: paired && !vertical,
      ...(save ? {location: last.location} : {}),
    },
  });
}

/** Pages after this one in the chapter, which ends where the next contents entry starts, or nothing while that is unknown. */
function pagesLeft(index, chapter) {
  if (!chapter) return -1;
  const {current} = pages, entries = entriesIn.get(index) ?? [], shown = (current.page + 1) * current.plan.count;
  const start = entries[entries.findIndex(entry => entry.id === chapter.id) + 1]?.anchor?.(current.doc);
  if (start) return Math.max(0, current.columnOf(start) - shown);
  const end = Math.min(...[...entriesIn.keys()].filter(other => other > index), book.sections.length);
  const between = [...book.sections.keys()].slice(index + 1, end).filter(other => book.sections[other].linear !== 'no');
  if (between.length && !count.pages) return -1;
  // The next chapter can start partway through its file, after the last pages of this one.
  const next = entriesIn.get(end)?.[0];
  let rest = 0;
  if (next && count.pages) rest = count.places[next.id] ?? 0;
  else if (next) {
    const leaf = pages.open(end);
    if (!leaf) return -1;
    rest = leaf.columnOf(next.anchor?.(leaf.doc) ?? 0);
  }
  return Math.max(0, current.columns - shown) + between.reduce((sum, other) => sum + count.pages[other], 0) + rest;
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
    if (!home || pagesSinceJump > 0) home = last;
    pagesSinceJump = 0;
    find(null);
    await to();
    if (fixed) measure({save: true});
    await painted();
  }).catch(failed);
  return moving;
}

export function goToChapter(id) {
  const find = items => { for (const item of items ?? []) { const found = item.id === id ? item : find(item.subitems); if (found) return found; } };
  const href = find(book.toc)?.href;
  return href && jump(() => follow(href));
}
async function follow(href) {
  const place = await book.resolveHref(href);
  if (place && place.index >= 0) await goTo(place);
}
export function goToFraction(fraction) {
  const readable = [...book.sections.keys()].filter(index => book.sections[index].linear !== 'no');
  return jump(() => goTo(fraction <= 0 ? {index: readable[0], anchor: 0} : fraction >= 1 ? {index: readable[readable.length - 1], anchor: 1} : view.share(fraction)));
}
export function goToResult(cfi) {
  return jump(async () => { await goTo(view.resolve(cfi)); if (!fixed) find(cfi); });
}
export function goBack() {
  const target = home;
  if (!target) return null;
  return moving = moving.then(async () => { home = null; find(null); await goTo(resolveLocation(target.location)); if (fixed) measure({save: true}); await painted(); }).catch(failed);
}
function find(place) { redraw(view.find(place)); }

// MARK: Highlights and bookmarks

const look = () => style.marks;
const redraw = indices => { for (const leaf of pages?.leaves ?? []) if (indices.includes(leaf.index)) view.drawMarks(leaf, look); };
/** A highlight or a bookmark is a CFI in every format, since it has to name letters. */
export function setMarks(list) {
  if (!view) return;
  const was = view.marks.map(mark => mark.index);
  view.marks = list;
  redraw([...was, ...view.marks.map(mark => mark.index)]);
  drawRibbon();
  report({order: view.marks.map(mark => mark.id), bookmarks: bookmarksHere()});
}
/** The bookmarks on the page, or near the top of the screen in a long scroll. */
function bookmarksHere() {
  const index = indexNow();
  return view.marks.filter(mark => {
    if (mark.kind !== 'bookmark') return false;
    if (fixed) return sharesSpread(index, mark.index);
    if (mark.index !== index) return false;
    const leaf = pages.current;
    try {
      const anchor = mark.anchor(leaf.doc) ?? 0;
      if (!pages.scrolling) return leaf.pageOf(anchor) === leaf.page;
      const at = leaf.window.getBoundingClientRect().top + leaf.offsetOf(anchor) - style.insets.top;
      return at > -30 && at < display().height - style.insets.top - style.insets.bottom;
    } catch { return false; }
  }).map(mark => mark.id);
}
/** What a list shows of a passage: where it is, and the words themselves. */
function describe(index, range, text) {
  const before = sizes.slice(0, index).reduce((sum, size) => sum + size, 0), share = range ? pages.open(index).shareOf(range) : 0;
  return {place: view.locationOf(index, range), text, chapter: view.entryAt(index, range)?.label?.trim() ?? '', fraction: Math.min(1, (before + share * sizes[index]) / total)};
}
const LONGEST_PASSAGE = 4000, LONGEST_SNIPPET = 160;
/** Ends at a word, unless the text has no spaces, and never inside a letter of two code units. */
const shorten = (text, most) => text.length > most ? text.slice(0, most).replace(/\s+\S{0,40}$/, '').replace(/[\ud800-\udbff]$/, '') + '\u2026' : text;
/** The page as a bookmark keeps it. */
export function page() {
  if (!opened) return null;
  if (fixed) return describe(drawnIndex, null, '');
  const range = pages.visible(), words = wordsIn(range), start = range.cloneRange();
  start.collapse(true);
  return describe(pages.index, start, shorten(words?.text.replace(/\n/g, ' ') ?? '', LONGEST_SNIPPET));
}
const selectionIn = leaf => { const selection = leaf.doc.getSelection?.(); return selection && !selection.isCollapsed ? selection : null; };
/** Turns the selected text into a passage to highlight. One that touches earlier highlights takes them in. */
export function highlight() {
  const leaf = [...pages?.leaves ?? []].find(selectionIn);
  if (!leaf) return null;
  const selection = selectionIn(leaf), words = wordsIn(selection.getRangeAt(0));
  selection.removeAllRanges();
  if (!words) return null;
  const over = leaf.marks?.over(words.range) ?? [], {range} = words;
  for (const {range: other} of over) {
    if (range.compareBoundaryPoints(Range.START_TO_START, other) > 0) range.setStart(other.startContainer, other.startOffset);
    if (range.compareBoundaryPoints(Range.END_TO_END, other) < 0) range.setEnd(other.endContainer, other.endOffset);
  }
  return {...describe(leaf.index, range, shorten(wordsIn(range).text, LONGEST_PASSAGE)), over: over.map(mark => mark.id)};
}
/** Where a highlight is on the display. */
export function boxOf(id) { return [...pages?.leaves ?? []].filter(leaf => !leaf.away).map(leaf => leaf.marks?.shown(id)).find(Boolean) ?? null; }
/** The book can have changed since, so a passage that is gone leads to where it was. */
export function goToMark(place, fraction) {
  return jump(async () => { try { await goTo(view.resolve(place)); } catch { await goTo(view.share(fraction)); } });
}
const markAt = (doc, {x, y}) => [...pages?.leaves ?? []].find(leaf => leaf.doc === doc)?.marks?.at(x, y);

// MARK: Turning

let peeked = 0;
/** Shows the next or previous page for a turn that has begun, and says whether there is one. `settle` ends the turn. */
export async function peek(forward) {
  if (!opened) return false;
  await moving;
  const step = forward ? 1 : -1;
  if (fixed) {
    const was = drawnIndex;
    await (forward ? fixed.next() : fixed.prev());
    if (was === drawnIndex) return false;
  } else if (!await pages.peek(step)) return false;
  peeked = step;
  drawNumbers();
  await painted();
  return true;
}
export async function settle(turned) {
  const step = peeked;
  peeked = 0;
  if (!step) return;
  if (turned) { if (fixed) relocated('page'); else pages.keep(); return; }
  if (fixed) await (step > 0 ? fixed.prev() : fixed.next()); else pages.return();
  drawNumbers();
  await painted();
}
export async function turn(forward) { if (await peek(forward)) await settle(true); }

// MARK: Touch

/** Where an event happened across the whole page, from 0 to 1. */
function across(event, doc) {
  const frame = doc.defaultView?.frameElement;
  if (!frame) return event.clientX / innerWidth;
  const box = frame.getBoundingClientRect();
  return (box.left + event.clientX * (box.width / (frame.offsetWidth || box.width))) / innerWidth;
}

function listen(doc) {
  let start = null, swiped = false, selecting = false, turned = false;
  const selected = () => { const selection = doc.getSelection?.(); return !!selection && !selection.isCollapsed; };
  // A finger that comes back to where it started has still moved the page.
  const strays = touch => { swiped ||= Math.hypot(touch.screenX - start.x, touch.screenY - start.y) > 10; };
  const passes = event => selecting || selected() || !!event.target.closest?.('a[href]');
  doc.addEventListener('touchstart', event => {
    selecting = selected(); swiped = turned = false;
    start = event.touches.length === 1 ? {x: event.touches[0].screenX, y: event.touches[0].screenY, time: event.timeStamp, at: across(event.touches[0], doc), mark: markAt(doc, {x: event.touches[0].clientX, y: event.touches[0].clientY})} : null;
  }, {passive: true});
  doc.addEventListener('touchmove', event => { if (start && event.touches[0]) strays(event.touches[0]); }, {passive: true});
  doc.addEventListener('touchend', event => {
    const touch = event.changedTouches[0];
    if (!start || !touch) return;
    strays(touch);
    // The second of two quick taps never becomes a click, so a margin turns the page as the finger leaves it.
    // Where it began counts, since a turn still on its way moves the page under the finger.
    const {at} = start;
    if (swiped || at >= 0.25 && at <= 0.75 || event.touches.length || event.timeStamp - start.time > 500 || pages?.scrolling || start.mark || passes(event)) return;
    event.preventDefault();
    turned = true;
    report({tapped: at < 0.25 ? 'left' : 'right'});
  }, {passive: false});
  doc.addEventListener('selectionchange', () => report({selecting: selected()}));
  doc.addEventListener('click', event => {
    if (swiped || turned || passes(event)) return;
    const at = across(event, doc), mark = markAt(doc, {x: event.clientX, y: event.clientY});
    if (mark) { report({mark: {id: mark.id, box: boxOf(mark.id)}}); return; }
    if (at < 0.25) report({tapped: 'left'});
    else if (at > 0.75) report({tapped: 'right'});
    else if (!showPicture(event.target)) report({tapped: 'middle'});
  });
}
listen(document);

/** A picture among the text opens by itself to look at closely. One that fills its page is already as large as it gets. */
function showPicture(target) {
  if (fixed || target.localName !== 'img' || target.naturalWidth < 200 || target.clientWidth < 120 || target.hasAttribute('data-reader-picture')) return false;
  fetch(target.currentSrc || target.src).then(response => response.blob()).then(blob => /svg/.test(blob.type) ? drawn(target) : blob).then(blob => {
    const reader = new FileReader();
    reader.onload = () => report({picture: reader.result, caption: target.alt || ''});
    reader.readAsDataURL(blob);
  }).catch(() => report({tapped: 'middle'}));
  return true;
}

/** A vector drawing as a picture of itself, sharp enough to zoom into, since the viewer only reads pixels. */
function drawn(target) {
  const {naturalWidth, naturalHeight} = target, scale = 2400 / Math.max(naturalWidth, naturalHeight);
  const canvas = Object.assign(document.createElement('canvas'), {width: naturalWidth * scale, height: naturalHeight * scale});
  canvas.getContext('2d').drawImage(target, 0, 0, canvas.width, canvas.height);
  return new Promise((resolve, reject) => canvas.toBlob(blob => blob ? resolve(blob) : reject(Error('The drawing could not be read')), 'image/png'));
}

// MARK: Links and notes

function followLink(a, href) {
  note(a, href).then(text => text ? report({note: {text, href}}) : report({follow: href})).catch(failed);
}
export function goToLink(href) { return jump(() => follow(href)); }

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
        results.push({place: view.locationOf(index, range), chapter: view.entryAt(index, range)?.label?.trim() ?? '', before, match, after});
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
