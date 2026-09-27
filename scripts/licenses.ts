import { readdir, readFile, realpath } from "node:fs/promises";
import { join } from "node:path";

const seen = new Set<string>();
const notices: string[] = [];
async function visit(path: string): Promise<void> {
  let resolved: string;
  try { resolved = await realpath(path); } catch { return; }
  if (seen.has(resolved)) return;
  seen.add(resolved);
  let metadata: { name: string; version: string; license?: string; dependencies?: Record<string, string>; peerDependencies?: Record<string, string> };
  try { metadata = JSON.parse(await readFile(join(path, "package.json"), "utf8")); } catch { return; }
  const files = await readdir(path);
  const license = files.find((file) => /^licen[sc]e(?:\.|$)/i.test(file));
  notices.push(`${metadata.name} ${metadata.version}\nLicense: ${metadata.license ?? "See package license"}\n${license ? await readFile(join(path, license), "utf8") : ""}`);
  for (const name of Object.keys({ ...metadata.dependencies, ...metadata.peerDependencies })) {
    let dependency: string;
    try { dependency = Bun.resolveSync(`${name}/package.json`, resolved); }
    catch { dependency = join(process.cwd(), "node_modules", name, "package.json"); }
    await visit(dependency.slice(0, -"/package.json".length));
  }
}
await visit("../coflat");
// Coflat's parser and math dependencies are bundled in its public distribution.
for (const name of ["katex", "pandocmd-cst", "@lezer/common", "@codemirror/legacy-modes"]) await visit(join("../coflat/node_modules", name));
await Bun.write(process.argv[2] ?? "build/Third-Party-Notices.txt", notices.join("\n\n--------------------\n\n"));
