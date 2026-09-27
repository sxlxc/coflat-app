import type { MountedEditor } from "@chaoxu/coflat";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import { searchKeymap } from "@codemirror/search";
import { type ChangeSet, EditorState, type Extension } from "@codemirror/state";
import { drawSelection, EditorView, keymap, lineNumbers } from "@codemirror/view";

export type EditorSurface = Pick<MountedEditor,
  "getDoc" | "getCst" | "insertText" | "scrollToPosition" | "focus" | "unmount">;

export function mountTextEditor(options: {
  parent: HTMLElement;
  doc: string;
  onChange(changes: ChangeSet): void;
  onSelectionChange(): void;
  extensions: readonly Extension[];
}): EditorSurface {
  options.parent.replaceChildren();
  const view = new EditorView({
    parent: options.parent,
    state: EditorState.create({
      doc: options.doc,
      extensions: [
        history(), drawSelection(), lineNumbers(),
        keymap.of([...defaultKeymap, ...historyKeymap, ...searchKeymap, indentWithTab]),
        EditorView.editorAttributes.of({ class: "text-editor" }),
        EditorView.contentAttributes.of({ "aria-label": "Text document", spellcheck: "false" }),
        EditorView.updateListener.of((update) => {
          if (update.docChanged) options.onChange(update.changes);
          if (update.selectionSet) options.onSelectionChange();
        }),
        ...options.extensions,
      ],
    }),
  });
  const clamp = (position: number): number => Math.max(0, Math.min(position, view.state.doc.length));
  return {
    getDoc: () => view.state.doc.toString(),
    getCst: () => null,
    insertText(text, options = {}) {
      const selection = view.state.selection.main;
      const from = options.position === undefined ? selection.from : clamp(options.position);
      const to = options.position === undefined && options.replaceSelection !== false ? selection.to : from;
      const inserted = view.state.toText(text);
      view.dispatch({ changes: { from, to, insert: inserted }, selection: { anchor: from + inserted.length }, userEvent: "input.type" });
    },
    scrollToPosition(position, options = {}) {
      const anchor = clamp(position);
      view.dispatch({
        selection: options.select === false ? undefined : { anchor },
        effects: EditorView.scrollIntoView(anchor, options.center === false ? {} : { y: "center" }),
      });
    },
    focus: () => view.focus(),
    unmount: () => view.destroy(),
  };
}
