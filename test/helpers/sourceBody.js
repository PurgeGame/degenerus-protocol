// Text helpers for specs that make structural checks on Solidity source.
import { expect } from "chai";
import fs from "node:fs";

// Slice from the first `{` after `signature` through the brace that closes it;
// null when the signature is absent or its body never closes. The first match of
// `signature` must be an implementation, not a bodiless interface declaration.
export function extractBody(source, signature) {
  const fnIdx = source.indexOf(signature);
  if (fnIdx < 0) return null;
  let depth = 0;
  let bodyStart = -1;
  for (let i = fnIdx; i < source.length; i++) {
    if (source[i] === "{") {
      if (depth === 0) bodyStart = i;
      depth++;
    } else if (source[i] === "}") {
      depth--;
      if (depth === 0) return source.slice(bodyStart, i + 1);
    }
  }
  return null;
}

// Strip `//` line comments so structural greps do not self-invalidate on comment prose.
export function stripLineComments(body) {
  return body
    .split("\n")
    .map((line) => {
      const idx = line.indexOf("//");
      return idx >= 0 ? line.slice(0, idx) : line;
    })
    .join("\n");
}

// Comment-free body of `signature` in `file`; fails the test when there is none.
export function bodyOf(file, signature) {
  const body = extractBody(fs.readFileSync(file, "utf8"), signature);
  expect(body, `\`${signature}\` body not found in ${file}`).to.not.equal(null);
  return stripLineComments(body);
}
