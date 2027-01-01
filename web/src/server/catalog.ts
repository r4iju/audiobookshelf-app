import { feedForItem } from "./feeds";
import { imageType } from "./image-format";
import { serverSettings } from "./server-settings";
import "server-only";
import { execFile } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { lstat, open, readdir, realpath } from "node:fs/promises";
import { basename, delimiter, extname, isAbsolute, relative, resolve, sep } from "node:path";
import { z } from "zod";
import {
  bookMetadataSchema,
  type Library,
  type LibraryItem,
  libraryItemSchema,
  librarySchema,
  mediaProgressSchema,
} from "@/lib/abs/schemas";
import {
  type Account,
  canReadLibrary,
  canReadMedia,
  DomainError,
  permissions,
  requireAdministrator,
} from "./accounts";
import {
  catalogChanged,
  database,
  managedMediaDirectory,
  progressGeneration,
  progressGenerations,
  transaction,
} from "./data";
import { readEpub } from "./epub";
import { type BookDetails, parseOpf } from "./opf";
import { releaseDetails } from "./release-name";
export const createLibrarySchema = z.object({
  name: z.string().trim().min(1).max(256),
  mediaType: z.enum(["book", "podcast"]).default("book"),
  folders: z
    .array(z.object({ fullPath: z.string().min(1).max(4096) }))
    .min(1)
    .max(32),
});
const audio: Record<string, string> = {
  ".mp3": "audio/mpeg",
  ".m4b": "audio/mp4",
  ".m4a": "audio/mp4",
  ".flac": "audio/flac",
  ".ogg": "audio/ogg",
  ".opus": "audio/ogg",
  ".wav": "audio/wav",
  ".aac": "audio/aac",
};
const documentTypes: Record<string, string> = {
  ".epub": "application/epub+zip",
  ".pdf": "application/pdf",
  ".mobi": "application/x-mobipocket-ebook",
  ".azw3": "application/vnd.amazon.mobi8-ebook",
  ".cbz": "application/vnd.comicbook+zip",
  ".cbr": "application/vnd.comicbook-rar",
};
const documents = new Set(Object.keys(documentTypes));
export function within(root: string, path: string) {
  const tail = relative(root, path);
  return tail === "" || (!tail.startsWith(`..${sep}`) && tail !== ".." && !isAbsolute(tail));
}
export async function mountedPath(path: string) {
  if (!isAbsolute(path)) throw new DomainError(400, "An absolute mounted folder is required");
  try {
    managedMediaDirectory();
    const canonical = await realpath(path);
    const roots = await Promise.all(
      [
        ...(process.env.LEAFWAKE_MEDIA_ROOTS || "/media").split(delimiter).filter(Boolean),
        managedMediaDirectory(),
      ].map((path) => realpath(path)),
    );
    if (!roots.some((root) => within(root, canonical)))
      throw new DomainError(400, "Folder is outside configured media roots");
    if (!(await lstat(canonical)).isDirectory())
      throw new DomainError(400, "A mounted directory is required");
    return canonical;
  } catch (error) {
    if (error instanceof DomainError) throw error;
    throw new DomainError(400, "Mounted folder is unavailable");
  }
}
export async function createLibrary(actor: Account, input: z.infer<typeof createLibrarySchema>) {
  requireAdministrator(actor);
  const folders = await Promise.all(
    input.folders.map(async (folder) => ({ id: randomUUID(), fullPath: await mountedPath(folder.fullPath) })),
  );
  for (const [index, folder] of folders.entries()) {
    if (
      folders
        .slice(0, index)
        .some((other) => within(other.fullPath, folder.fullPath) || within(folder.fullPath, other.fullPath))
    )
      throw new DomainError(400, "Library folders cannot overlap");
  }
  const library = transaction((db) => {
    requireAdministrator(actor);
    const library = librarySchema.parse({
      id: randomUUID(),
      name: input.name,
      mediaType: input.mediaType,
      folders,
      displayOrder: db.prepare("SELECT COUNT(*) AS total FROM libraries").get()?.total,
      settings: { coverAspectRatio: 1 },
    });
    db.prepare("INSERT INTO libraries VALUES (?, ?)").run(library.id, JSON.stringify(library));
    return library;
  });
  catalogChanged();
  return library;
}
export const editLibrarySchema = z.object({
  name: z.string().trim().min(1).max(256).optional(),
  displayOrder: z.number().int().min(0).max(10000).optional(),
  isArchived: z.boolean().optional(),
  settings: z.object({ coverAspectRatio: z.number().min(0.3).max(3) }).optional(),
  folders: z
    .array(z.object({ id: z.string().optional(), fullPath: z.string().max(4096) }))
    .min(1)
    .max(32)
    .optional(),
});
export function managedLibraries(actor: Account) {
  requireAdministrator(actor);
  return database()
    .prepare("SELECT content FROM libraries")
    .all()
    .map((row) => librarySchema.parse(JSON.parse(z.string().parse(row.content))));
}
export async function editLibrary(
  actor: Account,
  id: string,
  input: z.infer<typeof editLibrarySchema>,
  authorize: () => Account,
) {
  requireAdministrator(actor);
  const before = findLibrary(id);
  const folders = input.folders
    ? await Promise.all(
        input.folders.map(async (folder) => ({
          id: folder.id ?? before.folders.find((old) => old.fullPath === folder.fullPath)?.id ?? randomUUID(),
          fullPath: await mountedPath(folder.fullPath),
        })),
      )
    : before.folders;
  if (new Set(folders.map((folder) => folder.id)).size !== folders.length)
    throw new DomainError(400, "Duplicate folder identity");
  for (const [index, folder] of folders.entries())
    if (
      folders
        .slice(0, index)
        .some((other) => within(other.fullPath, folder.fullPath) || within(folder.fullPath, other.fullPath))
    )
      throw new DomainError(400, "Library folders cannot overlap");
  const value = transaction((db) => {
    requireAdministrator(authorize());
    const current = findLibrary(id);
    if (db.prepare("SELECT id FROM scan_runs WHERE library_id=? AND status='running'").get(id))
      throw new DomainError(409, "Wait for the running scan before changing this library");
    if (JSON.stringify(current) !== JSON.stringify(before))
      throw new DomainError(409, "Library changed; reload before saving");
    for (const row of db.prepare("SELECT source_path FROM catalog_items WHERE library_id=?").all(id))
      if (!folders.some((folder) => within(folder.fullPath, z.string().parse(row.source_path))))
        throw new DomainError(
          409,
          "Keep folders containing existing items. Archive the library to retire it without losing history.",
        );
    const value = librarySchema.parse({ ...current, ...input, folders });
    db.prepare("UPDATE libraries SET content=? WHERE id=?").run(JSON.stringify(value), id);
    return value;
  });
  catalogChanged();
  return value;
}
export function removeLibrary(actor: Account, id: string) {
  requireAdministrator(actor);
  findLibrary(id);
  transaction((db) => {
    requireAdministrator(actor);
    if (db.prepare("SELECT id FROM scan_runs WHERE library_id=? AND status='running'").get(id))
      throw new DomainError(409, "Wait for the running scan before removing this library");
    if (
      db.prepare("SELECT id FROM catalog_items WHERE library_id=? LIMIT 1").get(id) ||
      db.prepare("SELECT id FROM media_lists WHERE library_id=? LIMIT 1").get(id)
    )
      throw new DomainError(409, "Archive populated libraries to retain their media, lists and history");
    db.prepare("DELETE FROM scan_runs WHERE library_id=?").run(id);
    db.prepare("DELETE FROM libraries WHERE id=?").run(id);
  });
  catalogChanged();
}
export function findLibrary(id: string) {
  const row = database().prepare("SELECT content FROM libraries WHERE id = ?").get(id);
  if (!row) throw new DomainError(404, "Not found");
  return librarySchema.parse(JSON.parse(z.string().parse(row.content)));
}
export function librariesFor(actor: Account) {
  return database()
    .prepare("SELECT content FROM libraries")
    .all()
    .map((row) => librarySchema.parse(JSON.parse(z.string().parse(row.content))))
    .filter((library) => canReadLibrary(actor, library.id));
}
/** Libraries with the kinds of media their books hold, so a client can speak of reading or listening. */
export function librariesWithKinds(actor: Account) {
  const holds = (test: string) =>
    database().prepare(
      `SELECT 1 FROM catalog_items WHERE library_id=? AND COALESCE(json_extract(content,'$.historyOnly'),0)=0 AND id NOT IN (SELECT item_id FROM retired_items) AND ${test} LIMIT 1`,
    );
  const audio = holds("json_extract(content,'$.media.numTracks')>0");
  const ebook = holds("json_extract(content,'$.media.ebookFormat') IS NOT NULL");
  return librariesFor(actor).map((library) =>
    library.mediaType === "book"
      ? {
          ...library,
          mediaKinds: [
            ...(audio.get(library.id) ? ["audio"] : []),
            ...(ebook.get(library.id) ? ["ebook"] : []),
          ],
        }
      : library,
  );
}
function itemRow(row: unknown) {
  return libraryItemSchema.parse(JSON.parse(z.object({ content: z.string() }).parse(row).content));
}
function allowed(actor: Account, item: LibraryItem, history = false) {
  if (!history && item.historyOnly) return false;
  if (
    history &&
    item.historicalTagsUnknown &&
    !permissions.parse(JSON.parse(actor.permissions)).accessAllTags
  )
    return false;
  if (!history && database().prepare("SELECT item_id FROM retired_items WHERE item_id=?").get(item.id))
    return false;
  return canReadMedia(actor, {
    libraryId: item.libraryId,
    explicit: Boolean(item.media.metadata.explicit),
    tags: item.media.tags,
  });
}
/** How far a book has been listened to or read, whichever is further. */
const furthest = (record?: { progress?: number | null; ebookProgress?: number | null }) =>
  Math.max(record?.progress ?? 0, record?.ebookProgress ?? 0);
