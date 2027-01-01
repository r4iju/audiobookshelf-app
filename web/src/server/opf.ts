import { XMLParser } from "fast-xml-parser";

export type BookDetails = {
  title?: string;
  subtitle?: string;
  description?: string;
  authors?: string[];
  narrators?: string[];
  genres?: string[];
  series?: { name: string; sequence: string | null }[];
  publishedYear?: string;
  publisher?: string;
  language?: string;
};
type Node = Record<string, unknown>;

export const node = (value: unknown): Node => (value && typeof value === "object" ? (value as Node) : {});
export const list = (value: unknown): unknown[] =>
  value == null ? [] : Array.isArray(value) ? value : [value];
const text = (value: unknown): string =>
  typeof value === "string" ? value.trim() : value == null ? "" : text(node(value)["#text"]);

export function parseXml(xml: string): Node {
  if (/<!ENTITY/i.test(xml)) throw new Error("Unsupported XML entity declaration");
  return node(
    new XMLParser({
      ignoreAttributes: false,
      parseTagValue: false,
      parseAttributeValue: false,
      removeNSPrefix: true,
    }).parse(xml),
  );
}

/** Book details from an OPF package document: a Calibre `metadata.opf`, or the one inside an EPUB. */
export function parseOpf(xml: string): { details: BookDetails; coverHref: string | null } {
  const root = node(parseXml(xml).package);
  const metadata = node(list(root.metadata)[0]);
  // OPF 1 documents wrap the Dublin Core elements once more.
  const dublin = { ...metadata, ...node(metadata["dc-metadata"]) };
  const metas = [...list(metadata.meta), ...list(node(metadata["x-metadata"]).meta)].map(node);
  const named = (name: string) => text(metas.find((meta) => meta["@_name"] === name)?.["@_content"]);
  const refinement = (element: Node, property: string) =>
    element["@_id"]
      ? text(
          metas.find(
            (meta) => meta["@_refines"] === `#${element["@_id"]}` && meta["@_property"] === property,
          ),
        )
      : "";
  const all = (name: string) => list(dublin[name]).filter((value) => text(value));
  const first = (name: string) => text(all(name)[0]) || undefined;

  const titles = all("title");
  const titled = (type: string) => titles.find((title) => refinement(node(title), "title-type") === type);
  const people = (role: string) => {
    const names = [...all("creator"), ...all("contributor")]
      .filter((person) => (text(node(person)["@_role"]) || refinement(node(person), "role")) === role)
      .map(text);
    return [...new Set(names)];
  };
  const unspecified = all("creator")
    .filter((person) => !node(person)["@_role"] && !refinement(node(person), "role"))
    .map(text);
  const authors = [...new Set([...people("aut"), ...unspecified])];
  const narrators = people("nrt");
  const genres = [...new Set(all("subject").map(text))];

  const dates = all("date");
  const published = text(dates.find((date) => node(date)["@_event"] === "publication") ?? dates[0]);
  // Calibre writes the year 101 when it does not know the date.
  const year = /^[12]\d{3}(?!\d)/.exec(published)?.[0];

  const collection = metas.find(
    (meta) =>
      meta["@_property"] === "belongs-to-collection" &&
      ["", "series"].includes(refinement(meta, "collection-type")),
  );
  const seriesName = named("calibre:series") || text(collection);
  const position = named("calibre:series")
    ? named("calibre:series_index")
    : collection
      ? refinement(collection, "group-position")
      : "";

  const manifest = list(node(root.manifest).item).map(node);
  const coverId = named("cover");
  const cover =
    manifest.find((item) => text(item["@_properties"]).split(/\s+/).includes("cover-image")) ??
    (coverId ? manifest.find((item) => item["@_id"] === coverId) : undefined);

  const details: BookDetails = {
    title: text(titled("main") ?? titles.find((title) => title !== titled("subtitle"))) || undefined,
    subtitle: text(titled("subtitle")) || undefined,
    description: first("description"),
    authors: authors.length ? authors : undefined,
    narrators: narrators.length ? narrators : undefined,
    genres: genres.length ? genres : undefined,
    series: seriesName
      ? [{ name: seriesName, sequence: position ? position.replace(/\.0+$/, "") : null }]
      : undefined,
    publishedYear: year,
    publisher: first("publisher"),
    language: first("language"),
  };
  return { details, coverHref: text(cover?.["@_href"]) || null };
}
