import { posix } from "node:path";
import { type Entry, fromFd, type ZipFile } from "yauzl";
import { type BookDetails, list, node, parseOpf, parseXml } from "./opf";

const MAX_ENTRIES = 20000;
const MAX_DOCUMENT = 4 * 1024 * 1024;

function openArchive(fd: number) {
  return new Promise<ZipFile>((resolve, reject) =>
    fromFd(fd, { lazyEntries: true, autoClose: false }, (error, archive) =>
      error ? reject(error) : resolve(archive),
    ),
  );
}
function listEntries(archive: ZipFile) {
  return new Promise<Map<string, Entry>>((resolve, reject) => {
    if (archive.entryCount > MAX_ENTRIES) return reject(new Error("EPUB holds too many files"));
    const entries = new Map<string, Entry>();
    archive.on("error", reject);
    archive.on("end", () => resolve(entries));
    archive.on("entry", (entry: Entry) => {
      entries.set(entry.fileName, entry);
      archive.readEntry();
    });
    archive.readEntry();
  });
}
function readEntry(archive: ZipFile, entry: Entry | undefined, limit: number) {
  return new Promise<Buffer>((resolve, reject) => {
    if (!entry) return reject(new Error("EPUB file is missing"));
    // yauzl stops a stream that inflates past this declared size.
    if (entry.uncompressedSize > limit) return reject(new Error("EPUB file exceeds its size limit"));
    archive.openReadStream(entry, (error, stream) => {
      if (error) return reject(error);
      const chunks: Buffer[] = [];
      stream.on("error", reject);
      stream.on("data", (chunk: Buffer) => chunks.push(chunk));
      stream.on("end", () => resolve(Buffer.concat(chunks)));
    });
  });
}

/** The details and cover an EPUB carries about itself. The caller owns and closes the descriptor. */
export async function readEpub(
  fd: number,
  coverLimit: number,
): Promise<{ details: BookDetails; cover: Buffer | null }> {
  const archive = await openArchive(fd);
  const entries = await listEntries(archive);
  const document = async (name: string) =>
    (await readEntry(archive, entries.get(name), MAX_DOCUMENT)).toString("utf8");
  const container = node(parseXml(await document("META-INF/container.xml")).container);
  const packagePath = node(list(node(container.rootfiles).rootfile)[0])["@_full-path"];
  if (typeof packagePath !== "string") throw new Error("EPUB does not name its package document");
  const { details, coverHref } = parseOpf(await document(packagePath));
  const coverPath = coverHref
    ? posix.join(posix.dirname(packagePath), decodeURIComponent(coverHref.split("#")[0] ?? ""))
    : null;
  const cover = coverPath
    ? await readEntry(archive, entries.get(coverPath), coverLimit).catch(() => null)
    : null;
  return { details, cover };
}
