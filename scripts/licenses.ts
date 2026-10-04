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
await visit("vendor/coflat");
// Coflat's parser and math dependencies are bundled in its public distribution.
for (const name of ["katex", "pandocmd-cst", "@lezer/common", "@codemirror/legacy-modes"]) await visit(join("vendor/coflat/node_modules", name));
for (const name of ["LICENSE", "Pandoc-LICENSE", "Zed-Pandoc-LICENSE"]) {
  notices.push(`CodeEditSourceEditor / Pandoc Markdown (${name})\n${await readFile(join("Packages/CodeEditSourceEditor", name), "utf8")}`);
}
notices.push(`CodeEditTextView 0.12.1 (locally patched)\nhttps://github.com/CodeEditApp/CodeEditTextView\nRevision: d7ac3f11f22ec2e820187acce8f3a3fb7aa8ddec\n${await readFile("Packages/CodeEditTextView/LICENSE", "utf8")}`);
// Record the pinned native packages alongside the bundled JavaScript notices.
const pins = JSON.parse(await readFile("Package.resolved", "utf8")) as {
  pins: { identity: string; location: string; state: { revision: string; version?: string } }[];
};
const checkouts = await readdir(".build/checkouts");
for (const pin of pins.pins) {
  const checkout = checkouts.find((name) => name.toLowerCase() === pin.identity);
  if (!checkout) continue;
  const path = join(".build/checkouts", checkout);
  const files = await readdir(path);
  const licenseFiles = files.filter((name) => /^(licen[sc]e|copying|notice)(\.|$)/i.test(name));
  const licenses = await Promise.all(licenseFiles.map((name) => readFile(join(path, name), "utf8")));
  notices.push(`${checkout} ${pin.state.version ?? pin.state.revision}\n${pin.location}\nRevision: ${pin.state.revision}\n${licenses.join("\n") || "See upstream repository for licensing and bundled parser notices."}`);
}
await Bun.write(process.argv[2] ?? "build/Third-Party-Notices.txt", notices.join("\n\n--------------------\n\n"));
