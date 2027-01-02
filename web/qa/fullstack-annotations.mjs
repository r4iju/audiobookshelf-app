// Needs a server started with LEAFWAKE_AUTO_SCAN_SECONDS=0 and an owner made by fullstack-installation.mjs.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { io } from "socket.io-client";

const origin = process.env.LEAFWAKE_ANNOTATIONS_TEST_URL || "http://127.0.0.1:19909";
const root = process.env.LEAFWAKE_ANNOTATIONS_TEST_ROOT || "/tmp/leafwake-annotations";
const password = "synthetic-password-2026";
const call = (path, token, data) =>
  fetch(origin + path, {
    method: data === undefined ? "GET" : "POST",
    headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
    body: data === undefined ? undefined : JSON.stringify(data),
    signal: AbortSignal.timeout(60000),
  });
async function json(path, token, data) {
  const response = await call(path, token, data);
  assert.equal(response.status, 200, path);
  return response.json();
}
const login = async (username) => (await json("/login", null, { username, password })).user.accessToken;

test("annotations keep the newest edit of every device, stay removed and stay private", async (t) => {
  const owner = await login("installation-owner");
  const directory = join(root, `run-${Date.now()}`);
  await mkdir(join(directory, "Author", "Book"), { recursive: true });
  await writeFile(join(directory, "Author", "Book", "book.pdf"), "synthetic");
  const library = await json("/api/libraries", owner, {
    name: "Annotated",
    mediaType: "book",
    folders: [{ fullPath: directory }],
  });
  await json(`/api/libraries/${library.id}/scan`, owner, {});
  let item;
  for (let attempt = 0; attempt < 100 && !item; attempt++) {
    [item] = (await json(`/api/libraries/${library.id}/items?limit=10`, owner)).results;
    if (!item) await new Promise((resolve) => setTimeout(resolve, 100));
  }
  const users = ["reader", "other"].map((name) => `${name}-${randomUUID()}`);
  for (const username of users) await json("/api/users", owner, { username, password, type: "user" });
  const [reader, other] = await Promise.all(users.map(login));
  const path = `/api/me/item/${item.id}/annotations`;
  const sync = async (changes, token = reader) => (await json(path, token, { changes })).annotations;

  const socket = io(origin, { transports: ["websocket"], reconnection: false });
  t.after(() => socket.disconnect());
  const signedIn = new Promise((resolve) => socket.once("init", resolve));
  socket.emit("auth", reader);
  await signedIn;
  const heard = [];
  socket.on("item_annotations_updated", (event) => heard.push(event.libraryItemId));

  const now = Date.now() - 60_000;
  const highlight = {
    id: randomUUID(),
    kind: "highlight",
    format: "epub",
    location: "epubcfi(/6/4!/4/2,/1:0,/1:24)",
    fraction: 0.25,
    text: "It was a bright cold day",
    createdAt: now,
    updatedAt: now,
  };
  const bookmark = { ...highlight, id: randomUUID(), kind: "bookmark", location: "epubcfi(/6/4!/4/8)" };
  assert.equal((await sync([highlight, bookmark])).length, 2);
  assert.equal((await sync([highlight])).length, 2, "a retry after a lost answer adds nothing");

  const noted = (await sync([{ ...highlight, note: "Later", color: "blue", updatedAt: now + 20 }])).find(
    ({ id }) => id === highlight.id,
  );
  assert.deepEqual([noted.note, noted.color], ["Later", "blue"]);
  const late = (await sync([{ ...highlight, note: "Earlier", updatedAt: now + 10 }])).find(
    ({ id }) => id === highlight.id,
  );
  assert.equal(late.note, "Later", "an older edit that arrives late loses");

  await sync([{ id: bookmark.id, deleted: true, updatedAt: now + 30 }]);
  assert.equal((await sync([{ ...bookmark, updatedAt: now + 25 }])).length, 1, "a removal is not undone");
  assert.equal((await sync([{ id: randomUUID(), deleted: true, updatedAt: now }])).length, 1);

  const ahead = { ...highlight, id: randomUUID(), note: "Ahead", updatedAt: Date.now() + 86_400_000 };
  const stored = (await sync([ahead])).find(({ id }) => id === ahead.id);
  assert.ok(stored.updatedAt <= Date.now(), "a fast clock cannot outrank later edits");

  assert.deepEqual(await sync([], other), [], "another reader sees none of them");
  assert.equal((await call(path, null)).status, 401);
  assert.equal((await call(`/api/me/item/${randomUUID()}/annotations`, reader)).status, 404);
  assert.equal(
    (await call(path, reader, { changes: [{ ...highlight, kind: "scribble" }] })).status,
    400,
    "unknown kinds are refused",
  );
  const kept = await json(path, reader);
  assert.equal(kept.annotations.length, 2);
  assert.deepEqual(kept.removed, [bookmark.id]);
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.equal(
    heard.length,
    4,
    "the reader's other devices hear of each change that was kept, and only those",
  );
  assert.ok(heard.every((id) => id === item.id));
});
