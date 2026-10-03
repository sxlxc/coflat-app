import { SearchQuery } from "@codemirror/search";
import { EditorSelection, type EditorState, Prec, StateEffect } from "@codemirror/state";
import { Decoration, type DecorationSet, EditorView, keymap, ViewPlugin, type ViewUpdate } from "@codemirror/view";

export interface SearchOptions {
  readonly query: string;
  readonly caseSensitive: boolean;
  readonly wholeWord: boolean;
}

export interface SearchRequest extends SearchOptions {
  readonly generation: number;
  readonly selectMatch?: boolean;
}

export interface SearchState {
  readonly generation: number;
  readonly version: number;
  readonly total: number;
  readonly activeIndex: number;
  readonly pending: boolean;
}

interface Match { readonly from: number; readonly to: number }
export interface SearchRow extends Match {
  readonly index: number;
  readonly line: number;
  readonly snippet: string;
  readonly highlightFrom: number;
  readonly highlightTo: number;
}

export function findMatches(state: EditorState, options: SearchOptions): readonly Match[] {
  if (!options.query) return [];
  const cursor = new SearchQuery({ search: options.query, caseSensitive: options.caseSensitive,
    wholeWord: options.wholeWord, literal: true }).getCursor(state);
  const matches: Match[] = [];
  for (let next = cursor.next(); !next.done; next = cursor.next()) {
    matches.push({ from: next.value.from, to: next.value.to });
  }
  return matches;
}

export function searchRow(state: EditorState, match: Match, index: number): SearchRow {
  const line = state.doc.lineAt(match.from);
  let from = Math.max(line.from, match.from - 24);
  const lineEnd = state.doc.lineAt(match.to).to;
  let to = Math.min(lineEnd, from + 160);
  // NSString and CodeMirror both use UTF-16; never cut a surrogate pair.
  const lowSurrogate = (pos: number): boolean => {
    const code = state.doc.sliceString(pos, pos + 1).charCodeAt(0);
    return code >= 0xdc00 && code <= 0xdfff;
  };
  if (from > 0 && lowSurrogate(from)) from--;
  if (to < state.doc.length && lowSurrogate(to)) to--;
  const prefix = from > line.from ? "…" : "";
  const text = state.doc.sliceString(from, to).replace(/[\n\r\t]/g, " ");
  return { ...match, index, line: line.number,
    snippet: prefix + text + (to < lineEnd ? "…" : ""),
    highlightFrom: prefix.length + match.from - from,
    highlightTo: prefix.length + Math.min(match.to, to) - from };
}

const refreshSearch = StateEffect.define<null>();
const matchMark = Decoration.mark({ class: "app-search-match" });
const activeMark = Decoration.mark({ class: "app-search-match app-search-match-active" });

/** Host chrome drives search; matching and source positions stay in the editor. */
export class DocumentSearch {
  private view: EditorView | null = null;
  private request: SearchRequest = { generation: 0, query: "", caseSensitive: false, wholeWord: false };
  private matches: readonly Match[] = [];
  private version = 0;
  private pending = false;
  private timer: ReturnType<typeof setTimeout> | undefined;
  private selectFirst = false;

  constructor(private readonly publish: (state: SearchState) => void, private readonly requestFind: () => void) {}

  readonly extension = [
    Prec.highest(keymap.of([
      { key: "Mod-f", run: () => { this.requestFind(); return true; } },
      { key: "Mod-g", run: () => this.navigate(1), shift: () => this.navigate(-1) },
      { key: "F3", run: () => this.navigate(1), shift: () => this.navigate(-1) },
    ])),
    ViewPlugin.define((view) => {
      this.view = view;
      const search = this;
      return {
        decorations: Decoration.none,
        update(update: ViewUpdate) {
          if (update.docChanged && search.request.query) search.invalidate(false);
          if (update.docChanged || update.selectionSet || update.viewportChanged ||
              update.transactions.some((tr) => tr.effects.some((effect) => effect.is(refreshSearch)))) {
            this.decorations = search.decorations();
          }
          if (update.selectionSet && !update.docChanged && search.request.query) search.publish(search.state());
        },
        destroy() { clearTimeout(search.timer); search.view = null; },
      };
    }, { decorations: (plugin) => plugin.decorations }),
  ];

