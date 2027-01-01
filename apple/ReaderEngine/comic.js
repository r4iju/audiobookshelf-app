// Unpacks a comic for the native pager, which decodes, zooms and turns the pages.
import { openComicArchive } from './archives.js';

const LARGEST_PAGE = 64 * 1024 * 1024;
let archive, pages;

const lastNumber = path => Number(path.split('/').pop().replace(/\.[^.]*$/, '').match(/\d+/g)?.at(-1) ?? Infinity);
/**
 * Every client saves a comic's place as a page number in this order, whatever order it shows the pages in.
 * It counts hidden files too, as the web and Android readers do.
 */
function savedNumbers(paths) {
  const shared = paths.filter(path => /\.(png|jpe?g|webp)$/i.test(path)).map(path => ({path, number: lastNumber(path)}));
  shared.sort((a, b) => a.number === b.number ? 0 : a.number - b.number);
  return new Map(shared.map(({path}, index) => [path, index + 1]));
}
/** A page only this app can show is saved as the page before it, a place the other readers also have. */
function placeNumbers(pages, paths) {
  const counted = savedNumbers(paths), shared = pages.map(path => counted.has(path));
  if (!shared.includes(true)) return {shared, numbers: pages.map((_, index) => index + 1)};
  let latest = counted.get(pages[shared.indexOf(true)]);
  return {shared, numbers: pages.map(path => latest = counted.get(path) ?? latest)};
}

export async function openComic(file, format) {
  archive?.close?.(); archive = null;
  archive = await openComicArchive(file, format);
  const images = archive.paths.filter(path => /\.(png|jpe?g|webp|gif|avif|heic|bmp)$/i.test(path) && !/(^|\/)(__MACOSX\/|\.)/.test(path));
  if (!images.length || images.length > 10000) throw Error('No supported comic pages');
  pages = [...images].sort(new Intl.Collator('en', {numeric: true, sensitivity: 'base'}).compare);
  return {pages, ...placeNumbers(pages, archive.paths), ...await information()};
}

async function information() {
  const path = archive.paths.find(path => /(^|\/)ComicInfo\.xml$/i.test(path));
  try {
    const blob = path && await archive.loadBlob(path);
    if (!blob || blob.size > 1024 * 1024) return {details: []};
    const root = new DOMParser().parseFromString(await blob.text(), 'text/xml').documentElement;
    if (root.querySelector('parsererror')) return {details: []};
    const fields = [...root.children].filter(field => !field.children.length && field.textContent.trim())
      .map(field => ({title: field.tagName, value: field.textContent.trim()}));
    return {details: fields, rightToLeft: fields.some(field => field.title === 'Manga' && field.value === 'YesAndRightToLeft')};
  } catch { return {details: []}; } // Optional publisher metadata does not prevent reading the panels.
}

export async function comicPage(index) {
  const blob = await archive.loadBlob(pages[index]);
  if (!blob?.size || blob.size > LARGEST_PAGE) throw Error('Invalid comic page');
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result.slice(reader.result.indexOf(',') + 1));
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });
}
