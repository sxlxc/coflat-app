import { mountEditor, type MountedEditor, type EditorHeading } from "@chaoxu/coflat";
import { redo, redoDepth, undo, undoDepth } from "@codemirror/commands";
import { EditorView, ViewPlugin } from "@codemirror/view";
import type { ChangeSet } from "@codemirror/state";
import "@chaoxu/coflat/style.css";
import "./style.css";
import { Bridge, type NativeMessage, type TextEdit } from "./bridge";
import { DocumentSearch, type SearchRequest } from "./search";

interface InitialDocument {
  readonly source: string;
  readonly session: string;
  readonly position: number;
  readonly selection?: { from: number; to: number };
  readonly dark: boolean;
  readonly topInset: number;
  readonly diagnostics?: boolean;
}

declare global {
  interface Window {
    webkit: { messageHandlers: { coflat: { postMessage(message: NativeMessage): Promise<unknown> } } };
    coflat: {
      initialize(document: InitialDocument): void;
      snapshot(hold?: boolean): Promise<{ session: string; revision: number; source: string; position: number }>;
      barrier(hold?: boolean): Promise<{ session: string; revision: number; position: number; selection: { from: number; to: number } }>;
      release(): void;
      command(command: string): boolean;
      setSearch(request: SearchRequest): void;
      searchPage(generation: number, version: number, offset: number): ReturnType<DocumentSearch["page"]>;
      selectSearch(index: number, generation: number, version: number): boolean;
      navigateSearch(direction: 1 | -1, generation: number): boolean;
      jumpToSection(from: number, revision: number, session: string): boolean;
      appearance(dark: boolean): void;
      setTopInset(inset: number): void;
      notice(message: string, category?: string): void;
      inspect(): Record<string, unknown>;
      insert(text: string, position?: number): void;
      measure(position: number): Promise<Record<string, unknown>>;
    };
  }
}

const parent = document.querySelector<HTMLElement>("#editor");
const notice = document.querySelector<HTMLElement>("#notice");
if (!parent || !notice) throw new Error("Missing editor shell");
const root = parent;
const notification = notice;
let editor: MountedEditor | null = null;
let view: EditorView | null = null;
let search: DocumentSearch | null = null;
let bridge: Bridge | null = null;
let statusTimer: ReturnType<typeof setTimeout> | undefined;
let bibliographyStatus: unknown = null;
const bridgeTimings: number[] = [];
let diagnostics = false;
let topInset = 0;
let contentTopPadding = 0;
let sentOutline: readonly EditorHeading[] | undefined;
const post = (message: NativeMessage): Promise<unknown> => window.webkit.messageHandlers.coflat.postMessage(message);

const notices = new Map<string, string>();
function showNotice(message: string, category = "general"): void {
  if (message) notices.set(category, message);
  else notices.delete(category);
  notification.replaceChildren();
  for (const [key, text] of notices) {
    const row = document.createElement("div");
    row.className = "notice-row";
    const label = document.createElement("span");
    label.textContent = text;
    row.append(label);
    // Synchronization and conflict warnings remain visible until resolved.
    if (!["synchronization", "conflict", "recovery"].includes(key)) {
      const dismiss = document.createElement("button");
      dismiss.type = "button";
      dismiss.textContent = "×";
      dismiss.setAttribute("aria-label", "Dismiss notification");
      dismiss.addEventListener("click", () => showNotice("", key));
      row.append(dismiss);
    }
    notification.append(row);
  }
  notification.hidden = notices.size === 0;
}

function appearance(dark: boolean): void {
  document.documentElement.dataset.theme = dark ? "dark" : "light";
  document.documentElement.style.colorScheme = dark ? "dark" : "light";
}

function setTopInset(inset: number): void {
  topInset = Math.max(0, inset);
  root.style.setProperty("--toolbar-inset", `${topInset}px`);
  notification.style.top = `${topInset + 10}px`;
  if (view) {
    view.contentDOM.style.paddingTop = `${contentTopPadding + topInset}px`;
    view.requestMeasure();
  }
}

function status(): void {
  clearTimeout(statusTimer);
  statusTimer = setTimeout(() => {
    if (!view || !bridge || !editor) return;
    const current = bridge;
    const head = view.state.selection.main.head;
    const outline = editor.getOutline();
    const changed = outline !== sentOutline;
    sentOutline = outline;
    void post({
      type: "status", session: bridge.session, position: head,
      line: view.state.doc.lineAt(head).number,
      canUndo: undoDepth(view.state) > 0, canRedo: redoDepth(view.state) > 0,
      revision: bridge.revision,
      ...(changed ? { outline: outline.filter((heading) => heading.level <= 2) } : {}),
    }).catch((error: unknown) => { if (bridge === current) showNotice(String(error)); });
  }, 120);
}

