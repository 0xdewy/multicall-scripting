import { readFileSync } from "fs";

export function loadABI(path) {
  let content;
  try {
    content = readFileSync(path, "utf8");
  } catch {
    try {
      content = readFileSync(`../out/${path}`, "utf8");
    } catch {
      throw new Error(`Could not find ABI file at paths: ${path}, ../out/${path}`);
    }
  }
  const artifact = JSON.parse(content);
  const abi = Array.isArray(artifact) ? artifact : artifact?.abi;
  if (!Array.isArray(abi)) {
    throw new Error(`ABI file ${path} must be a JSON array or a Foundry artifact with an abi array`);
  }
  return abi;
}
