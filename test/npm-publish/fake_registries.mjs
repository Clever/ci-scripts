// Fake npmjs and Artifactory for circleci/npm-publish's tests. Uses only Node's standard library.
//
//   /npmjs/<name>                          npm registry: packument GET, publish PUT, and
//   /npmjs/<name>/-/<file>.tgz             tarball GET
//   /art/artifactory/api/npm/npm-hosted/   the same, for Artifactory's npm-hosted
//   /art/access/api/v1/oidc/token          Artifactory's OIDC token exchange
//
// The exchange answers by subject token:
//   "publisher-oidc"  a Publisher credential (scope includes ci-publisher-example)
//   "reader-oidc"     a Reader credential (scope ci-readers only)
//   "noscope-oidc"    a credential with no scope in the response
//   anything else     401, no identity mapping matched
//
// Test control: POST /_admin/load {"npmjs": {...}, "art": {...}, "fail_art_publish": N,
// "fail_npmjs_publish": N, "fail_npmjs_names": [...], "fail_npmjs_view": N, "npmjs_down": bool, "corrupt_art": bool,
// "stale_art_reads": N}. "stale_art_reads" makes the N registry reads after each publish answer 404., and
// GET /_admin/state. "fail_*" counts fail the next N requests of that kind with a 500 or 503.
// "fail_npmjs_names" fails every npmjs publish of those packages.
//
// Usage: node fake_registries.mjs PORT_FILE

import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";
import { createServer } from "node:http";

const NPMJS_TOKEN = "npmjs-test-token";
const ART_TOKEN = "art-test-token";
const ART_PREFIX = "/art/artifactory/api/npm/npm-hosted";

let state;
function load(spec = {}) {
  state = {
    registries: { npmjs: spec.npmjs ?? {}, art: spec.art ?? {} },
    fail_art_publish: spec.fail_art_publish ?? 0,
    fail_npmjs_publish: spec.fail_npmjs_publish ?? 0,
    fail_npmjs_names: spec.fail_npmjs_names ?? [],
    fail_npmjs_view: spec.fail_npmjs_view ?? 0,
    npmjs_down: spec.npmjs_down ?? false,
    requests: { npmjs: 0 },
    corrupt_art: spec.corrupt_art ?? false,
    stale_art_reads: spec.stale_art_reads ?? 0,
    stale_left: 0,
    publishes: { npmjs: 0, art: 0 },
    exchanges: 0,
    bad_auth: 0,
  };
}
load();

const sri = (data) => "sha512-" + createHash("sha512").update(data).digest("base64");
// npm 3 checks downloads against dist.shasum, the sha1 that npmjs and Artifactory also serve.
const sha1 = (data) => createHash("sha1").update(data).digest("hex");

function send(res, status, body = {}) {
  const bytes = Buffer.from(JSON.stringify(body));
  res.writeHead(status, { "Content-Type": "application/json", "Content-Length": bytes.length });
  res.end(bytes);
}