function withDownloads(original: LibraryItem) {
  const item = { ...original, rssFeed: feedForItem(original.id) };
  if (item.mediaType !== "podcast") return item;
  const jobs = database()
    .prepare(
      "SELECT id,state,content FROM podcast_jobs WHERE item_id=? AND state IN ('queued','running') ORDER BY updated_at,id",
    )
    .all(item.id);
  return {
    ...item,
    episodeDownloadsQueued: jobs
      .filter((job) => job.state === "queued")
      .map((job) => ({
        id: job.id,
        libraryItemId: item.id,
        episodeDisplayTitle: JSON.parse(z.string().parse(job.content)).title ?? "",
        ...JSON.parse(z.string().parse(job.content)),
      })),
    episodesDownloading: jobs
      .filter((job) => job.state === "running")
      .map((job) => ({
        id: job.id,
        libraryItemId: item.id,
        episodeDisplayTitle: JSON.parse(z.string().parse(job.content)).title ?? "",
        ...JSON.parse(z.string().parse(job.content)),
      })),
  };
}
export function itemFor(actor: Account, id: string) {
  if (!actor.active) throw new DomainError(401, "Sign-in required");
  const row = database().prepare("SELECT content FROM catalog_items WHERE id = ?").get(id);
  if (!row) throw new DomainError(404, "Not found");
  const item = itemRow(row);
  if (!allowed(actor, item)) throw new DomainError(404, "Not found");
  return {
    ...withDownloads(item),
    progressGeneration: progressGeneration(actor.id, id),
    progressGenerations: progressGenerations(actor.id, id),
  };
}
export function historyItemFor(actor: Account, id: string) {
  if (!actor.active) throw new DomainError(401, "Sign-in required");
  const row = database().prepare("SELECT content FROM catalog_items WHERE id=?").get(id);
  if (!row) throw new DomainError(404, "Not found");
  const item = itemRow(row);
  if (!allowed(actor, item, true)) throw new DomainError(404, "Not found");
  return item;
}
export function itemsFor(actor: Account, id: string, includeGenerations = true) {
  findLibrary(id);
  if (!canReadLibrary(actor, id)) throw new DomainError(404, "Not found");
  return database()
    .prepare("SELECT content FROM catalog_items WHERE library_id = ?")
    .all(id)
    .map(itemRow)
    .map(withDownloads)
    .filter((item) => allowed(actor, item))
    .map((item) =>
      includeGenerations
        ? {
            ...item,
            progressGeneration: progressGeneration(actor.id, item.id),
            progressGenerations: progressGenerations(actor.id, item.id),
          }
        : item,
    );
}
export function pagedItems(actor: Account, id: string, params: URLSearchParams) {
  const limit = z.coerce
    .number()
    .int()
    .min(1)
    .max(params.get("limit") === "0" ? 10000 : 200)
    .parse(params.get("limit") === "0" ? 10000 : (params.get("limit") ?? 50));
  const page = z.coerce
    .number()
    .int()
    .min(0)
    .max(100000)
    .parse(params.get("page") ?? 0);
  let items = itemsFor(actor, id);
  const progress = new Map(
    database()
      .prepare("SELECT item_id, content FROM media_progress WHERE user_id = ? AND episode_id = ''")
      .all(actor.id)
      .map((row) => [
        z.string().parse(row.item_id),
        mediaProgressSchema.parse(JSON.parse(z.string().parse(row.content))),
      ]),
  );
  const filter = params.get("filter");
  let selectedSeries: string | undefined;
  if (filter) {
    const dot = filter.indexOf(".");
    if (dot < 1) throw new DomainError(400, "Invalid item filter");
    const group = filter.slice(0, dot);
    const value = Buffer.from(decodeURIComponent(filter.slice(dot + 1)), "base64").toString("utf8");
    if (group === "series") selectedSeries = value;
    items = items.filter((item) => {
      const metadata = item.media.metadata;
      switch (group) {
        case "authors":
          return metadata.authors?.some((author) => author.id === value) ?? false;
        case "series":
          return metadata.series?.some((series) => series.id === value) ?? false;
        case "tags":
          return item.media.tags.includes(value);
        case "genres":
          return metadata.genres.includes(value);
        case "narrators":
          return metadata.narrators?.includes(value) ?? false;
        case "publishers":
          return metadata.publisher === value;
        case "languages":
          return metadata.language === value;
        case "progress": {
          const record = progress.get(item.id);
          switch (value) {
            case "finished":
              return Boolean(record?.isFinished);
            case "in-progress":
              return !record?.isFinished && furthest(record) > 0;
            case "not-started":
              return !record || (!record.startedAt && furthest(record) === 0);
            case "not-finished":
              return !record?.isFinished;
            default:
              throw new DomainError(400, "Unsupported progress filter");
          }
        }
        case "ebooks":
          return value === "ebook"
            ? Boolean(item.media.ebookFile)
            : value === "supplementary"
              ? Boolean(item.libraryFiles?.some((file) => file.fileType === "ebook" && file.isSupplementary))
              : false;
        case "missing":
          return Boolean(item.isMissing);
        case "issues":
          return Boolean(item.isMissing || item.isInvalid);
        default:
          throw new DomainError(400, "Unsupported item filter");
      }
    });
  }
  const sort = params.get("sort") ?? "addedAt";
  const value = (item: LibraryItem): string | number => {
    switch (sort) {
      case "sequence": {
        const sequence = item.media.metadata.series?.find((series) => series.id === selectedSeries)?.sequence;
        return sequence != null && sequence !== "" && Number.isFinite(Number(sequence))
          ? Number(sequence)
          : Infinity;
      }
      case "media.metadata.publisher":
        return item.media.metadata.publisher ?? "";
      case "media.metadata.title":
        return item.media.metadata.title;
      case "media.metadata.author":
        return item.media.metadata.author ?? "";
      case "media.metadata.authorName":
        return item.media.metadata.authorName ?? "";
      case "media.metadata.authorNameLF":
        return (
          item.media.metadata.authors
            ?.map((author) => {
              const words = author.name.trim().split(/\s+/);
              const last = words.pop() ?? "";
              return words.length ? `${last}, ${words.join(" ")}` : last;
            })
            .join(", ") ?? ""
        );
      case "media.metadata.publishedYear":
        return item.media.metadata.publishedYear ?? "";
      case "media.duration":
        return item.media.duration ?? 0;
      case "media.numTracks":
        return item.media.numTracks ?? 0;
      case "size":
        return item.libraryFiles?.reduce((sum, file) => sum + (file.metadata.size ?? 0), 0) ?? 0;
      case "addedAt":
        return item.addedAt ?? 0;
      case "birthtimeMs":
        return z.number().parse(item.birthtimeMs ?? 0);
      case "mtimeMs":
        return z.number().parse(item.mtimeMs ?? 0);
      case "progress":
        return furthest(progress.get(item.id));
      case "progress.createdAt":
        return progress.get(item.id)?.startedAt ?? 0;
      case "progress.finishedAt":
        return progress.get(item.id)?.finishedAt ?? 0;
      case "random":
        return createHash("sha256")
          .update(`${actor.id}:${id}:${Math.floor(Date.now() / 86400000)}:${item.id}`)
          .digest("hex");
      default:
        throw new DomainError(400, "Unsupported item sort");
    }
  };
  items.sort((a, b) => {
    const left = value(a);
    const right = value(b);
    return (
      (typeof left === "number" && typeof right === "number"
        ? left - right
        : String(left).localeCompare(String(right), undefined, { numeric: true })) || a.id.localeCompare(b.id)
    );
  });
  if (params.get("desc") === "1") items.reverse();
  if (params.get("collapseseries") === "1" && !filter?.startsWith("series.")) {
    const counts = new Map<string, number>();
    for (const item of items) {
      const series = item.media.metadata.series?.[0];
      if (series) counts.set(series.id, (counts.get(series.id) ?? 0) + 1);
    }
    const seen = new Set<string>();
    items = items.flatMap((item) => {
      const series = item.media.metadata.series?.[0];
      if (!series) return [item];
      if (seen.has(series.id)) return [];
      seen.add(series.id);
      return [
        {
          ...item,
          collapsedSeries: { id: series.id, name: series.name, numBooks: counts.get(series.id) ?? 1 },
        },
      ];
    });
  }
  return { results: items.slice(page * limit, (page + 1) * limit), total: items.length, page, limit };
}
const probeSchema = z.object({
  format: z.object({
    duration: z.coerce.number().finite().nonnegative(),
    tags: z.record(z.string(), z.string()).optional(),
  }),
  chapters: z
    .array(
      z.object({
        start_time: z.coerce.number().finite().nonnegative(),
        end_time: z.coerce.number().finite().nonnegative(),
        tags: z.object({ title: z.string().optional() }).optional(),
      }),
    )
    .default([]),
});
let probes = 0;
async function probe(path: string) {
  if (probes >= serverSettings().maxMediaProbes) throw new Error("Media probe capacity exceeded");
  probes++;
  try {
    return probeSchema.parse(
      JSON.parse(
        await new Promise<string>((resolve, reject) =>
          execFile(
            "ffprobe",
            ["-v", "error", "-show_format", "-show_chapters", "-of", "json", path],
            { timeout: 30000, maxBuffer: 2 * 1024 * 1024 },
            (error, stdout) => (error ? reject(error) : resolve(stdout)),
          ),
        ),
      ),
    );
  } finally {
    probes--;
  }
}
const metadataSchema = z.object({
  title: z.string().optional(),
  subtitle: z.string().optional(),
  description: z.string().optional(),
  explicit: z.boolean().optional(),
  tags: z.array(z.string()).optional(),
  authors: z.array(z.string()).optional(),
  narrators: z.array(z.string()).optional(),
  genres: z.array(z.string()).optional(),
  series: z
    .array(
      z.union([
        z.string(),
        z.object({
          name: z.string(),
          sequence: z
            .union([z.string(), z.number()])
            .nullish()
            .transform((value) => (value == null ? null : String(value))),
        }),
      ]),
    )
    .optional(),
  publishedYear: z
    .union([z.string(), z.number()])
    .optional()
    .transform((value) => (value == null ? undefined : String(value))),
  publisher: z.string().optional(),
  language: z.string().optional(),
});
const errorSchema = z.object({ path: z.string(), message: z.string() });
export const scanReportSchema = z.object({
  id: z.string(),
  status: z.enum(["running", "complete", "failed", "interrupted"]),
  scanned: z.number(),
  errors: z.array(errorSchema),
});
type ScanError = z.infer<typeof errorSchema>;
type ScannedFile = {
  id: string;
  itemId: string;
  path: string;
  content: {
    ino: string;
    fileType: string;
    metadata: { filename: string; ext: string; size: number };
    mimeType: string;
    index: number;
    duration: number;
    startOffset: number;
    isSupplementary?: boolean;
    /** Left out of playback by the owner of an imported library. */
    exclude?: boolean;
  };
};
async function openConfined(folder: string, path: string) {
  const entry = await lstat(path);
  if (entry.isSymbolicLink()) throw new Error("Metadata symlink skipped");
  if (!entry.isFile()) throw new Error("Metadata is not a regular file");
  const canonical = await realpath(path);
  if (!within(folder, canonical)) throw new Error("Metadata escaped its mounted folder");
  const handle = await open(canonical, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = await handle.stat();
    const opened =
      process.platform === "linux" ? await realpath(`/proc/self/fd/${handle.fd}`) : await realpath(canonical);
    if (!within(folder, opened) || !stat.isFile()) throw new Error("Metadata escaped its mounted folder");
    return { handle, size: stat.size };
  } catch (error) {
    await handle.close();
    throw error;
  }
}
async function readSidecar(folder: string, path: string, limit: number) {
  const { handle, size } = await openConfined(folder, path);
  try {
    if (size > limit) throw new Error("Sidecar exceeds its size limit");
    const bytes = Buffer.alloc(limit + 1);
    let total = 0;
    while (total < bytes.length) {
      const read = await handle.read(bytes, total, bytes.length - total, total);
      if (!read.bytesRead) break;
      total += read.bytesRead;
    }
    if (total > limit) throw new Error("Sidecar exceeds its size limit");
    return bytes.subarray(0, total);
  } finally {
    await handle.close();
  }
}
type IdentityPool = Map<string, { id: string; name: string }>;
async function readMetadata(folder: string, path: string) {
  return JSON.parse((await readSidecar(folder, path, 262144)).toString("utf8"));
}
/** A book that is a single file has no folder of its own to hold anything beside it. */
const absent = (error: unknown) =>
  error instanceof Error && "code" in error && (error.code === "ENOENT" || error.code === "ENOTDIR");
