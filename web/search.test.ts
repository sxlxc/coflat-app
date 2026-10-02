import { describe, expect, test } from "bun:test";
import { EditorState } from "@codemirror/state";
import { findMatches, searchRow, type SearchOptions } from "./search";

const options: SearchOptions = { query: "alpha", caseSensitive: false, wholeWord: false };

describe("document search", () => {
  const state = EditorState.create({ doc: "中文 😀 Alpha alpha alphabet \\alpha\nalpha" });

  test("matches source in document order with UTF-16 positions", () => {
    expect(findMatches(state, options)).toEqual([
      { from: 6, to: 11 }, { from: 12, to: 17 }, { from: 18, to: 23 },
      { from: 28, to: 33 }, { from: 34, to: 39 },
    ]);
    expect(findMatches(state, { ...options, query: "😀" })).toEqual([{ from: 3, to: 5 }]);
  });

  test("case and whole-word options use CodeMirror's matching rules", () => {
    expect(findMatches(state, { ...options, query: "Alpha", caseSensitive: true })).toEqual([{ from: 6, to: 11 }]);
    expect(findMatches(state, { ...options, wholeWord: true }).map((match) => match.from)).toEqual([6, 12, 28, 34]);
    expect(findMatches(state, { ...options, wholeWord: true, caseSensitive: true }).map((match) => match.from)).toEqual([12, 28, 34]);
  });

  test("queries are literal, including math commands and regexp punctuation", () => {
    expect(findMatches(state, { ...options, query: "\\alpha" })).toEqual([{ from: 27, to: 33 }]);
    const source = EditorState.create({ doc: "\\n\n.* [a]" });
    expect(findMatches(source, { ...options, query: "\\n" })).toEqual([{ from: 0, to: 2 }]);
    expect(findMatches(source, { ...options, query: ".*" })).toEqual([{ from: 3, to: 5 }]);
    expect(findMatches(source, { ...options, query: "" })).toEqual([]);
    expect(findMatches(source, options)).toEqual([]);
  });

  test("snippets highlight source and use one-based line numbers", () => {
    const match = findMatches(state, options).at(-1)!;
    const row = searchRow(state, match, 4);
    expect(row).toEqual({ index: 4, from: 34, to: 39, line: 2, snippet: "alpha", highlightFrom: 0, highlightTo: 5 });
    const first = searchRow(state, { from: 3, to: 5 }, 0);
    expect(first.snippet.slice(first.highlightFrom, first.highlightTo)).toBe("😀");
  });

  test("bounded snippets never split emoji, even around truncation boundaries", () => {
    for (let padding = 0; padding < 4; padding++) {
      const source = EditorState.create({ doc: "x".repeat(padding) + "😀".repeat(150) + "TARGET" + "😀".repeat(150) });
      const [match] = findMatches(source, { ...options, query: "TARGET" });
      const row = searchRow(source, match, 0);
      expect(new TextDecoder().decode(new TextEncoder().encode(row.snippet))).toBe(row.snippet);
      expect(row.snippet.length).toBeLessThanOrEqual(163);
      expect(row.snippet.slice(row.highlightFrom, row.highlightTo)).toBe("TARGET");
    }
  });

  test("rescanning reflects edits and retains every match in large documents", () => {
    const before = EditorState.create({ doc: "alpha\n".repeat(1200) });
    expect(findMatches(before, options)).toHaveLength(1200);
    const after = before.update({ changes: { from: 0, to: 5, insert: "beta" } }).state;
    const matches = findMatches(after, options);
    expect(matches).toHaveLength(1199);
    expect(searchRow(after, matches[200], 200).line).toBe(202);
  });
});
