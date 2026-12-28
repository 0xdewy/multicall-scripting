// Syncs the JS mirror of the canonical schema.
//
// The canonical bit-layout schema lives at the repo-root `schema/offset-schema.json` (shared by the
// Solidity, JS, and Rust layers). The npm package can only bundle files inside `js/`, and
// `js/encoding.js` imports `./offset-schema.js`, so JS keeps a generated ES module mirror at
// `js/offset-schema.js`. This script generates canonical -> mirror. It runs on `prepack` (so every
// publish bundles a fresh copy) and can be run manually via `bun run sync:schema`.
//
// Do not hand-edit `js/offset-schema.js` — edit `schema/offset-schema.json` and re-sync.
// `js/test/schemaSync.test.js` fails if the two ever diverge.

import { readFileSync, writeFileSync } from "fs";
import { fileURLToPath } from "url";
import { dirname, join } from "path";

const here = dirname(fileURLToPath(import.meta.url));
const canonical = join(here, "..", "..", "schema", "offset-schema.json");
const mirrorJs = join(here, "..", "offset-schema.js");

const raw = readFileSync(canonical, "utf8").trimEnd();
writeFileSync(
    mirrorJs,
    `// Generated from schema/offset-schema.json — run \`bun run sync:schema\`.\nexport default ${raw};\n`,
);
process.stdout.write(`synced ${canonical} -> ${mirrorJs}\n`);
