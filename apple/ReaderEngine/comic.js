// Unpacks a comic for the native pager, which decodes, zooms and turns the pages.
import { openComicArchive } from './archives.js';

const LARGEST_PAGE = 64 * 1024 * 1024;
let archive, pages;

export async function openComic(file, format) {
  archive = await openComicArchive(file, format);
  const order = new Intl.Collator('en', {numeric: true, sensitivity: 'base'});
  pages = archive.paths.filter(path => /\.(png|jpe?g|webp|gif|avif|heic|bmp)$/i.test(path) && !/(^|\/)(__MACOSX\/|\.)/.test(path))
    .sort(order.compare);
  if (!pages.length || pages.length > 10000) throw Error('No supported comic pages');
  return {pages, ...await information()};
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
