import "server-only";
import { z } from "zod";
import { type Account, DomainError } from "./accounts";
import { itemFor } from "./catalog";
import { database, transaction } from "./data";

/** The names of its edits that went into a version, the latest last. */
const versionsSchema = z.array(z.uuid()).min(1).max(100);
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
  note: z.string().max(40_000).default(""),
  color: z.enum(["yellow", "green", "blue", "pink", "purple", "underline"]).default("yellow"),
  createdAt: z.number().finite().min(0),
  versions: versionsSchema,
});
const removalSchema = z.object({
  id: z.uuid(),
  deleted: z.literal(true),
  versions: versionsSchema,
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
    removed: rows
      .filter((row) => row.deleted)
      .map((row) => ({
        id: z.string().parse(row.id),
        versions: versionsSchema.parse(JSON.parse(z.string().parse(row.content)).versions),
      })),
  };
}

/**
 * Takes each change whose device had seen the latest version here. The answer shows a device what there is instead of
 * the others, so that the device can work its own change into that and send it again.
 */
export function syncAnnotations(
  actor: Account,
  itemId: string,
  changes: z.infer<typeof annotationChanges>["changes"],
) {
  const changed = transaction((db) => {
    itemFor(actor, itemId);
    const find = db.prepare(
      "SELECT deleted,content FROM ebook_annotations WHERE user_id=? AND item_id=? AND id=?",
    );
    const save = db.prepare(
      "INSERT INTO ebook_annotations VALUES(?,?,?,?,?) ON CONFLICT(user_id,item_id,id) DO UPDATE SET deleted=excluded.deleted,content=excluded.content",
    );
    let changed = false;
    for (const change of changes) {
      const row = find.get(actor.id, itemId, change.id);
      if (row) {
        const { versions } = JSON.parse(z.string().parse(row.content));
        if (row.deleted || !change.versions.includes(versions.at(-1))) continue;
        if (versions.includes(change.versions.at(-1))) continue;
      }
      // A removal is kept even of one this server never had: a device that still has it must not bring it back.
      const removed = "deleted" in change;
      const content = removed ? { versions: change.versions } : change;
      save.run(actor.id, itemId, change.id, Number(removed), JSON.stringify(content));
      changed = true;
    }
    const kept = db
      .prepare("SELECT count(*) AS count FROM ebook_annotations WHERE user_id=? AND item_id=? AND deleted=0")
      .get(actor.id, itemId);
    if (changed && Number(kept?.count) > MOST_PER_ITEM)
      throw new DomainError(400, "Annotation limit exceeded");
    return changed;
  });
  if (changed) globalThis.leafwakeRealtimeChanged?.({ annotations: { userId: actor.id, itemId } });
  return annotationsFor(actor, itemId);
}
