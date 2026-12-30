const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const page = name => fs.readFileSync(path.join(__dirname, "../../site", name), "utf8");
const html = page("index.html");

test("purchase links and answers are present before the demo starts", () => {
  assert.equal((html.match(/href="https:\/\/buy\.stripe\.com\/[^"]+"/g) || []).length, 2);
  assert.equal((html.match(/<details /g) || []).length, 6);
  assert.doesNotMatch(html, /\{\{|<x-dc|unpkg\.com|support\.js/);
  assert.doesNotMatch(page("demo.js"), /\bfetch\(|XMLHttpRequest/);
  assert.match(html, /src="\.\/demo\.js" defer/);
  assert.match(page("privacy.html"), /Check for updates/);
  assert.doesNotMatch(page("privacy.html"), /unpkg/);
  assert.match(page("receipt.template.html"), /background service keeps running/);
});

test("source and installer labels use the release version and keep paid delivery out of source", () => {
  const { version } = JSON.parse(page("version.json"));
  const receipt = page("receipt.template.html");
  assert.ok(html.includes('href="https://github.com/pablogcloud/ventus/tree/v' + version + '"'));
  assert.ok(html.includes('Source ' + version + ' on GitHub'));
  assert.ok(html.includes('Installer ' + version + '<br>'));
  assert.ok(receipt.includes('href="{{PACKAGE_URL}}" id="dl">Download Ventus ' + version + '</a>'));
  assert.doesNotMatch(receipt + html, /href=["'][^"']*\.pkg\b/i);
});

test("existing buyers can reach update instructions without another checkout", () => {
  const { url } = JSON.parse(page("version.json"));
  const release = fs.readFileSync(path.join(__dirname, "../../scripts/release.sh"), "utf8");
  assert.equal(url, "https://iventus.app/updates.html");
  assert.ok(release.includes('"url": "' + url + '"'));
  assert.ok(html.includes('href="/updates.html"'));
  const instructions = page("updates.html");
  assert.match(instructions, /purchase includes updates/);
  assert.match(instructions, /download page/);
  assert.match(instructions, /Reply to your original Stripe receipt/);
  assert.doesNotMatch(instructions, /buy\.stripe\.com|href=["'][^"']*\.pkg\b|<script|\{\{/i);
});

test("both social tags point at the committed preview", () => {
  const image = fs.readFileSync(path.join(__dirname, "../../site/og.png"));
  assert.equal(image.toString("hex", 0, 8), "89504e470d0a1a0a");
  assert.equal(image.readUInt32BE(16), 1200);
  assert.equal(image.readUInt32BE(20), 630);
  assert.equal((html.match(/content="https:\/\/iventus\.app\/og\.png"/g) || []).length, 2);
});

test("campaign tracking is optional and preserves checkout URLs", () => {
  for (const blocked of [false, true]) {
    const storage = new Map();
    let click;
    const context = {
      URL, URLSearchParams,
      location: { hostname: "iventus.app", search: "?utm_source=lab&utm_medium=email" },
      sessionStorage: {
        getItem(key) { if (blocked) throw new Error("disabled"); return storage.get(key); },
        setItem(key, value) { storage.set(key, value); },
      },
      document: { referrer: "", addEventListener(type, callback) { if (type === "click") click = callback; } },
    };
    vm.runInNewContext(page("attribution.js"), context);
    const a = { href: "https://buy.stripe.com/fixture?locale=en" };
    click({target:{ closest: () => a }});
    const u = new URL(a.href);
    assert.equal(u.pathname, "/fixture");
    assert.equal(u.searchParams.get("locale"), "en");
    assert.equal(u.searchParams.get("client_reference_id"), blocked ? null : "s-lab__m-email");
  }
});

test("the first-use prompt describes the actual thermal and release actions", () => {
  const source = fs.readFileSync(path.join(__dirname, "../../Sources/VentusApp/PopoverView.swift"), "utf8");
  const prompt = source.slice(source.indexOf("private func authorizationCard"), source.indexOf("private func headerMeta"));
  assert.match(prompt, /requests maximum speed/);
  assert.match(prompt, /when you quit the app/);
  assert.match(prompt, /Auto to return control/);
  assert.match(prompt, /retries if it cannot verify/);
  assert.doesNotMatch(prompt, /instantly returns/);
});
