// Needs an image started with LEAFWAKE_AUTO_SCAN_SECONDS=0 and an owner made by fullstack-installation.mjs.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createWriteStream } from "node:fs";
import { copyFile, mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { pipeline } from "node:stream/promises";
import test from "node:test";
import { ZipFile } from "yazl";

const origin = process.env.LEAFWAKE_EBOOK_TEST_URL || "http://127.0.0.1:19907";
const root = process.env.LEAFWAKE_EBOOK_TEST_ROOT || "/tmp/leafwake-ebook-details";
let token;
async function call(path, data) {
  const response = await fetch(origin + path, {
    method: data === undefined ? "GET" : "POST",
    headers: {
      ...(data === undefined ? {} : { "content-type": "application/json" }),
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: data === undefined ? undefined : JSON.stringify(data),
    signal: AbortSignal.timeout(120000),
  });
  assert.equal(response.status, 200, path);
  return response;
}
const json = async (path, data) => (await call(path, data)).json();
const opf = (title, author, manifest = "") =>
  `<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf"><dc:title>${title}</dc:title><dc:creator opf:role="aut">${author}</dc:creator></metadata><manifest>${manifest}</manifest></package>`;
async function epub(path, title, author, cover) {
  const zip = new ZipFile();
  zip.addBuffer(Buffer.from("application/epub+zip"), "mimetype", { compress: false });
  zip.addBuffer(
    Buffer.from(
      '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/book.opf"/></rootfiles></container>',
    ),
    "META-INF/container.xml",
  );
  zip.addBuffer(
    Buffer.from(opf(title, author, '<item id="c" href="art/front%20cover.jpg" properties="cover-image"/>')),
    "OEBPS/book.opf",
  );
  zip.addBuffer(cover, "OEBPS/art/front cover.jpg");
  zip.end();
  await pipeline(zip.outputStream, createWriteStream(path));
}

test("ebook folders show the details their books carry, in a library with many large covers", async () => {
  const directory = join(root, `run-${Date.now()}`);
  const folder = async (...names) => {
    const path = join(directory, ...names);
    await mkdir(path, { recursive: true });
    return path;
  };
  await folder();
  const large = join(root, "large.jpg");
  const filter = "nullsrc=s=2000x2400,geq=random(1)*255:random(2)*255:random(3)*255";
  execFileSync("ffmpeg", [...`-v error -y -f lavfi -i ${filter} -frames:v 1 -q:v 5`.split(" "), large]);
  const size = (await stat(large)).size;
  assert.ok(size > 2_000_000 && size < 5_000_000, `synthetic cover is ${size} bytes`);
  const cover = await readFile(large);

  const calibre = await folder("Ann Author", "Sidecar title (12)");
  await epub(join(calibre, "book.epub"), "Inner title", "Inner author", cover);
  await writeFile(join(calibre, "book.azw3"), "synthetic");
  await writeFile(join(calibre, "metadata.opf"), opf("From Calibre", "Ann Author"));
  const download = await folder("Folder author", "Folder title");
  await epub(join(download, "book.epub"), "From EPUB", "EPUB author", cover);
  const described = await folder("Folder author", "Described");
  await epub(join(described, "book.epub"), "Ignored", "EPUB author", cover);
  await writeFile(join(described, "metadata.json"), JSON.stringify({ title: "From JSON" }));
  await writeFile(join(await folder("Folder author", "Damaged"), "book.epub"), "not a zip");
  const spoken = await folder("Folder author", "Spoken");
  execFileSync("ffmpeg", [..."-v error -y -f lavfi -i sine=duration=1".split(" "), join(spoken, "a.mp3")]);
  await writeFile(join(spoken, "metadata.opf"), opf("Not for audiobooks", "Someone"));
  const partial = await folder("Folder author", "Partial (7)");
  await epub(join(partial, "book.epub"), "Inner", "Inner author", cover);
  await writeFile(
    join(partial, "metadata.opf"),
    opf("Only a title", "x").replace(/<dc:creator.*<\/dc:creator>/, ""),
  );
  const small = join(root, "small.jpg");
  execFileSync("ffmpeg", [..."-v error -y -f lavfi -i color=red:s=60x90 -frames:v 1".split(" "), small]);
  await copyFile(small, join(described, "cover.jpg"));
  await writeFile(join(await folder("Folder author", "Essays (1984)"), "book.pdf"), "synthetic");
  const many = Math.ceil(140_000_000 / size);
  for (let index = 0; index < many; index++) {
    const path = await folder("Many covers", `Book ${index}`);
    await writeFile(join(path, "book.pdf"), "synthetic");
    await copyFile(large, join(path, "cover.jpg"));
  }

  token = (await json("/login", { username: "installation-owner", password: "synthetic-password-2026" })).user
    .accessToken;
  const library = await json("/api/libraries", {
    name: "Ebooks",
    mediaType: "book",
    folders: [{ fullPath: directory }],
  });
  const scan = async () => {
    await call(`/api/libraries/${library.id}/scan`, {});
    for (let attempt = 0; attempt < 300; attempt++) {
      const { scans } = await json(`/api/libraries/${library.id}/scans`);
      if (scans.length && scans.every((run) => run.status !== "running")) return scans[0];
      await new Promise((resolve) => setTimeout(resolve, 200));
    }
    assert.fail("the scan finishes");
  };
  const report = await scan();
  assert.deepEqual(report.errors, []);
  const { results } = await json(`/api/libraries/${library.id}/items?limit=100`);
  assert.equal(results.length, many + 7, "every book is listed");
  const book = (title) => results.find((item) => item.media.metadata.title === title);
  const authors = (title) => book(title)?.media.metadata.authorName;
  assert.equal(authors("From Calibre"), "Ann Author", "metadata.opf comes before the EPUB");
  assert.equal(book("From Calibre").media.ebookFormat, "epub", "the EPUB opens first");
  assert.equal(authors("From EPUB"), "EPUB author");
  assert.equal(authors("From JSON"), "EPUB author", "metadata.json comes first");
  assert.equal(authors("Only a title"), "Inner author", "the EPUB fills in what metadata.opf leaves out");
  assert.ok(book("Essays (1984)"), "a year in a folder name is not a Calibre number");
  assert.ok(book("Damaged"), "a damaged EPUB keeps its folder name");
  assert.ok(book("Spoken"), "a book with audio is described by its audio and folder");
  for (const title of ["From Calibre", "From EPUB", "Book 0", `Book ${many - 1}`]) {
    const image = await call(`/api/items/${book(title).id}/cover`);
    const bytes = (await image.arrayBuffer()).byteLength;
    assert.ok(bytes > 1000 && bytes < size / 2, `${title} has a smaller cover (${bytes})`);
  }

  const shown = async (title) =>
    Buffer.from(await (await call(`/api/items/${book(title).id}/cover`)).arrayBuffer());
  assert.deepEqual(
    await shown("From JSON"),
    await readFile(small),
    "a cover file comes before the EPUB's own",
  );
  const chosen = join(root, "chosen.jpg");
  execFileSync("ffmpeg", [..."-v error -y -f lavfi -i color=blue:s=60x90 -frames:v 1".split(" "), chosen]);
  const upload = await fetch(`${origin}/api/items/${book("From EPUB").id}/cover`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "content-type": "image/jpeg" },
    body: await readFile(chosen),
  });
  assert.equal(upload.status, 200);

  await scan();
  assert.deepEqual(await shown("From EPUB"), await readFile(chosen), "a rescan keeps an uploaded cover");
  assert.deepEqual(await shown("From JSON"), await readFile(small), "a rescan keeps the cover file");
  const again = (await json(`/api/libraries/${library.id}/items?limit=100`)).results;
  assert.equal(again.length, results.length);
  assert.ok(
    again.every(
      (item) =>
        item.id === book("From EPUB").id ||
        item.media.coverPath === results.find((old) => old.id === item.id)?.media.coverPath,
    ),
    "covers stay in place on the next scan",
  );
});
