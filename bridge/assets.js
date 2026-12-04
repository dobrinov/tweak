// Real assets for demo prototypes, so a demo looks like the app and not like a redraw.
// Before Claude runs: download what the app's local pages load (icons, logos, images,
// fonts) into the demo folder. When the prototype is put together: every `asset:`
// reference Claude wrote becomes a data: URI, so the prototype stays one file.
//   asset:assets/logo.svg            a downloaded file (or any file in the demo folder)
//   asset:/abs/path/in/project.png   a file in the project
//   asset:crop:step-03.png:x,y,w,h   pixels cut out of a step's screenshot
import { readFileSync, writeFileSync, statSync, mkdirSync, existsSync, mkdtempSync, rmSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import os from "node:os";
import path from "node:path";
import { localPort } from "./project.js";

const MIME = {
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".gif": "image/gif",
  ".webp": "image/webp",
  ".avif": "image/avif",
  ".ico": "image/x-icon",
  ".bmp": "image/bmp",
  ".woff2": "font/woff2",
  ".woff": "font/woff",
  ".ttf": "font/ttf",
  ".otf": "font/otf",
  ".eot": "application/vnd.ms-fontobject",
};
const MAX_FILE = 3 * 1024 * 1024;
const MAX_TOTAL = 20 * 1024 * 1024;
const MAX_DOWNLOADS = 80;

const inside = (root, file) => {
  const rel = path.relative(root, file);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
};

/** Width and height of a PNG, from its header. */
export function pngSize(file) {
  try {
    const b = readFileSync(file);
    if (b.readUInt32BE(12) !== 0x49484452) return null; // IHDR
    return { width: b.readUInt32BE(16), height: b.readUInt32BE(20) };
  } catch {
    return null;
  }
}

// ---- downloading what the app's pages load ---------------------------------------------

const urlsIn = {
  html(text, base) {
    const out = [];
    for (const m of text.matchAll(/<link\b[^>]*>/gi)) {
      const tag = m[0];
      const rel = (tag.match(/\brel=["']?([^"'>]+)/i) || [])[1] || "";
      const href = (tag.match(/\bhref=["']?([^"'\s>]+)/i) || [])[1];
      if (href && /icon|stylesheet|preload|apple-touch|mask-icon|manifest/i.test(rel))
        out.push({ url: href, kind: /stylesheet/i.test(rel) ? "css" : /preload/i.test(rel) ? "preload" : "icon" });
    }
    for (const m of text.matchAll(/<(?:img|source|image|use)\b[^>]*>/gi)) {
      for (const a of m[0].matchAll(/\b(?:src|href|xlink:href)=["']([^"']+)["']/gi)) out.push({ url: a[1].split("#")[0], kind: "image" });
      const set = (m[0].match(/\bsrcset=["']([^"']+)["']/i) || [])[1];
      if (set) for (const part of set.split(",")) out.push({ url: part.trim().split(/\s+/)[0], kind: "image" });
    }
    for (const m of text.matchAll(/<style\b[^>]*>([\s\S]*?)<\/style>/gi)) out.push(...urlsIn.css(m[1], base));
    for (const m of text.matchAll(/\bstyle=["']([^"']*url\([^"']*)["']/gi)) out.push(...urlsIn.css(m[1], base));
    return out;
  },
  css(text) {
    const out = [];
    for (const m of text.matchAll(/@import\s+(?:url\()?["']?([^"')\s;]+)/gi)) out.push({ url: m[1], kind: "css" });
    for (const m of text.matchAll(/url\(\s*["']?([^"')]+?)["']?\s*\)/gi)) {
      if (!m[1].startsWith("data:")) out.push({ url: m[1].split("#")[0], kind: /\.(woff2?|ttf|otf|eot)(\?|$)/i.test(m[1]) ? "font" : "image" });
    }
    return out;
  },
};

/**
 * Downloads the icons, logos, images, fonts and stylesheets the given local pages load
 * into <folder>/assets, and writes assets/assets.json. Only localhost URLs.
 * Returns the manifest: [{url, file, type, bytes, kind}].
 */
export async function fetchAssets({ urls, folder, fetchImpl = globalThis.fetch, timeout = 4000 }) {
  const pages = [...new Set(urls.filter((u) => localPort(u) !== null).map((u) => u.split("#")[0]))].slice(0, 6);
  const manifest = [];
  if (!pages.length || !fetchImpl) return manifest;
  const dir = path.join(folder, "assets");
  mkdirSync(dir, { recursive: true });
  const seen = new Set();
  let total = 0;
  const get = async (url) => {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), timeout);
    try {
      const res = await fetchImpl(url, { signal: ctrl.signal, redirect: "follow" });
      if (!res.ok) return null;
      const buf = Buffer.from(await res.arrayBuffer());
      return { buf, type: (res.headers.get("content-type") || "").split(";")[0].trim() };
    } catch {
      return null;
    } finally {
      clearTimeout(timer);
    }
  };
  const queue = [];
  const enqueue = (list, base) => {
    for (const { url, kind } of list) {
      let abs;
      try {
        abs = new URL(url, base).href;
      } catch {
        continue;
      }
      if (localPort(abs) === null || seen.has(abs)) continue;
      seen.add(abs);
      queue.push({ url: abs, kind });
    }
  };
  for (const page of pages) {
    const res = await get(page);
    if (!res || !/html/.test(res.type)) continue;
    enqueue(urlsIn.html(res.buf.toString("utf8"), page), page);
  }
  // A favicon even when the page doesn't link one.
  for (const page of pages)
    enqueue(
      [
        { url: "/favicon.ico", kind: "icon" },
        { url: "/favicon.svg", kind: "icon" },
      ],
      page,
    );

  while (queue.length && manifest.length < MAX_DOWNLOADS && total < MAX_TOTAL) {
    const item = queue.shift();
    const res = await get(item.url);
    if (!res || !res.buf.length || res.buf.length > MAX_FILE) continue;
    if (item.kind === "css" || /css/.test(res.type)) {
      enqueue(urlsIn.css(res.buf.toString("utf8")), item.url);
      continue; // stylesheets are read for what they load, not kept
    }
    if (/html|javascript|json/.test(res.type)) continue; // a 404 page or a script, not an asset
    const name = path.basename(new URL(item.url).pathname) || "asset";
    const ext = path.extname(name) || extFor(res.type);
    const file = `${createHash("sha1").update(item.url).digest("hex").slice(0, 8)}-${name.replace(/[^\w.-]+/g, "-").replace(/\.[^.]*$/, "")}${ext}`;
    writeFileSync(path.join(dir, file), res.buf);
    total += res.buf.length;
    const entry = { url: item.url, file: `assets/${file}`, type: res.type || MIME[ext] || "", bytes: res.buf.length, kind: item.kind };
    if (ext === ".png") Object.assign(entry, pngSize(path.join(dir, file)) || {});
    manifest.push(entry);
  }
  writeFileSync(path.join(dir, "assets.json"), JSON.stringify(manifest, null, 2));
  return manifest;
}

function extFor(type) {
  return Object.entries(MIME).find(([, t]) => t === type)?.[0] || "";
}

// ---- inlining when the prototype is put together -------------------------------------------

const PIXEL = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";

/**
 * Replaces every asset: reference with a data: URI. Files must be in the demo folder or
 * the project. Returns {html, inlined, missing}.
 */
export function inlineAssets(html, { folder, project }) {
  const roots = [folder, project].filter(Boolean).map((r) => path.resolve(r));
  const cache = new Map();
  const missing = [];
  let total = 0;
  const resolve = (ref) => {
    if (cache.has(ref)) return cache.get(ref);
    let uri = null;
    try {
      uri = ref.startsWith("crop:") ? crop(ref.slice(5), folder) : fileURI(ref);
    } catch {
      uri = null;
    }
    if (uri && total + uri.length > MAX_TOTAL * 1.4) uri = null;
    if (uri) total += uri.length;
    else missing.push(ref);
    cache.set(ref, uri);
    return uri;
  };
  const fileURI = (ref) => {
    const file = path.resolve(folder, decodeURIComponent(ref));
    if (!roots.some((r) => inside(r, file)) || !existsSync(file)) return null;
    const st = statSync(file);
    if (!st.isFile() || st.size > MAX_FILE) return null;
    const ext = path.extname(file).toLowerCase();
    const type = MIME[ext];
    if (!type) return null;
    return `data:${type};base64,${readFileSync(file).toString("base64")}`;
  };
  // asset: references end at a quote, a closing parenthesis, whitespace or a comma (srcset).
  const out = html.replace(/asset:(crop:[\w.-]+\.png:\d+,\d+,\d+,\d+|[^"'()\s,<>]+)/g, (m, ref) => resolve(ref) || (/\.(woff2?|ttf|otf|eot)$/i.test(ref) ? "" : PIXEL));
  return { html: out, inlined: [...cache.values()].filter(Boolean).length, missing };
}

/** crop:step-03.png:x,y,w,h → a PNG of those screenshot pixels (macOS sips). */
function crop(spec, folder) {
  const m = spec.match(/^([\w.-]+\.png):(\d+),(\d+),(\d+),(\d+)$/);
  if (!m) return null;
  const [, name, x, y, w, h] = m;
  const src = path.join(folder, name);
  if (!existsSync(src) || +w < 1 || +h < 1) return null;
  const tmp = mkdtempSync(path.join(os.tmpdir(), "tweak-crop-"));
  const out = path.join(tmp, "crop.png");
  try {
    // sips crops around the centre unless given an offset (y first, then x).
    execFileSync("sips", ["-c", String(h), String(w), "--cropOffset", String(y), String(x), src, "--out", out], { stdio: "ignore", timeout: 10000 });
    return `data:image/png;base64,${readFileSync(out).toString("base64")}`;
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}