function initialize(initial: InitialDocument): void {
  root.inert = false;
  clearTimeout(statusTimer);
  sentOutline = undefined;
  editor?.unmount();
  appearance(initial.dark);
  notices.clear();
  showNotice("");
  bibliographyStatus = null;
  diagnostics = initial.diagnostics === true;
  bridgeTimings.length = 0;
  const current = new Bridge(initial.session, post);
  bridge = current;
  search = new DocumentSearch((state) => {
    void post({ type: "search", session: initial.session, ...state }).catch((error: unknown) => {
      if (bridge === current) showNotice(String(error), "search");
    });
  }, () => {
    void post({ type: "find", session: initial.session }).catch((error: unknown) => {
      if (bridge === current) showNotice(String(error), "search");
    });
  });
  const onChange = (changes: ChangeSet): void => {
    const start = initial.diagnostics ? performance.now() : 0;
    const edits: TextEdit[] = [];
    changes.iterChanges((from, to, _newFrom, _newTo, inserted) => {
      edits.push({ from, to, insert: inserted.toString() });
    });
    void current.change(edits).catch((error: unknown) => {
      if (bridge === current) showNotice(`Changes are held in the editor. Save to retry synchronization. ${String(error)}`, "synchronization");
    });
    status();
    if (initial.diagnostics) {
      bridgeTimings.push(performance.now() - start);
      if (bridgeTimings.length > 200) bridgeTimings.shift();
    }
  };
  const jumpMeasure = {};
  const extensions = [search.extension, EditorView.scrollMargins.of(() => ({ top: topInset })),
    // Explicit jumps use center; typing and arrow keys keep CM's nearest scrolling.
    EditorView.scrollHandler.of((mounted, range, options) => {
      if (options.y !== "center") return false;
      const state = mounted.state;
      // The handler runs during CM's write phase. Let CM reveal the target,
      // then measure its final geometry in a read phase before positioning it.
      mounted.requestMeasure({
        key: jumpMeasure,
        read(current) {
          if (current.state.doc !== state.doc || !current.state.selection.eq(state.selection)) return null;
          const caret = current.coordsAtPos(range.head, range.assoc || 1);
          if (!caret) return null;
          const scroll = current.scrollDOM;
          const top = scroll.getBoundingClientRect().top + topInset;
          return (caret.top + caret.bottom) / 2 - top - Math.max(0, scroll.clientHeight - topInset) * 0.625;
        },
        write(delta, current) { if (delta !== null) current.scrollDOM.scrollTop += delta; },
      });
      return false;
    }), ViewPlugin.define((mounted) => {
    view = mounted;
    return { destroy() { if (view === mounted) view = null; } };
  })];
  root.setAttribute("aria-label", "Markdown document");
  editor = mountEditor({
    parent: root,
    doc: initial.source,
    onDocumentChange: ({ changes }) => onChange(changes),
    onCursorContextChange: status,
    async readTextResource(path) {
      const result = await post({ type: "textResource", session: initial.session, path });
      if (typeof result !== "string") throw new Error("Invalid text resource response");
      return result;
    },
    async readImageResource(path) {
      const resource = await post({ type: "imageResource", session: initial.session, path });
      if (typeof resource !== "string") throw new Error("Invalid image resource response");
      const response = await fetch(resource);
      if (!response.ok) throw new Error(`Image could not be loaded (${response.status})`);
      return response.blob();
    },
    statusEvents: {
      onBibliographyStatusChange(value) {
        bibliographyStatus = value;
        void post({ type: "bibliography", session: initial.session, status: value }).catch(() => {});
      },
    },
    extensions,
  });
  contentTopPadding = view ? parseFloat(getComputedStyle((view as EditorView).contentDOM).paddingTop) || 0 : 0;
  setTopInset(initial.topInset);
  if (initial.selection && view) {
    const mounted = view as EditorView;
    const from = Math.min(initial.selection.from, mounted.state.doc.length);
    const to = Math.min(initial.selection.to, mounted.state.doc.length);
    mounted.dispatch({ selection: { anchor: from, head: to }, effects: EditorView.scrollIntoView(to, { y: "center" }) });
  } else if (initial.position > 0) editor.scrollToPosition(initial.position, { select: true, center: true });
  editor.focus();
  void post({ type: "initialized", session: initial.session }).catch((error: unknown) => showNotice(String(error)));
  status();
}

async function barrier(hold = false): Promise<{ session: string; revision: number; position: number; selection: { from: number; to: number } }> {
  if (!bridge || !editor || !view) throw new Error("Editor is still loading");
  const current = bridge;
  if (view.composing) {
    await new Promise<void>((resolve, reject) => {
      const timeout = setTimeout(() => { cleanup(); reject(new Error("Finish text composition before saving.")); }, 10000);
      const finished = (): void => { cleanup(); setTimeout(resolve, 0); };
      const cleanup = (): void => { clearTimeout(timeout); root.removeEventListener("compositionend", finished); };
      root.addEventListener("compositionend", finished, { once: true });
    });
  }
  if (hold) root.inert = true;
  for (;;) {
    const revision = current.revision;
    try {
      await current.flush();
    } catch {
      await current.resynchronize(editor.getDoc());
      showNotice("", "synchronization");
    }
    if (bridge !== current) throw new Error("Document was reloaded during save");
    if (revision === current.revision) break;
  }
  const selection = view.state.selection.main;
  return { session: current.session, revision: current.revision, position: selection.head,
    selection: { from: selection.from, to: selection.to } };
}

