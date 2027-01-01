import './polyfills.js';
import * as reader from './reader.js';
import { openComic, comicPage } from './comic.js';

/** The native side streams the book from the app's own scheme, so its bytes never pass through a script string. */
async function bookFile(format) {
  const response = await fetch('book');
  if (!response.ok) throw Error('The book could not be read');
  return new File([await response.blob()], 'book.' + format);
}

window.reader = {
  ...reader,
  openBook: async options => {
    try { await reader.openBook(await bookFile(options.format), options); }
    catch (error) { window.webkit.messageHandlers.reader.postMessage({error: String(error?.message || error)}); }
  },
  openComic: async format => openComic(await bookFile(format), format),
  comicPage,
};
// WebKit takes most of a second over the first XHTML page it ever shows. A blank one here spares the book that wait.
const blank = document.createElement('iframe');
blank.onload = () => blank.remove();
blank.src = URL.createObjectURL(new Blob(['<html xmlns="http://www.w3.org/1999/xhtml"><head><title></title></head><body/></html>'], {type: 'application/xhtml+xml'}));
document.body.append(blank);
window.webkit.messageHandlers.reader.postMessage({shell: true});
