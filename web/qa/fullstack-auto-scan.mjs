// Needs an image started with LEAFWAKE_AUTO_SCAN_SECONDS=1 and an owner made by fullstack-installation.mjs.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { appendFile, copyFile, mkdir, rename, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";

const origin = process.env.LEAFWAKE_AUTO_SCAN_TEST_URL || "http://127.0.0.1:19906";
const root = process.env.LEAFWAKE_AUTO_SCAN_TEST_ROOT || "/tmp/leafwake-auto-scan";
let token;
async function call(path, data) {
  const response = await fetch(origin + path, {
    method: data === undefined ? "GET" : "POST",
    headers: {
      ...(data === undefined ? {} : { "content-type": "application/json" }),
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
    body: data === undefined ? undefined : JSON.stringify(data),
    signal: AbortSignal.timeout(15000),
  });
  assert.equal(response.status, 200, path);
  return response.json();
}
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function until(check, message) {
  for (let attempt = 0; attempt < 100; attempt++) {
    if (await check()) return;
    await pause(200);
  }
  assert.fail(message);
}
test("books added to a mounted folder appear without a manual scan", async () => {
  const directory = join(root, `run-${Date.now()}`);
  const audio = join(root, "tone.mp3");
  await mkdir(directory, { recursive: true });
  execFileSync("ffmpeg", ["-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=2", audio]);
  const book = async (title) => {
    await mkdir(join(directory, title));
    await copyFile(audio, join(directory, title, "book.mp3"));
  };
  await book("First");
  token = (await call("/login", { username: "installation-owner", password: "synthetic-password-2026" })).user
    .accessToken;
  const library = await call("/api/libraries", {
    name: "Automatic",
    mediaType: "book",
    folders: [{ fullPath: directory }],
  });
  const items = async () => (await call(`/api/libraries/${library.id}/items?limit=50`)).results;
  const titles = async () => (await items()).map((item) => item.media.metadata.title).sort();
  const scans = async () => (await call(`/api/libraries/${library.id}/scans`)).scans.length;

  await until(async () => (await titles()).join() === "First", "the first book appears");
  const settled = await scans();
  await pause(4000);
  assert.equal(await scans(), settled, "an unchanged folder is not scanned again");

  await book("Second");
  const growing = join(directory, "Second", "book.mp3");
  for (let write = 0; write < 12; write++) {
    await appendFile(growing, Buffer.alloc(1024));
    await pause(400);
    assert.deepEqual(await titles(), ["First"], "a book still being copied is left alone");
  }
  await until(async () => (await titles()).join() === "First,Second", "the copied book appears");

  const beforeError = await scans();
  await mkdir(join(directory, "Broken"));
  await writeFile(join(directory, "Broken", "book.mp3"), "not audio");
  await until(async () => (await scans()) > beforeError, "a damaged book is attempted");
  const afterError = await scans();
  await pause(4000);
  assert.equal(await scans(), afterError, "a damaged book is not retried on every look");
  assert.deepEqual(await titles(), ["First", "Second"]);

  const described = async (title) =>
    writeFile(join(directory, "First", "metadata.json"), JSON.stringify({ title }));
  await described("First");
  await until(async () => (await scans()) > afterError, "details added beside a book are read");
  await pause(1500);
  await described("Renamed");
  await until(async () => (await titles()).join() === "Renamed,Second", "details changed in place are read");

  const away = join(root, `away-${Date.now()}`);
  await rename(join(directory, "Second"), away);
  await call(`/api/libraries/${library.id}/scan`, {});
  const missing = async () => (await items()).filter((item) => item.isMissing).length;
  assert.equal(await missing(), 1, "a manual scan notices a book that is gone");
  await rename(away, join(directory, "Second"));
  await until(async () => (await missing()) === 0, "the book is back after its folder returns unchanged");

  const other = `${directory}-other`;
  await mkdir(join(other, "Third"), { recursive: true });
  await copyFile(audio, join(other, "Third", "book.mp3"));
  const shared = await call("/api/libraries", {
    name: "Two folders",
    mediaType: "book",
    folders: [{ fullPath: directory }, { fullPath: other }],
  });
  const all = async () => (await call(`/api/libraries/${shared.id}/items?limit=50`)).results;
  await until(async () => (await all()).length === 3, "both folders are read");

  const parked = `${directory}-parked`;
  await rename(directory, parked);
  await mkdir(directory);
  await mkdir(join(other, "Fourth"));
  await copyFile(audio, join(other, "Fourth", "book.mp3"));
  await until(async () => (await all()).length === 4, "an empty folder does not hold up the others");
  await pause(4000);
  assert.ok(
    (await items()).every((item) => !item.isMissing),
    "an empty mount does not mark every book as missing",
  );
  assert.ok(
    (await all()).every((item) => !item.isMissing),
    "nor does it when another folder of the library still has books",
  );
});