  state(): SearchState {
    const selection = this.view?.state.selection.main;
    const index = selection ? this.lowerBound(selection.from) : -1;
    const match = this.matches[index];
    return { generation: this.request.generation, version: this.version, total: this.matches.length,
      activeIndex: selection && match?.from === selection.from && match.to === selection.to ? index : -1,
      pending: this.pending };
  }

  setQuery(request: SearchRequest): void {
    if (!this.view || request.generation < this.request.generation) return;
    this.request = request;
    if (request.query) this.view.dom.dataset.appSearch = "true";
    else delete this.view.dom.dataset.appSearch;
    this.invalidate(request.selectMatch ?? true);
    this.view.dispatch({ effects: refreshSearch.of(null) });
  }

  private invalidate(selectFirst: boolean): void {
    clearTimeout(this.timer);
    this.version++;
    this.matches = [];
    this.pending = this.request.query.length > 0;
    this.selectFirst = selectFirst;
    this.publish(this.state());
    if (this.pending) this.timer = setTimeout(() => this.compute(), 120);
  }

  private compute(): void {
    clearTimeout(this.timer);
    if (!this.view) return;
    this.matches = findMatches(this.view.state, this.request);
    this.pending = false;
    const selectFirst = this.selectFirst;
    this.selectFirst = false;
    if (selectFirst && this.matches.length) this.select(0, this.request.generation, this.version);
    else this.view.dispatch({ effects: refreshSearch.of(null) });
    this.publish(this.state());
  }

  page(generation: number, version: number, offset: number): { state: SearchState; rows: readonly SearchRow[] } | null {
    if (!this.view || this.pending || generation !== this.request.generation || version !== this.version) return null;
    const start = Math.max(0, Math.floor(offset));
    const state = this.view.state;
    return { state: this.state(), rows: this.matches.slice(start, start + 200)
      .map((match, index) => searchRow(state, match, start + index)) };
  }

  select(index: number, generation: number, version: number): boolean {
    const match = this.matches[index];
    if (!this.view || this.pending || generation !== this.request.generation || version !== this.version || !match) {
      this.publish(this.state());
      return false;
    }
    const selection = EditorSelection.range(match.from, match.to);
    this.view.dispatch({ selection: EditorSelection.create([selection]),
      effects: [refreshSearch.of(null), EditorView.scrollIntoView(selection, { y: "center" })],
      userEvent: "select.search" });
    return true;
  }

  navigate(direction: 1 | -1, generation = this.request.generation): boolean {
    if (generation !== this.request.generation) return false;
    if (!this.request.query) { this.requestFind(); return true; }
    if (this.pending) { this.selectFirst = false; this.compute(); }
    if (!this.view || !this.matches.length) return true;
    const active = this.state().activeIndex;
    const start = this.lowerBound(this.view.state.selection.main.from);
    const index = active >= 0 ? active + direction : direction === 1 ? start : start - 1;
    return this.select((index + this.matches.length) % this.matches.length, this.request.generation, this.version);
  }

  private lowerBound(position: number): number {
    let low = 0, high = this.matches.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (this.matches[middle].from < position) low = middle + 1;
      else high = middle;
    }
    return low;
  }

  private decorations(): DecorationSet {
    if (!this.view) return Decoration.none;
    const active = this.state().activeIndex;
    const ranges: ReturnType<typeof matchMark.range>[] = [];
    for (const visible of this.view.visibleRanges) {
      for (let index = Math.max(0, this.lowerBound(visible.from) - 1); index < this.matches.length; index++) {
        const match = this.matches[index];
        if (match.from >= visible.to) break;
        const from = Math.max(match.from, visible.from), to = Math.min(match.to, visible.to);
        if (from < to) ranges.push((index === active ? activeMark : matchMark).range(from, to));
      }
    }
    return Decoration.set(ranges, true);
  }
}
