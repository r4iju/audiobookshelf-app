import "server-only";
import { createHash } from "node:crypto";
import { lstat } from "node:fs/promises";
import { z } from "zod";
import { type Account, findAccount, requireAdministrator } from "./accounts";
import { findLibrary, mediaFolders, mountedPath, scanLibrary } from "./catalog";
import { database } from "./data";

const RETRY = 5 * 60_000;
const LONGEST_RETRY = 24 * 60 * 60_000;
/** Raise this when a scan reads the same files differently, so existing libraries are scanned again after an update. */
const SCAN_RULES = 2;
const stateSchema = z.object({ signature: z.string(), failures: z.number(), retryAt: z.number().nullable() });
type State = z.infer<typeof stateSchema>;

function interval() {
  const seconds = Number(process.env.LEAFWAKE_AUTO_SCAN_SECONDS || 60);
  if (!Number.isInteger(seconds) || seconds < 0 || seconds > 86400)
    throw new Error("LEAFWAKE_AUTO_SCAN_SECONDS must be 0 (off) to 86400");
  return seconds * 1000;
}
function readState(libraryId: string): State | null {
  const row = database()
    .prepare("SELECT content FROM product_settings WHERE key=?")
    .get(`library_watch:${libraryId}`);
  return row ? stateSchema.parse(JSON.parse(String(row.content))) : null;
}
function writeState(libraryId: string, state: State) {
  database()
    .prepare(
      "INSERT INTO product_settings VALUES(?,?) ON CONFLICT(key) DO UPDATE SET content=excluded.content",
    )
    .run(`library_watch:${libraryId}`, JSON.stringify(state));
}
/** Whether the library still lists a book below this folder. */
function listsBooksIn(libraryId: string, folder: string) {
  return Boolean(
    database()
      .prepare(
        "SELECT 1 FROM catalog_items WHERE library_id=? AND (source_path=? OR substr(source_path,1,?)=?) AND COALESCE(json_extract(content,'$.isMissing'),0)=0 AND COALESCE(json_extract(content,'$.historyOnly'),0)=0 AND id NOT IN (SELECT item_id FROM retired_items) LIMIT 1",
      )
      .get(libraryId, folder, folder.length + 1, `${folder}/`),
  );
}
async function inventory(folders: { fullPath: string }[]) {
  const entries = [`rules ${SCAN_RULES}`];
  const budget = { entries: 0 };
  const empty: string[] = [];
  for (const { fullPath } of folders) {
    const folder = await mountedPath(fullPath);
    const sidecars: string[] = [];
    const groups = await mediaFolders(folder, budget, undefined, sidecars);
    if (!groups.size) empty.push(folder);
    for (const path of [...[...groups].flatMap(([directory, paths]) => [directory, ...paths]), ...sidecars]) {
      const stat = await lstat(path);
      entries.push(`${path}\0${stat.isDirectory() ? "" : stat.size}\0${stat.mtimeMs}`);
    }
  }
  return { empty, signature: createHash("sha256").update(entries.sort().join("\n")).digest("hex") };
}

declare global {
  var leafwakeLibraryWatch:
    | { running: boolean; timer: ReturnType<typeof setInterval>; seen: Map<string, string> }
    | undefined;
}
export function startLibraryWatch() {
  if (globalThis.leafwakeLibraryWatch) return;
  const every = interval();
  if (!every) return;
  const timer = setInterval(() => {
    void tick().catch(() => {});
  }, every);
  timer.unref();
  globalThis.leafwakeLibraryWatch = { running: false, timer, seen: new Map() };
}
async function tick() {
  const worker = globalThis.leafwakeLibraryWatch;
  if (!worker || worker.running || globalThis.leafwakeMaintenance) return;
  const owner = database().prepare("SELECT id FROM users WHERE type='root' AND active=1").get();
  if (!owner) return;
  worker.running = true;
  try {
    for (const row of database().prepare("SELECT id, content FROM libraries").all()) {
      const id = String(row.id);
      const library = JSON.parse(String(row.content));
      if (library.isArchived || library.mediaType !== "book") continue;
      try {
        await watch(String(owner.id), id, library.folders, worker.seen);
      } catch {
        // An unreadable folder or a scan already in progress: look again on the next tick.
        worker.seen.delete(id);
      }
    }
  } finally {
    worker.running = false;
  }
}
async function watch(
  ownerId: string,
  id: string,
  folders: { fullPath: string }[],
  seen: Map<string, string>,
) {
  const { empty, signature } = await inventory(folders);
  const state = readState(id);
  const known = state?.signature === signature ? state : null;
  // A file still being copied changes between two looks, so scan only once it has settled.
  const settled = seen.get(id) === signature;
  seen.set(id, signature);
  if (known && (known.retryAt === null || known.retryAt > Date.now())) return;
  if (!settled) return;
  // An unmounted share looks like an empty folder, and a scan would mark its books as missing.
  if (empty.some((folder) => listsBooksIn(id, folder))) return;
  record(id, signature, await scanLibrary(findAccount(ownerId), id), known?.failures ?? 0);
}
/** A scan the owner asks for. The watcher goes on from the files as they were before it, so it sees every later change. */
export async function scanNow(actor: Account, id: string) {
  requireAdministrator(actor);
  const library = findLibrary(id);
  const before = library.mediaType === "book" ? await inventory(library.folders).catch(() => null) : null;
  const report = await scanLibrary(actor, id);
  record(id, before?.signature ?? "", report, 0);
  return report;
}
function record(
  id: string,
  signature: string,
  report: Awaited<ReturnType<typeof scanLibrary>>,
  before: number,
) {
  const failures = report.status === "complete" && !report.errors.length ? 0 : before + 1;
  writeState(id, {
    signature,
    failures,
    retryAt: failures ? Date.now() + Math.min(LONGEST_RETRY, RETRY * 2 ** (failures - 1)) : null,
  });
}