function registry(req, res, which, token, path, body, base) {
  if (which === "npmjs") {
    state.requests.npmjs += 1;
    if (state.npmjs_down) return send(res, 503, { error: "down" });
    if (req.method === "GET" && state.fail_npmjs_view > 0) {
      state.fail_npmjs_view -= 1;
      return send(res, 503, { error: "down" });
    }
  }
  if (req.headers.authorization !== `Bearer ${token}`) {
    state.bad_auth += 1;
    return send(res, 401, { error: "unauthorized" });
  }
  const packages = state.registries[which];
  // Tarball download: /<name>/-/<file>.tgz, for the version whose file it is.
  const dash = path.indexOf("/-/");
  if (req.method === "GET" && dash > 0) {
    const pkg = packages[decodeURIComponent(path.slice(1, dash))];
    const version = path.slice(dash + 3).replace(/^.*-(\d[^/]*)\.tgz$/, "$1");
    const data = pkg?.versions[version]?.data;
    if (!data) return send(res, 404, { error: "not found" });
    const bytes = Buffer.from(data, "base64");
    res.writeHead(200, { "Content-Type": "application/octet-stream", "Content-Length": bytes.length });
    return res.end(bytes);
  }
  const name = decodeURIComponent(path.slice(1));
  if (req.method === "GET") {
    const pkg = packages[name];
    if (!pkg) return send(res, 404, { error: "not found" });
    // Lagging metadata: right after a publish, the next reads don't show any version yet.
    if (which === "art" && state.stale_left > 0) {
      state.stale_left -= 1;
      return send(res, 404, { error: "not found" });
    }
    const versions = {};
    for (const [v, m] of Object.entries(pkg.versions)) {
      const shasum = m.data ? sha1(Buffer.from(m.data, "base64")) : undefined;
      versions[v] = { name, version: v, dist: { integrity: m.integrity, shasum, tarball: `${base}/${name}/-/x-${v}.tgz` } };
    }
    return send(res, 200, { name, versions, "dist-tags": pkg.tags ?? {} });
  }
  if (req.method === "PUT") {
    if (which === "npmjs" && state.fail_npmjs_names.includes(name)) return send(res, 500, { error: "broken" });
    if (which === "npmjs" && state.fail_npmjs_publish > 0) {
      state.fail_npmjs_publish -= 1;
      return send(res, 500, { error: "broken" });
    }
    if (which === "art" && state.fail_art_publish > 0) {
      state.fail_art_publish -= 1;
      return send(res, 500, { error: "broken" });
    }
    const doc = JSON.parse(body);
    const [[version]] = Object.entries(doc.versions);
    const [attachment] = Object.values(doc._attachments);
    const pkg = (packages[name] ??= { versions: {}, tags: {} });
    if (version in pkg.versions) return send(res, 403, { error: "You cannot publish over the previously published versions" });
    const data = Buffer.from(attachment.data, "base64");
    pkg.versions[version] = {
      integrity: which === "art" && state.corrupt_art ? sri(Buffer.from("other")) : sri(data),
      data: data.toString("base64"),
    };
    Object.assign(pkg.tags, doc["dist-tags"] ?? {});
    state.publishes[which] += 1;
    if (which === "art") state.stale_left = state.stale_art_reads;
    return send(res, 201, { ok: true });
  }
  return send(res, 405, { error: "method" });
}

function exchange(res, body) {
  state.exchanges += 1;
  const doc = JSON.parse(body);
  if (doc.provider_name !== "circleci") return send(res, 400, { errors: [{ message: "bad provider" }] });
  const scopes = {
    "publisher-oidc": 'applied-permissions/groups:"ci-readers","ci-publisher-example"',
    "reader-oidc": 'applied-permissions/groups:"ci-readers"',
    "noscope-oidc": null,
  };
  if (!(doc.subject_token in scopes)) {
    return send(res, 401, { errors: [{ message: "no identity mapping matches the token" }] });
  }
  const scope = scopes[doc.subject_token];
  return send(res, 200, { access_token: ART_TOKEN, expires_in: 3600, ...(scope ? { scope } : {}) });
}

const server = createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    const body = Buffer.concat(chunks).toString("utf8");
    const path = req.url.split("?")[0];
    const base = `http://${req.headers.host}`;
    try {
      if (path === "/_admin/load") { load(JSON.parse(body)); return send(res, 200); }
      if (path === "/_admin/state") return send(res, 200, state);
      if (path === "/art/access/api/v1/oidc/token" && req.method === "POST") return exchange(res, body);
      if (path.startsWith("/npmjs/")) return registry(req, res, "npmjs", NPMJS_TOKEN, path.slice("/npmjs".length), body, `${base}/npmjs`);
      if (path.startsWith(ART_PREFIX + "/")) return registry(req, res, "art", ART_TOKEN, path.slice(ART_PREFIX.length), body, `${base}${ART_PREFIX}`);
      return send(res, 404, { error: "no route" });
    } catch (err) {
      return send(res, 500, { error: String(err) });
    }
  });
});

server.listen(0, "127.0.0.1", () => writeFileSync(process.argv[2], String(server.address().port)));
