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
window.webkit.messageHandlers.reader.postMessage({shell: true});