async function optionalSidecar(folder: string, path: string, limit: number) {
  try {
    return await readSidecar(folder, path, limit);
  } catch (error) {
    if (absent(error)) return null;
    throw error;
  }
}
const coverLimit = 5242880;
/** Covers are kept in the database, whose backup is limited to 256 MiB, so a large one is stored smaller. */
async function storedCover(bytes: Buffer) {
  const mime = imageType(bytes);
  if (bytes.length <= 153600) return { mime, bytes };
  const smaller = await new Promise<Buffer | null>((done) => {
    const child = execFile(
      "ffmpeg",
      [
        ...["-v", "error", "-f", mime === "image/png" ? "png_pipe" : "jpeg_pipe", "-i", "pipe:0"],
        ...["-vf", "scale=w='min(800,iw)':h=-2", "-frames:v", "1", "-pix_fmt", "yuvj420p", "-q:v", "4"],
        ...["-f", "mjpeg", "pipe:1"],
      ],
      { encoding: "buffer", timeout: 20000, maxBuffer: coverLimit },
      (error, stdout) => done(error || !stdout.length ? null : stdout),
    );
    child.stdin?.on("error", () => {});
    child.stdin?.end(bytes);
  });
  return smaller && smaller.length < bytes.length ? { mime: "image/jpeg", bytes: smaller } : { mime, bytes };
}
async function fileStamp(path: string) {
  try {
    const stat = await lstat(path);
    return `${basename(path)}:${stat.size}:${stat.mtimeMs}`;
  } catch {
    return null;
  }
}
/** What an ebook folder says about its book: Calibre's metadata.opf, or the EPUB when that does not name the book. */
async function ebookDetails(folder: string, directory: string, epub: string | undefined, wantCover: boolean) {
  let details: BookDetails | null = null;
  const opf = await optionalSidecar(folder, resolve(directory, "metadata.opf"), 1048576);
  try {
    if (opf) details = parseOpf(opf.toString("utf8")).details;
  } catch {
    // An unreadable document is treated as absent.
  }
  const calibre = Boolean(opf);
  const complete = Boolean(details?.title && details.authors);
  if (!epub || (complete && !wantCover)) return { details, cover: null, calibre };
  const { handle } = await openConfined(folder, epub);
  try {
    const own = await readEpub(handle.fd, coverLimit);
    const known = Object.entries(details ?? {}).filter(([, value]) => value !== undefined);
    return {
      details: complete ? details : { ...own.details, ...Object.fromEntries(known) },
      cover: wantCover ? own.cover : null,
      calibre,
    };
  } catch {
    return { details, cover: null, calibre };
  } finally {
    await handle.close();
  }
}
function identityPool() {
  const pool: IdentityPool = new Map();
  for (const row of database().prepare("SELECT content FROM catalog_items").all()) {
    const item = itemRow(row);
    for (const kind of ["authors", "series"] as const)
      for (const ref of item.media.metadata[kind] ?? [])
        if (!pool.has(`${kind}:${ref.name}`)) pool.set(`${kind}:${ref.name}`, { id: ref.id, name: ref.name });
  }
  return pool;
}
function identity(
  pool: IdentityPool,
  kind: "authors" | "series",
  name: string,
  prior: { id: string; name: string }[],
) {
  const previous = prior.find((ref) => ref.name === name) ?? pool.get(`${kind}:${name}`);
  if (previous) return { id: previous.id, name };
  const ref = { id: createHash("sha256").update(`${kind}:${name}`).digest("hex").slice(0, 32), name };
  database().prepare("INSERT OR IGNORE INTO identity_creation VALUES(?,?,?)").run(kind, ref.id, Date.now());
  pool.set(`${kind}:${name}`, ref);
  return ref;
}
export function metadataIdentity(
  kind: "authors" | "series",
  name: string,
  prior: { id: string; name: string }[],
) {
  return identity(identityPool(), kind, name, prior);
}
type ScanRecord = {
  item: LibraryItem;
  path: string;
  files: ScannedFile[];
  expectedContent: string | null;
  cover: { mime: string; bytes: Buffer } | null;
};
const sidecarNames = new Set([
  "metadata.json",
  "metadata.opf",
  "cover.jpg",
  "cover.png",
  "desc.txt",
  "reader.txt",
]);
export async function mediaFolders(
  folder: string,
  budget: { entries: number },
  errors?: ScanError[],
  sidecars?: string[],
) {
  const groups = new Map<string, string[]>();
  async function walk(directory: string, depth: number) {
    if (!within(folder, await realpath(directory)) || (await lstat(directory)).isSymbolicLink())
      throw new Error("Scan directory escaped its mounted folder");
    if (depth > serverSettings().maxScanDepth) throw new Error("Folder nesting exceeds scan limit");
    for (const entry of await readdir(directory, { withFileTypes: true })) {
      if (++budget.entries > serverSettings().maxScanEntries)
        throw new Error("Folder entry count exceeds scan limit");
      const path = resolve(directory, entry.name);
      if (entry.isSymbolicLink()) {
        errors?.push({ path, message: "Symlink skipped" });
        continue;
      }
      if (entry.isDirectory()) {
        await walk(path, depth + 1);
        continue;
      }
      if (entry.isFile() && sidecarNames.has(entry.name)) sidecars?.push(path);
      const ext = extname(entry.name).toLowerCase();
      if (entry.isFile() && (audio[ext] || documents.has(ext))) {
        const group = groups.get(directory) ?? [];
        group.push(path);
        groups.set(directory, group);
      }
    }
  }
  await walk(folder, 0);
  return groups;
}
/**
 * A book imported as a single file stays known by that file instead of joining the others in its folder,
 * unless an earlier scan already moved it, and the listening since then, to the folder.
 */
