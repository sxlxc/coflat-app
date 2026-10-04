import { defineConfig } from "vite";
import { fileURLToPath } from "node:url";

export default defineConfig({
  root: "web",
  base: "./",
  resolve: {
    alias: [
      { find: "@chaoxu/coflat/style.css", replacement: fileURLToPath(new URL("./vendor/coflat/dist/editor.css", import.meta.url)) },
      { find: "@chaoxu/coflat", replacement: fileURLToPath(new URL("./vendor/coflat/dist/editor.mjs", import.meta.url)) },
    ],
    dedupe: ["@codemirror/state", "@codemirror/view", "@codemirror/commands", "@codemirror/search", "@codemirror/language", "@codemirror/autocomplete",
      "@citation-js/core", "@citation-js/plugin-bibtex", "@citation-js/plugin-csl", "citeproc", "dompurify", "yaml"],
  },
  build: {
    target: "safari18",
    outDir: "../web-dist",
    emptyOutDir: true,
    sourcemap: false,
    rolldownOptions: {
      output: {
        codeSplitting: {
          groups: [
            { name: "math", test: /[/\\]coflat[/\\]dist[/\\]shared[/\\]math-/ },
            { name: "codemirror", test: /[/\\]node_modules[/\\]@codemirror[/\\]/ },
          ],
        },
      },
    },
  },
});
