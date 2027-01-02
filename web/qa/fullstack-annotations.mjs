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

test("annotations are only changed by a device that saw the latest, stay removed and stay private", async (t) => {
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
  const sync = (changes, token = reader) => json(path, token, { changes });

  const socket = io(origin, { transports: ["websocket"], reconnection: false });
  t.after(() => socket.disconnect());
  const signedIn = new Promise((resolve) => socket.once("init", resolve));
  socket.emit("auth", reader);
  await signedIn;
  const heard = [];
  socket.on("item_annotations_updated", (event) => heard.push(event.libraryItemId));

  const edit = randomUUID;
  const first = edit();
  const highlight = {
    id: randomUUID(),
    kind: "highlight",
    format: "epub",
    location: "epubcfi(/6/4!/4/2,/1:0,/1:24)",
    fraction: 0.25,
    text: "It was a bright cold day",
    createdAt: Date.now(),
    versions: [first],
  };
  const bookmark = { ...highlight, id: randomUUID(), kind: "bookmark", location: "epubcfi(/6/4!/4/8)" };
  assert.equal((await sync([highlight, bookmark])).annotations.length, 2);
  await sync([highlight]);

  const noted = { ...highlight, note: "Later", color: "blue", versions: [first, edit()] };
  await sync([noted]);
  const late = { ...highlight, note: "Had not seen it", versions: [first, edit()] };
  const shown = (await sync([late, highlight])).annotations.find(({ id }) => id === highlight.id);
  assert.equal(shown.note, "Later", "a device that had not seen the latest is shown it instead");
  const merged = { ...late, versions: [...shown.versions, edit()] };
  assert.equal((await sync([merged])).annotations.find(({ id }) => id === highlight.id).note, late.note);

  const removal = { id: bookmark.id, deleted: true, versions: [first, edit()] };
  await sync([removal]);
  const lost = { ...highlight, id: randomUUID() };
  await sync([{ ...removal, id: lost.id }]);
  const after = await sync([{ ...bookmark, versions: [...removal.versions, edit()] }, lost, removal]);
  assert.equal(after.annotations.length, 1, "a removed one stays removed, even if this server never had it");

  assert.deepEqual((await sync([], other)).annotations, [], "another reader sees none of them");
  assert.equal((await call(path, null)).status, 401);
  assert.equal((await call(`/api/me/item/${randomUUID()}/annotations`, reader)).status, 404);
  assert.equal(
    (await call(path, reader, { changes: [{ ...highlight, kind: "scribble" }] })).status,
    400,
    "unknown kinds are refused",
  );
  const kept = await json(path, reader);
  assert.equal(kept.annotations.length, 1);
  assert.deepEqual(
    new Map(kept.removed.map(({ id, versions }) => [id, versions])),
    new Map([bookmark.id, lost.id].map((id) => [id, removal.versions])),
  );
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.equal(
    heard.length,
    5,
    "the reader's other devices hear of each change that was kept, and only those",
  );
  assert.ok(heard.every((id) => id === item.id));
});
