// Decode javascript-obfuscator string-array lookups in the VoiceOS main bundle.
// String-aware scanner: skips quotes/comments when brace-matching.
import fs from "node:fs";
import vm from "node:vm";

const src = fs.readFileSync("/tmp/voiceos-analysis/deob/deobfuscated.js", "utf8");

// Find the end of a segment starting at `start` whose first '{' opens a body.
// Skips string literals, template literals (with ${}), regex is unlikely here.
function matchBraces(start) {
  let i = src.indexOf("{", start);
  if (i < 0) throw new Error("no open brace");
  const stack = [];
  for (; i < src.length; i++) {
    const c = src[i];
    if (c === '"' || c === "'" || c === "`") {
      i = skipString(i, c);
      continue;
    }
    if (c === "/" && src[i + 1] === "/") { i = src.indexOf("\n", i); if (i < 0) break; continue; }
    if (c === "/" && src[i + 1] === "*") { i = src.indexOf("*/", i) + 1; continue; }
    if (c === "{") stack.push(c);
    else if (c === "}") { stack.pop(); if (!stack.length) return i; }
  }
  throw new Error("unbalanced");
}
function skipString(i, q) {
  // template literals can nest ${ ... } which may contain quotes — handle recursively
  for (i++; i < src.length; i++) {
    const c = src[i];
    if (c === "\\") { i++; continue; }
    if (q === "`" && c === "$" && src[i + 1] === "{") {
      let depth = 1, j = i + 2;
      for (; j < src.length && depth; j++) {
        const d = src[j];
        if (d === '"' || d === "'" || d === "`") { j = skipString(j, d); continue; }
        if (d === "{") depth++;
        else if (d === "}") depth--;
      }
      i = j - 1;
      continue;
    }
    if (c === q) return i;
  }
  throw new Error("unterminated string");
}

function extractNamedFunction(name) {
  const start = src.indexOf(`function ${name}(`);
  if (start < 0) throw new Error(`missing function ${name}`);
  return src.slice(start, matchBraces(start) + 1);
}

function extractRotationIIFE(arrayFnName) {
  const anchor = new RegExp(`\\}\\)\\(${arrayFnName}, \\d+\\);`).exec(src);
  if (!anchor) throw new Error("rotation call not found");
  const callEnd = anchor.index + anchor[0].length;
  const iifeStart = src.lastIndexOf("(function (", anchor.index);
  return src.slice(iifeStart, callEnd);
}

const LOOKUP = "_0x5328";
const ARRAY = "_0x56fb";
const pieces = [
  extractNamedFunction(ARRAY),
  extractNamedFunction(LOOKUP),
  extractRotationIIFE(ARRAY),
];
const ctx = vm.createContext({});
for (const p of pieces) vm.runInContext(p, ctx, { timeout: 5000 });

const aliasRe = new RegExp(`(?:const|let|var) (_0x[0-9a-f]+) = ${LOOKUP}`, "g");
const aliases = new Set([LOOKUP]);
for (const m of src.matchAll(aliasRe)) aliases.add(m[1]);

let maxIdx = 0;
for (const m of src.matchAll(/_0x[0-9a-f]+\((\d{1,5})\)/g)) maxIdx = Math.max(maxIdx, +m[1]);
const decoded = new Map();
for (let i = 0; i <= maxIdx; i++) {
  try {
    const v = vm.runInContext(`${LOOKUP}(${i})`, ctx);
    if (typeof v === "string") decoded.set(i, v);
  } catch {}
}

let out = src, replaced = 0;
for (const alias of aliases) {
  const re = new RegExp(`${alias}\\((\\d{1,5})\\)`, "g");
  out = out.replace(re, (full, n) => {
    const v = decoded.get(+n);
    if (v === undefined) return full;
    replaced++;
    return JSON.stringify(v);
  });
}
fs.writeFileSync("/tmp/voiceos-analysis/main.decoded.js", out);
console.log(JSON.stringify({ aliases: aliases.size, maxIdx, decoded: decoded.size, replaced }, null, 1));
