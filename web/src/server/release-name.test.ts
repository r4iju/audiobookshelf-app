import { describe, expect, it } from "vitest";
import { releaseDetails } from "./release-name";

describe("releaseDetails", () => {
  it("recovers a book whose author is a download site", () => {
    expect(
      releaseDetails("[Pocket Gardens] Nora Whitfield - A Small Balcony Garden (1991, Pinewood Press)", [
        "libgen.lc",
      ]),
    ).toEqual({
      title: "A Small Balcony Garden",
      authors: ["Nora Whitfield"],
      series: "Pocket Gardens",
      publishedYear: "1991",
      publisher: "Pinewood Press",
    });
    expect(
      releaseDetails(
        "[Plain & Simple (Lantern Books)] Ada Moreno, Tom Birch - Supper_ Outdoors (Illustrated) (2013, Lantern, Ltd)",
        ["libgen.li"],
      ),
    ).toMatchObject({
      title: "Supper: Outdoors (Illustrated)",
      authors: ["Ada Moreno", "Tom Birch"],
      series: "Plain & Simple (Lantern Books)",
      publisher: "Lantern, Ltd",
    });
  });
  it("drops a trailing DOI", () => {
    expect(
      releaseDetails("Paul R. Stone - Applied Geometry (2022, Northfield) [10.1234_978-0-000-00000-2]", [
        "libgen.li",
      ]),
    ).toMatchObject({ title: "Applied Geometry", publishedYear: "2022", publisher: "Northfield" });
  });
  it("reads a surname-first author as one person", () => {
    expect(releaseDetails("Whitfield, Nora - Gardening", ["Z-Library"])?.authors).toEqual(["Nora Whitfield"]);
  });
  it("leaves a book with a real author alone", () => {
    expect(releaseDetails("[Draft] Ann Lee - Notes (2001)", ["Ann Lee"])).toBeNull();
    expect(releaseDetails("Untitled", [])).toBeNull();
  });
  it("keeps a title that names no author", () => {
    expect(releaseDetails("Field Notes", ["libgen.rs"])).toMatchObject({ title: "Field Notes", authors: [] });
    expect(releaseDetails("Harbours (1666–1800)", ["libgen.rs"])).toMatchObject({
      title: "Harbours (1666–1800)",
      publishedYear: undefined,
    });
    expect(releaseDetails("[sic] A Memoir", ["libgen.rs"])).toMatchObject({
      title: "[sic] A Memoir",
      series: undefined,
    });
  });
});