function bookSources(library: Library, groups: Map<string, string[]>) {
  const known = database().prepare(
    "SELECT 1 FROM catalog_items AS single WHERE library_id=? AND source_path=? AND NOT (COALESCE(json_extract(content,'$.isMissing'),0)=1 AND EXISTS (SELECT 1 FROM catalog_items AS whole JOIN media_files ON media_files.item_id=whole.id WHERE whole.library_id=single.library_id AND whole.source_path=? AND media_files.source_path=single.source_path AND media_files.id IN (SELECT json_extract(value,'$.ino') FROM json_each(whole.content,'$.libraryFiles'))))",
  );
  const sources: [string, string[]][] = [];
  for (const [directory, paths] of groups) {
    const single = paths.filter((path) => known.get(library.id, path, directory));
    for (const path of single) sources.push([path, [path]]);
    const rest = paths.filter((path) => !single.includes(path));
    if (rest.length) sources.push([directory, rest]);
  }
  return sources;
}
async function* scanFolder(
  library: Library,
  folder: string,
  errors: ScanError[],
  pool: IdentityPool,
  budget = { entries: 0, books: 0 },
): AsyncGenerator<ScanRecord> {
  const groups = await mediaFolders(folder, budget, errors);
  budget.books += groups.size;
  for (const [directory, paths] of bookSources(library, groups)) {
    try {
      const name = paths[0] === directory ? basename(directory, extname(directory)) : basename(directory);
      const previous = database()
        .prepare("SELECT id, content FROM catalog_items WHERE library_id = ? AND source_path = ?")
        .get(library.id, directory);
      const id = previous ? z.string().parse(previous.id) : randomUUID();
      let metadata = metadataSchema.parse({});
      let sidecar: object = {};
      try {
        sidecar = await readMetadata(folder, resolve(directory, "metadata.json"));
        metadata = metadataSchema.parse(sidecar);
      } catch (error) {
        if (!absent(error)) throw error;
      }
      const prior = previous ? itemRow(previous) : null;
      const directories = relative(folder, directory).split(sep).filter(Boolean);
      const namedBook = /^(?:book|vol(?:ume)?)\s*(\d+(?:\.\d+)?)\s*[-:.]\s*(.+)$/i.exec(name);
      const inferredSeries =
        directories.length >= 3
          ? [{ name: directories[directories.length - 2] ?? "", sequence: namedBook?.[1] ?? null }]
          : [];
      const description = await optionalSidecar(folder, resolve(directory, "desc.txt"), 65536);
      const narrator = await optionalSidecar(folder, resolve(directory, "reader.txt"), 16384);
      let scannedCover: ScanRecord["cover"] = null;
      const scansCover = !prior?.media.coverPath || prior.media.coverPath.startsWith("scanned:");
      const storedStamp = prior?.media.coverPath ? prior.media.coverStamp : null;
      let coverStamp: string | null = null;
      for (const name of scansCover ? ["cover.jpg", "cover.png"] : []) {
        const path = resolve(directory, name);
        coverStamp = await fileStamp(path);
        if (!coverStamp) continue;
        if (coverStamp !== storedStamp)
          scannedCover = await storedCover(await readSidecar(folder, path, coverLimit));
        break;
      }
      const files: ScannedFile[] = [];
      const localEpisodes: NonNullable<LibraryItem["media"]["episodes"]> = [];
      const tracks: NonNullable<LibraryItem["media"]["tracks"]> = [];
      const chapters: NonNullable<LibraryItem["media"]["chapters"]> = [];
      const played = new Set(prior?.media.tracks?.map((track) => track.contentUrl.split("/").pop()));
      // An imported book can list a file its owner left out of playback without marking it.
      const unplayed = new Set(
        played.size ? prior?.libraryFiles?.map((file) => file.ino).filter((ino) => !played.has(ino)) : [],
      );
      let duration = 0;
      let embedded: Record<string, string> = {};
      for (const path of paths.sort((a, b) => a.localeCompare(b, undefined, { numeric: true }))) {
        if (!within(folder, await realpath(path)) || !(await lstat(path)).isFile())
          throw new Error("Media path escaped its mounted folder");
        const stat = await lstat(path);
        const ext = extname(path).toLowerCase();
        const old = database()
          .prepare("SELECT id, content FROM media_files WHERE item_id = ? AND source_path = ?")
          .get(id, path);
        const ino = old ? z.string().parse(old.id) : randomUUID();
        if (
          audio[ext] &&
          old &&
          (unplayed.has(ino) || JSON.parse(z.string().parse(old.content)).exclude === true)
        ) {
          const content = {
            ino,
            fileType: "audio",
            metadata: { filename: basename(path), ext: ext.slice(1), size: stat.size },
            mimeType: audio[ext],
            index: 0,
            duration: 0,
            startOffset: 0,
            exclude: true,
          };
          files.push({ id: ino, itemId: id, path, content });
          continue;
        }
        const measured = audio[ext] ? await probe(path) : null;
        if (measured && !Object.keys(embedded).length) embedded = measured.format.tags ?? {};
        const file: ScannedFile["content"] = {
          ino,
          fileType: measured ? "audio" : "ebook",
          metadata: { filename: basename(path), ext: ext.slice(1), size: stat.size },
          mimeType: audio[ext] ?? documentTypes[ext] ?? "application/octet-stream",
          index: tracks.length + 1,
          duration: measured?.format.duration ?? 0,
          startOffset: duration,
        };
        files.push({ id: ino, itemId: id, path, content: file });
        if (measured) {
          tracks.push({
            index: file.index,
            startOffset: duration,
            duration: file.duration,
            title: basename(path),
            contentUrl: `/api/items/${id}/file/${ino}`,
            mimeType: file.mimeType,
          });
          if (measured.chapters.length)
            for (const chapter of measured.chapters)
              chapters.push({
                id: chapters.length,
                start: duration + chapter.start_time,
                end: duration + chapter.end_time,
                title: chapter.tags?.title ?? `Chapter ${chapters.length + 1}`,
              });
          else
            chapters.push({
              id: chapters.length,
              start: duration,
              end: duration + file.duration,
              title: basename(path, ext),
            });
          if (library.mediaType === "podcast") {
            const previousEpisode = prior?.media.episodes?.find((episode) => episode.audioFile?.ino === ino);
            const date = Date.parse(measured.format.tags?.date ?? "");
            localEpisodes.push({
              ...previousEpisode,
              id: previousEpisode?.id ?? randomUUID(),
              libraryItemId: id,
              title: previousEpisode?.title || measured.format.tags?.title || basename(path, ext),
              publishedAt: previousEpisode?.publishedAt ?? (Number.isFinite(date) ? date : stat.birthtimeMs),
              addedAt: previousEpisode?.addedAt ?? stat.birthtimeMs,
              duration: file.duration,
              size: stat.size,
              audioFile: file,
              chapters: measured.chapters.map((chapter, index) => ({
                id: index,
                start: chapter.start_time,
                end: chapter.end_time,
                title: chapter.tags?.title ?? `Chapter ${index + 1}`,
              })),
            });
          }
          duration += file.duration;
        }
      }
      const ebook =
        files.find((file) => file.content.fileType === "ebook" && file.id === prior?.media.ebookFile?.ino) ??
        files.find((file) => file.content.metadata.ext === "epub") ??
        files.find((file) => file.content.fileType === "ebook");
      for (const file of files)
        file.content.isSupplementary = file.content.fileType === "ebook" && file !== ebook;
      let calibre = false;
      if (ebook && !tracks.length) {
        const epub = ebook.content.metadata.ext === "epub" ? ebook.path : undefined;
        const epubStamp = epub && scansCover && !coverStamp ? await fileStamp(epub) : null;
        const own = await ebookDetails(
          folder,
          directory,
          epub,
          epubStamp !== null && epubStamp !== storedStamp,
        );
        metadata = metadataSchema.parse({ ...own.details, ...sidecar });
        calibre = own.calibre;
        if (epubStamp && epubStamp === storedStamp) coverStamp = epubStamp;
        else if (own.cover)
          try {
            scannedCover = await storedCover(own.cover);
            coverStamp = epubStamp;
          } catch {
            // A cover in an unsupported format leaves the book without one.
          }
      }
      let authors =
        metadata.authors ??
        (embedded.artist
          ? [embedded.artist]
          : prior?.media.metadata.authors?.length
            ? prior.media.metadata.authors.map((ref) => ref.name)
            : directories.length >= 2
              ? [directories[0] ?? ""]
              : []);
      const readable = Boolean(ebook) && !tracks.length;
      // Calibre ends its book folders with an identifier and names the file "Title - Author".
      const unnumbered = name.replace(/ \(\d+\)$/, "");
      const numbered =
        calibre ||
        (!/ \((?:1[5-9]|20)\d{2}\)$/.test(name) &&
          basename(ebook?.path ?? "").startsWith(`${unnumbered} - `));
      const folderTitle = readable && numbered ? unnumbered : name;
      let title = metadata.title ?? embedded.album ?? embedded.title ?? namedBook?.[2] ?? folderTitle;
      // Judged by what the folder says, so a rescan decides the same as the first scan.
      const release = readable
        ? releaseDetails(title, metadata.authors ?? (directories.length >= 2 ? [directories[0] ?? ""] : []))
        : null;
      if (release) {
        title = release.title;
        authors = release.authors;
        metadata = {
          ...metadata,
          series: metadata.series?.length || !release.series ? metadata.series : [release.series],
          publishedYear: metadata.publishedYear ?? release.publishedYear,
          publisher: metadata.publisher ?? release.publisher,
        };
      }
      const managedRow = database().prepare("SELECT content FROM metadata_overrides WHERE item_id=?").get(id);
      const managed = managedRow
        ? z
            .object({ metadata: bookMetadataSchema, tags: z.array(z.string()) })
            .parse(JSON.parse(z.string().parse(managedRow.content)))
        : null;
      const directoryStat = await lstat(directory);
      const item = libraryItemSchema.parse({
        id,
        libraryId: library.id,
        mediaType: library.mediaType,
        birthtimeMs: directoryStat.birthtimeMs,
        mtimeMs: directoryStat.mtimeMs,
        addedAt: prior?.addedAt ?? Date.now(),
        updatedAt: Date.now(),
        isMissing: false,
        isInvalid: false,
        media: {
          ...prior?.media,
          id: prior?.media.id ?? id,
          coverStamp,
          coverPath: coverStamp
            ? `scanned:${id}`
            : prior?.media.coverPath?.startsWith("scanned:")
              ? null
              : prior?.media.coverPath,
          metadata: {
            ...prior?.media.metadata,
            ...metadata,
            title,
            description:
              metadata.description ?? prior?.media.metadata.description ?? description?.toString("utf8"),
            authors: authors.map((name) =>
              identity(pool, "authors", name, prior?.media.metadata.authors ?? []),
            ),
            series: (
              metadata.series ??
              (prior?.media.metadata.series?.length ? prior.media.metadata.series : inferredSeries)
            ).map((entry) => {
              const ref = typeof entry === "string" ? { name: entry, sequence: null } : entry;
              return {
                ...identity(pool, "series", ref.name, prior?.media.metadata.series ?? []),
                sequence: ref.sequence,
              };
            }),
            authorName: authors.join(", "),
            narrators:
              metadata.narrators ??
              (prior?.media.metadata.narrators?.length
                ? prior.media.metadata.narrators
                : narrator
                  ? [narrator.toString("utf8").trim()]
                  : []),
            genres:
              metadata.genres ?? (embedded.genre ? [embedded.genre] : (prior?.media.metadata.genres ?? [])),
            ...managed?.metadata,
          },
          tags: managed?.tags ?? metadata.tags ?? prior?.media.tags ?? [],
          duration,
          numTracks: tracks.length,
          numChapters: chapters.length,
          tracks,
          chapters,
          ebookFormat: ebook?.content.metadata.ext ?? null,
          ebookFile: ebook ? { ...ebook.content, ebookFormat: ebook.content.metadata.ext } : null,
        },
        libraryFiles: files.map((file) => file.content),
      });
      if (library.mediaType === "podcast") {
        item.media.metadata = {
          ...item.media.metadata,
          ...prior?.media.metadata,
          type: prior?.media.metadata.type ?? "episodic",
          author: prior?.media.metadata.author ?? embedded.artist ?? authors.join(", "),
        };
        item.media.episodes = [
          ...(prior?.media.episodes ?? []).filter(
            (episode) => !episode.audioFile && !localEpisodes.some((local) => local.id === episode.id),
          ),
          ...localEpisodes,
        ];
        item.media.numEpisodes = item.media.episodes.length;
        item.media.tracks = [];
        item.media.chapters = [];
      }
      yield {
        item,
        path: directory,
        files,
        cover: scannedCover,
        expectedContent: previous ? z.string().parse(previous.content) : null,
      };
    } catch (error) {
      errors.push({
        path: directory,
        message: error instanceof Error ? error.message : "Could not scan media",
      });
    }
  }
}
export async function catalogUpload(libraryId: string, path: string, authorize: () => Account) {
  const library = findLibrary(libraryId),
    errors: ScanError[] = [];
  const records: ScanRecord[] = [];
  for await (const record of scanFolder(library, path, errors, identityPool())) records.push(record);
  if (records.length !== 1 || errors.length)
    throw new DomainError(400, errors[0]?.message ?? "The uploaded file could not be indexed");
  const record = records[0];
  if (!record) throw new DomainError(400, "No uploaded item");
  const item = transaction((db) => {
    const current = authorize();
    if (
      !canReadLibrary(current, libraryId) ||
      JSON.stringify(findLibrary(libraryId)) !== JSON.stringify(library)
    )
      throw new DomainError(409, "Library changed while indexing upload");
    const existing = db
      .prepare("SELECT content FROM catalog_items WHERE library_id=? AND source_path=?")
      .get(libraryId, path);
    if ((existing?.content ?? null) !== record.expectedContent)
      throw new DomainError(409, "Catalog changed while indexing upload");
    db.prepare(
      "INSERT INTO catalog_items VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET content=excluded.content",
    ).run(record.item.id, libraryId, path, JSON.stringify(record.item));
    if (record.cover)
      db.prepare(
        "INSERT INTO item_covers VALUES(?,?,?) ON CONFLICT(item_id) DO UPDATE SET mime=excluded.mime,bytes=excluded.bytes",
      ).run(record.item.id, record.cover.mime, record.cover.bytes);
    else if (!record.item.media.coverPath)
      db.prepare("DELETE FROM item_covers WHERE item_id=?").run(record.item.id);
    for (const file of record.files)
      db.prepare(
        "INSERT INTO media_files VALUES(?,?,?,?) ON CONFLICT(item_id,id) DO UPDATE SET content=excluded.content",
      ).run(file.id, file.itemId, file.path, JSON.stringify(file.content));
    return itemFor(current, record.item.id);
  });
  catalogChanged();
  return item;
}
/** `keepEmpty` leaves the books of an empty folder listed, because an unmounted share looks just like one. */
export async function scanLibrary(actor: Account, id: string, { keepEmpty = false } = {}) {
  requireAdministrator(actor);
  const library = findLibrary(id);
  if (library.isArchived) throw new DomainError(409, "Unarchive the library before scanning");
  const scanId = randomUUID();
  transaction((db) => {
    if (db.prepare("SELECT id FROM scan_runs WHERE library_id = ? AND status = 'running'").get(id))
      throw new DomainError(409, "A scan is already running");
    db.prepare("INSERT INTO scan_runs VALUES (?, ?, 'running', ?, NULL, NULL)").run(scanId, id, Date.now());
  });
  const errors: ScanError[] = [];
  const snapshots = new Map(
    database()
      .prepare("SELECT id,content FROM catalog_items WHERE library_id=?")
      .all(id)
      .map((row) => [z.string().parse(row.id), z.string().parse(row.content)]),
  );
  const unchanged = () => {
    requireAdministrator(actor);
    if (JSON.stringify(findLibrary(id)) !== JSON.stringify(library))
      throw new DomainError(409, "Library changed while scanning; run the scan again");
  };
  const seen = new Set<string>();
  const visited = new Set<string>();
  const kept: string[] = [];
  let batch: ScanRecord[] = [];
  const commit = () => {
    if (!batch.length) return;
    transaction((db) => {
      unchanged();
      for (const record of batch) saveRecord(db, record);
    });
    batch = [];
    catalogChanged();
  };
  const saveRecord = (db: ReturnType<typeof database>, record: ScanRecord) => {
    const current = db
      .prepare("SELECT content FROM catalog_items WHERE library_id=? AND source_path=?")
      .get(id, record.path);
    if (
      (current?.content ?? null) !== record.expectedContent ||
      (current && snapshots.get(record.item.id) !== current.content)
    ) {
      errors.push({ path: record.path, message: "Changed while it was scanned; scan again to update it" });
      return;
    }
    db.prepare(
      "INSERT INTO catalog_items VALUES (?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET content = excluded.content",
    ).run(record.item.id, id, record.path, JSON.stringify(record.item));
    if (record.cover)
      db.prepare(
        "INSERT INTO item_covers VALUES(?,?,?) ON CONFLICT(item_id) DO UPDATE SET mime=excluded.mime,bytes=excluded.bytes",
      ).run(record.item.id, record.cover.mime, record.cover.bytes);
    else if (!record.item.media.coverPath)
      db.prepare("DELETE FROM item_covers WHERE item_id=?").run(record.item.id);
    for (const file of record.files)
      db.prepare(
        "INSERT INTO media_files VALUES (?, ?, ?, ?) ON CONFLICT(item_id,id) DO UPDATE SET content = excluded.content",
      ).run(file.id, file.itemId, file.path, JSON.stringify(file.content));
  };
  try {
    const pool = identityPool(),
      budget = { entries: 0, books: 0 };
    let coverBytes = 0;
    for (const folder of library.folders) {
      const root = await mountedPath(folder.fullPath);
      const before = budget.books;
      for await (const record of scanFolder(library, root, errors, pool, budget)) {
        // Folders of one library can overlap.
        if (visited.has(record.path)) continue;
        visited.add(record.path);
        seen.add(record.item.id);
        batch.push(record);
        coverBytes += record.cover?.bytes.length ?? 0;
        if (batch.length < 200 && coverBytes < 33554432) continue;
        commit();
        coverBytes = 0;
      }
      if (keepEmpty && budget.books === before) kept.push(root);
    }
    commit();
    for (const row of database()
      .prepare("SELECT id, source_path, content FROM catalog_items WHERE library_id = ?")
      .all(id)) {
      const before = snapshots.get(z.string().parse(row.id));
      const path = z.string().parse(row.source_path);
      if (library.mediaType !== "book" || !before || before === row.content || visited.has(path)) continue;
      if (!itemRow(row).isMissing)
        errors.push({ path, message: "Changed while it was scanned; scan again to update it" });
    }
    const report = scanReportSchema.parse({
      id: scanId,
      status: "complete",
      scanned: seen.size,
      errors,
    });
    transaction((db) => {
      unchanged();
      // Probe errors preserve previous records; unavailable roots abort before this transaction.
      for (const row of db
        .prepare("SELECT id, source_path, content FROM catalog_items WHERE library_id = ?")
        .all(id)) {
        const item = itemRow(row);
        if (snapshots.get(item.id) !== row.content) continue;
        if (!seen.has(item.id) && item.mediaType === "podcast" && !item.media.episodes?.length) continue;
        const path = z.string().parse(row.source_path);
        if (kept.some((root) => within(root, path))) continue;
        if (!seen.has(item.id) && !errors.some((error) => error.path === path))
          db.prepare("UPDATE catalog_items SET content = ? WHERE id = ?").run(
            JSON.stringify({ ...item, isMissing: true }),
            item.id,
          );
      }
      db.prepare("UPDATE scan_runs SET status = 'complete', completed_at = ?, report = ? WHERE id = ?").run(
        Date.now(),
        JSON.stringify(report),
        scanId,
      );
    });
    catalogChanged();
    return report;
  } catch (error) {
    const report = scanReportSchema.parse({
      id: scanId,
      status: "failed",
      scanned: 0,
      errors: [
        ...errors,
        {
          path: library.name,
          message: error instanceof DomainError ? error.message : "The scan could not complete",
        },
      ],
    });
    database()
      .prepare("UPDATE scan_runs SET status = 'failed', completed_at = ?, report = ? WHERE id = ?")
      .run(Date.now(), JSON.stringify(report), scanId);
    return report;
  }
}
export function scanHistory(actor: Account, id: string) {
  requireAdministrator(actor);
  findLibrary(id);
  return database()
    .prepare(
      "SELECT id, status, report FROM scan_runs WHERE library_id = ? ORDER BY started_at DESC LIMIT 20",
    )
    .all(id)
    .map((row) =>
      row.report
        ? scanReportSchema.parse(JSON.parse(z.string().parse(row.report)))
        : { id: row.id, status: row.status, scanned: 0, errors: [] },
    );
}

export function filterData(items: LibraryItem[]) {
  const named = (values: { id: string; name: string }[]) => [
    ...new Map(values.map((value) => [value.id, value])).values(),
  ];
  return {
    authors: named(items.flatMap((item) => item.media.metadata.authors ?? [])),
    series: named(items.flatMap((item) => item.media.metadata.series ?? [])),
    genres: [...new Set(items.flatMap((item) => item.media.metadata.genres))],
    publishers: [
      ...new Set(
        items.flatMap((item) => (item.media.metadata.publisher ? [item.media.metadata.publisher] : [])),
      ),
    ],
    tags: [...new Set(items.flatMap((item) => item.media.tags))],
    narrators: [...new Set(items.flatMap((item) => item.media.metadata.narrators ?? []))],
    languages: [
      ...new Set(
        items.flatMap((item) => (item.media.metadata.language ? [item.media.metadata.language] : [])),
      ),
    ],
  };
}
