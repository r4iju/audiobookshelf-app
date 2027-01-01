import { describe, expect, it } from "vitest";
import { parseOpf } from "./opf";

const opf = (metadata: string, manifest = "") =>
  `<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">${metadata}</metadata><manifest>${manifest}</manifest></package>`;

describe("parseOpf", () => {
  it("reads a Calibre metadata.opf", () => {
    const { details } = parseOpf(
      opf(`<dc:title>Salt &amp; Iron</dc:title>
        <dc:creator opf:file-as="Hale, Mara" opf:role="aut">Mara Hale</dc:creator>
        <dc:creator opf:role="aut">Jon Reed</dc:creator>
        <dc:contributor opf:role="bkp">calibre (7.0)</dc:contributor>
        <dc:date>2014-05-01T00:00:00+00:00</dc:date>
        <dc:description>&lt;p&gt;A voyage.&lt;/p&gt;</dc:description>
        <dc:publisher>Harbour</dc:publisher><dc:language>eng</dc:language>
        <dc:subject>Sea</dc:subject><dc:subject>History</dc:subject>
        <meta name="calibre:series" content="Tides"/><meta name="calibre:series_index" content="2.0"/>`),
    );
    expect(details).toEqual({
      title: "Salt & Iron",
      subtitle: undefined,
      authors: ["Mara Hale", "Jon Reed"],
      narrators: undefined,
      publishedYear: "2014",
      description: "<p>A voyage.</p>",
      publisher: "Harbour",
      language: "eng",
      genres: ["Sea", "History"],
      series: [{ name: "Tides", sequence: "2" }],
    });
  });

  it("reads EPUB 3 refinements and the cover", () => {
    const { details, coverHref } = parseOpf(
      opf(
        `<dc:title id="t2">A Subtitle</dc:title><meta refines="#t2" property="title-type">subtitle</meta>
        <dc:title id="t1">Main</dc:title><meta refines="#t1" property="title-type">main</meta>
        <dc:creator id="a">Ada</dc:creator><meta refines="#a" property="role">aut</meta>
        <dc:creator id="b">Ilse</dc:creator><meta refines="#b" property="role">ill</meta>
        <meta property="belongs-to-collection" id="c">Set</meta>
        <meta refines="#c" property="collection-type">series</meta>
        <meta refines="#c" property="group-position">1.5</meta>`,
        `<item id="x" href="img/c.jpg" properties="cover-image"/>`,
      ),
    );
    expect(details).toMatchObject({
      title: "Main",
      subtitle: "A Subtitle",
      authors: ["Ada"],
      series: [{ name: "Set", sequence: "1.5" }],
    });
    expect(coverHref).toBe("img/c.jpg");
  });

  it("leaves out Calibre's placeholder for an unknown date", () => {
    expect(
      parseOpf(opf("<dc:date>0101-01-01T00:00:00+00:00</dc:date>")).details.publishedYear,
    ).toBeUndefined();
  });

  it("refuses entity declarations", () => {
    expect(() => parseOpf(`<!DOCTYPE p [<!ENTITY a "b">]>${opf("")}`)).toThrow();
  });
});
