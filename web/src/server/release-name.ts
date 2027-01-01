/** Download sites that end up in the author field when a tool reads "Author - Title - site.ext". */
const site =
  /^(?:www\.)?(?:libgen|library genesis|z-?lib(?:rary)?|b-ok|anna[’'_]?s[ -]?archive)(?:\.[a-z.]{2,8})?$/i;
/** A DOI or ISBN in brackets names the file, not the book. */
const identifier = /^(?:10\.\d{4,}.*|(?:isbn[ :_-]*)?(?:97[89][ -]?)?(?:\d[ -]?){9}[\dx])$/i;
const year = /^(?:1[5-9]|20)\d{2}$/;

type Release = {
  title: string;
  authors: string[];
  series?: string;
  publishedYear?: string;
  publisher?: string;
};

function people(value: string) {
  const names = value
    .split(/\s*[,;&]\s*|\s+and\s+/i)
    .map((name) => name.trim())
    .filter(Boolean);
  // "Whitfield, Nora" is one person written surname first, not two authors.
  const [surname, given] = names;
  return names.length === 2 && value.includes(",") && surname && given && !/\s/.test(surname)
    ? [`${given} ${surname}`]
    : names;
}

/**
 * Recovers the book from "[Series] Author - Title (Year, Publisher)" when its only author is a
 * download site. Returns null for every other book, whose own details are left alone.
 */
export function releaseDetails(title: string, authors: string[]): Release | null {
  if (!authors.length || !authors.every((author) => site.test(author.trim()))) return null;
  let rest = title.trim();
  const series = /^\[([^\]]+)\]\s*/.exec(rest);
  if (series) rest = rest.slice(series[0].length);
  let publishedYear: string | undefined;
  let publisher: string | undefined;
  for (;;) {
    const last = /\s*(?:\(([^()]*)\)|\[([^[\]]*)\])$/.exec(rest);
    const note = last?.[1] ?? last?.[2];
    if (!last?.index || !note) break;
    if (identifier.test(note.trim())) {
      rest = rest.slice(0, last.index);
      continue;
    }
    const parts = note.split(",").map((part) => part.trim());
    const found = parts.find((part) => year.test(part));
    if (!found) break;
    publishedYear ??= found;
    publisher ??= parts.filter((part) => part && !year.test(part)).join(", ") || undefined;
    rest = rest.slice(0, last.index);
  }
  const split = rest.indexOf(" - ");
  const named = split > 0 ? rest.slice(split + 3).trim() : "";
  // Without an author after it, a bracketed opening belongs to the title.
  if (!named && series) rest = series[0] + rest;
  return {
    title: (named || rest).replace(/_ /g, ": ").trim() || title,
    authors: named ? people(rest.slice(0, split)) : [],
    series: named ? series?.[1]?.trim() : undefined,
    publishedYear,
    publisher,
  };
}
