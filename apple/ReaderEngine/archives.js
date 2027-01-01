import JSZip from './vendor/jszip/jszip.min.js';
import { MOBI, isMOBI } from './vendor/foliate/mobi.js';
import { EPUB } from './vendor/foliate/epub.js';
import { unzlibSync } from './vendor/foliate/vendor/fflate.js';
import libarchive from './vendor/libarchive/libarchive.js';
import wasmBinary from './vendor/libarchive/libarchive.wasm';
import { sha1 } from './sha1.js';

const DRM = 'DRM-protected books are not supported';
const FONT_OBFUSCATION = ['http://www.idpf.org/2008/embedding', 'http://ns.adobe.com/pdf/enc#RC'];

async function openZip(file) {
  const named = new Map(Object.values((await JSZip.loadAsync(file)).files).filter(entry => !entry.dir).map(entry => [entry.name, entry]));
  return {
    paths: [...named.keys()],
    loadText: async name => named.get(name)?.async('string') ?? null,
    loadBlob: async (name, type) => named.has(name) ? new Blob([await named.get(name).async('uint8array')], {type}) : null,
    getSize: name => named.get(name)?._data?.uncompressedSize ?? 0,
  };
}

export async function openEPUB(file) {
  const {loadText, loadBlob, getSize} = await openZip(file);
  const encryption = await loadText('META-INF/encryption.xml');
  if (encryption) {
    const methods = new DOMParser().parseFromString(encryption, 'application/xml')
      .getElementsByTagNameNS('http://www.w3.org/2001/04/xmlenc#', 'EncryptionMethod');
    if ([...methods].some(method => !FONT_OBFUSCATION.includes(method.getAttribute('Algorithm')))) throw Error(DRM);
  }
  return new EPUB({loadText, loadBlob, getSize, sha1}).init();
}

/** Chapters that load at the same time extend one shared text, which is only right when its records arrive in the order they were asked for. */
class OrderedMOBI extends MOBI {
  #previous = Promise.resolve();
  loadText(index) {
    const record = super.loadText(index), turn = this.#previous.then(() => record);
    this.#previous = turn.catch(() => {});
    return turn;
  }
}

export async function openMOBI(file) {
  if (!await isMOBI(file)) throw Error('Not a supported MOBI or AZW3 file');
  const table = new DataView(await file.slice(0, 86).arrayBuffer());
  if (table.byteLength < 86) throw Error('Damaged MOBI record table');
  const record = table.getUint32(78);
  const header = new DataView(await file.slice(record, record + 14).arrayBuffer());
  if (header.byteLength < 14) throw Error('Damaged MOBI text header');
  if (header.getUint16(12)) throw Error(DRM);
  return new OrderedMOBI({unzlib: unzlibSync}).open(file);
}

let library;
async function openRAR(bytes) {
  if (String.fromCharCode(...bytes.slice(0, 4)) !== 'Rar!') throw Error('Not a RAR comic');
  const module = await (library ||= libarchive({wasmBinary}));
  const call = (name, result, args) => module.cwrap(name, result, args);
  const open = call('archive_open', 'number', ['number', 'number', 'string', 'string']);
  const close = call('archive_close', null, ['number']);
  const next = call('get_next_entry', 'number', ['number']);
  const size = call('archive_entry_size', 'number', ['number']);
  const path = call('archive_entry_pathname', 'string', ['number']);
  const type = call('archive_entry_filetype', 'number', ['number']);
  const encrypted = call('archive_entry_is_encrypted', 'number', ['number']);
  const data = call('get_filedata', 'number', ['number', 'number']);
  const skip = call('archive_read_data_skip', 'number', ['number']);
  const error = call('archive_error_string', 'string', ['number']);
  const pointer = module._malloc(bytes.length);
  if (!pointer) throw Error('The comic is too large to open');
  module.HEAPU8.set(bytes, pointer);
  function scan(wanted) {
    const archive = open(pointer, bytes.length, null, 'en_US.UTF-8');
    if (!archive) throw Error('Could not open the RAR archive');
    try {
      const entries = [];
      for (let entry; (entry = next(archive));) {
        const name = path(entry), length = size(entry);
        if (encrypted(entry)) throw Error('Encrypted comics are not supported');
        if (type(entry) === 32768) {
          if (entries.length >= 10000) throw Error('This comic has too many entries');
          entries.push(name);
          if (name === wanted) {
            if (!Number.isSafeInteger(length) || length < 0 || length > 64 * 1024 * 1024) throw Error('The comic page is too large');
            const buffer = data(archive, length);
            if (buffer <= 0) throw Error(error(archive) || 'The comic page could not be extracted');
            try { return module.HEAPU8.slice(buffer, buffer + length); }
            finally { module._free(buffer); }
          }
        }
        if (skip(archive) < 0) throw Error(error(archive) || 'Damaged RAR archive');
      }
      if (wanted) throw Error('The comic page is missing');
      return entries;
    } finally { close(archive); }
  }
  const release = () => module._free(pointer);
  try { return {paths: scan(), loadBlob: async path => new Blob([scan(path)]), close: release}; }
  catch (error) { release(); throw error; }
}

export async function openComicArchive(file, format) {
  return format === 'cbr' ? openRAR(new Uint8Array(await file.arrayBuffer())) : openZip(file);
}
