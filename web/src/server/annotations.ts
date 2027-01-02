import "server-only";
import { z } from "zod";
import { type Account, DomainError } from "./accounts";
import { itemFor } from "./catalog";
import { database, transaction } from "./data";

/** A reader's highlight, with or without a note, or a bookmarked page of an ebook. */
const annotationSchema = z.object({
  id: z.uuid(),
  kind: z.enum(["highlight", "bookmark"]),
  format: z.enum(["epub", "mobi", "azw3", "pdf", "cbz", "cbr"]),
  /** The supplementary file it belongs to, or empty for the item's own ebook. */
  file: z.string().max(256).default(""),
  /** An EPUB CFI, or a page number followed by `:start-end` character offsets for a passage of a PDF. */
  location: z.string().min(1).max(8192),
  fraction: z.number().min(0).max(1),
  chapter: z.string().max(1024).default(""),
  text: z.string().max(8192).default(""),
  note: z.string().max(20_000).default(""),
  color: z.enum(["yellow", "green", "blue", "pink", "purple", "underline"]).default("yellow"),
  createdAt: z.number().finite().min(0),
  updatedAt: z.number().finite().min(0),
});
const removalSchema = z.object({
  id: z.uuid(),
  deleted: z.literal(true),
  updatedAt: z.number().finite().min(0),
});
export const annotationChanges = z.object({
  changes: z.array(z.union([removalSchema, annotationSchema])).max(200),
});
export const MAX_ANNOTATION_BODY = 1024 * 1024;
const MOST_PER_ITEM = 5000;

export function annotationsFor(actor: Account, itemId: string) {
  itemFor(actor, itemId);
  const rows = database()
    .prepare("SELECT id,deleted,content FROM ebook_annotations WHERE user_id=? AND item_id=?")
    .all(actor.id, itemId);
  return {
    annotations: rows
      .filter((row) => !row.deleted)
      .map((row) => annotationSchema.parse(JSON.parse(z.string().parse(row.content)))),
    /** Lets a device tell one that was removed from one this server lost to an older backup. */
    removed: rows.filter((row) => row.deleted).map((row) => z.string().parse(row.id)),
  };
}

/** Keeps the newest version of each change, so devices that were offline can send theirs in any order. */
export function syncAnnotations(actor: Account, itemId: string, changes: z.infer<typeof annotationChanges>) {
  const changed = transaction((db) => {
    itemFor(actor, itemId);
    const find = db.prepare(
      "SELECT updated_at FROM ebook_annotations WHERE user_id=? AND item_id=? AND id=?",
    );
    const save = db.prepare(
      "INSERT INTO ebook_annotations VALUES(?,?,?,?,?,?) ON CONFLICT(user_id,item_id,id) DO UPDATE SET updated_at=excluded.updated_at,deleted=excluded.deleted,content=excluded.content",
    );
    let saved = 0;
    for (const change of changes.changes) {
      const existing = find.get(actor.id, itemId, change.id);
      // A device whose clock runs ahead must not outrank every later edit.
      const updatedAt = Math.min(change.updatedAt, Date.now());
      if (existing ? Number(existing.updated_at) >= updatedAt : "deleted" in change) continue;
      const removed = "deleted" in change;
      save.run(
        actor.id,
        itemId,
        change.id,
        updatedAt,
        Number(removed),
        removed ? "{}" : JSON.stringify({ ...change, updatedAt }),
      );
      saved++;
    }
    const kept = db
      .prepare("SELECT count(*) AS count FROM ebook_annotations WHERE user_id=? AND item_id=? AND deleted=0")
      .get(actor.id, itemId);
    if (saved && Number(kept?.count) > MOST_PER_ITEM) throw new DomainError(400, "Annotation limit exceeded");
    return saved > 0;
  });
  if (changed) globalThis.leafwakeRealtimeChanged?.({ annotations: { userId: actor.id, itemId } });
  return annotationsFor(actor, itemId);
}