async function snapshot(hold = false): Promise<{ session: string; revision: number; source: string; position: number }> {
  const result = await barrier(hold);
  if (!editor) throw new Error("Editor is still loading");
  return { ...result, source: editor.getDoc() };
}

function command(name: string): boolean {
  if (!view) return false;
  switch (name) {
    case "undo": return undo(view);
    case "redo": return redo(view);
    case "find":
      if (bridge) void post({ type: "find", session: bridge.session });
      return true;
    case "findNext": return search?.navigate(1) ?? false;
    case "findPrevious": return search?.navigate(-1) ?? false;
    case "selectAll": {
      const focused = document.activeElement;
      if (focused instanceof HTMLInputElement || focused instanceof HTMLTextAreaElement) focused.select();
      else view.dispatch({ selection: { anchor: 0, head: view.state.doc.length } });
      return true;
    }
    case "focus": view.focus(); return true;
    default: return false;
  }
}

window.coflat = {
  initialize, snapshot, barrier, command, appearance, setTopInset, notice: showNotice,
  setSearch(request) { search?.setQuery(request); },
  searchPage(generation, version, offset) { return search?.page(generation, version, offset) ?? null; },
  selectSearch(index, generation, version) { return search?.select(index, generation, version) ?? false; },
  navigateSearch(direction, generation) { return search?.navigate(direction, generation) ?? false; },
  jumpToSection(from, revision, session) {
    if (!editor || !bridge || session !== bridge.session || revision !== bridge.revision
      || !editor.getOutline().some((heading) => heading.level <= 2 && heading.from === from)) {
      status();
      return false;
    }
    editor.scrollToPosition(from);
    return true;
  },
  release() { root.inert = false; },
  insert(text, position) { editor?.insertText(text, position === undefined ? {} : { position }); },
  async measure(position) {
    if (!diagnostics || !view || !editor || !bridge) throw new Error("Diagnostics are unavailable");
    editor.scrollToPosition(position, { select: true, center: true });
    await document.fonts.ready;
    const durations: number[] = [];
    for (let index = 0; index < 70; index++) {
      const start = performance.now();
      view.dispatch({ changes: { from: position, to: position + index % 2, insert: index % 2 ? "" : "x" }, userEvent: "input.type" });
      if (index >= 20) durations.push(performance.now() - start);
    }
    await bridge.flush();
    const p95 = (values: readonly number[]): number => [...values].sort((a, b) => a - b)[Math.ceil(values.length * 0.95) - 1] ?? 0;
    return { dispatch_p95_ms: p95(durations), bridge_p95_ms: p95(bridgeTimings), synchronized: editor.getDoc() === editor.getCst()?.text };
  },
  inspect() {
    const caret = diagnostics && view ? view.coordsAtPos(view.state.selection.main.head) : null;
    const scroll = view?.scrollDOM;
    return {
      source: editor?.getDoc(), cstText: editor?.getCst()?.text,
      revision: bridge?.revision, session: bridge?.session,
      search: search?.state(),
      outline: editor?.getOutline().filter((heading) => heading.level <= 2),
      cursorViewportRatio: caret && scroll
        ? ((caret.top + caret.bottom) / 2 - scroll.getBoundingClientRect().top - topInset) / (scroll.clientHeight - topInset)
        : null,
      selection: view ? { from: view.state.selection.main.from, to: view.state.selection.main.to } : null,
      canUndo: view ? undoDepth(view.state) > 0 : false,
      math: document.querySelectorAll(".katex").length,
      images: [...document.images].map((image) => ({ complete: image.complete, width: image.naturalWidth, src: image.src, title: image.title })),
      errors: notification.hidden ? "" : notification.textContent,
      bibliography: bibliographyStatus,
      bridgeTimings,
    };
  },
};

document.addEventListener("click", (event) => {
  if (event.defaultPrevented) return;
  const anchor = event.target instanceof Element ? event.target.closest("a[href]") : null;
  if (anchor instanceof HTMLAnchorElement && bridge && /^https?:|^mailto:/i.test(anchor.getAttribute("href") ?? "")) {
    event.preventDefault();
    void post({ type: "openLink", session: bridge.session, url: anchor.href }).catch((error: unknown) => showNotice(String(error)));
  }
});
window.addEventListener("error", (event) => showNotice(event.message));
window.addEventListener("unhandledrejection", (event) => showNotice(String(event.reason)));
void post({ type: "ready", session: "" }).then((value) => initialize(value as InitialDocument)).catch((error: unknown) => showNotice(String(error)));
