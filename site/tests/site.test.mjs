// The public page and its install guide (#29). Plain Node, no dependencies: `node --test site/tests/`.
// Same checks as Screensun's page: both languages complete, only our own scripts, the counter keeps its promises,
// phone-sized text and taps, and the page says only what the app does today.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const root = fileURLToPath(new URL("../..", import.meta.url));
const read = path => readFileSync(root + path, "utf8");
const pages = { landing: read("site/index.html"), install: read("site/install/index.html") };
const scriptOf = page => page.match(/<script>([\s\S]*)<\/script>/)[1];
const constOf = (page, name) => vm.runInNewContext(scriptOf(page).match(new RegExp(`const ${name} = [^\\n]*\\n`))[0] + `; ${name}`);
const stringsOf = page => vm.runInNewContext(scriptOf(page).match(/const STRINGS = [\s\S]*?\n};\n/)[0] + "; STRINGS");
const STRINGS = stringsOf(pages.landing);
const GUIDE = stringsOf(pages.install);
const readme = read("README.md");

test("English and Spanish have the same text, and none of it is empty", () => {
  for (const S of [STRINGS, GUIDE]) assert.deepEqual(Object.keys(S.es).sort(), Object.keys(S.en).sort());
  assert.equal(STRINGS.es.lines.length, STRINGS.en.lines.length);
  STRINGS.en.lines.forEach(([time, who], i) => assert.equal(JSON.stringify(STRINGS.es.lines[i].slice(0, 2)), JSON.stringify([time, who]), `demo line ${i + 1}`));
  for (const k of ["appSteps", "cmdSteps", "steps"]) {
    assert.equal(GUIDE.es[k].length, GUIDE.en[k].length, k);
    GUIDE.en[k].forEach((step, i) => {
      const other = GUIDE.es[k][i];
      assert.equal(typeof other[2], typeof step[2], `${k} step ${i + 1} has a box in one language only`);
      if (Array.isArray(step[2])) assert.equal(other[2][1].length, step[2][1].length, `${k} step ${i + 1} buttons`);
      else assert.equal(other[2], step[2], `${k} step ${i + 1} box`);
    });
  }
  for (const S of [STRINGS, GUIDE])
    for (const [lang, s] of Object.entries(S))
      for (const [k, v] of Object.entries(s))
        if (typeof v === "string") assert.ok(v.trim(), `${lang}.${k} is empty`);
});

test("every text on both pages has a translation", () => {
  for (const [page, S, min] of [[pages.landing, STRINGS, 40], [pages.install, GUIDE, 15]]) {
    const keys = [...page.matchAll(/data-t(?:-label)?="([^"]+)"/g)].map(m => m[1]);
    assert.ok(keys.length >= min, `${keys.length} texts`);
    for (const k of [...keys, "pageTitle"]) for (const lang of ["en", "es"]) assert.ok(S[lang][k], `${lang}.${k} is missing`);
  }
});

test("the demo is decoration that respects reduced motion and stops off screen", () => {
  const html = pages.landing;
  assert.match(html, /<div class="desk" id="desk" aria-hidden="true">/);
  assert.match(scriptOf(html), /prefers-reduced-motion/);
  assert.match(scriptOf(html), /IntersectionObserver/);
  // The demo writes the transcript the way quill does: [mm:ss] me/them.
  for (const [time, who] of STRINGS.en.lines) { assert.match(time, /^\d\d:\d\d$/); assert.ok(["me", "them"].includes(who)); }
  assert.ok(read("Sources/QuillCore/Transcript.swift").includes("**[\\(Self.clock(seg.start_ms))] \\(seg.speaker):**"), "transcript.md line format");
});

test("the install steps on the page are the real ones", () => {
  const cmd = constOf(pages.install, "INSTALL_CMD");
  // The same line as the README's, plus the flag that starts quill at login.
  assert.ok(readme.includes(cmd.replace(" -s -- --launch-at-login", "")), "README has the base install line");
  assert.match(readme, /-s -- --launch-at-login/);
  assert.match(read("scripts/install"), /--launch-at-login/);
  assert.equal(constOf(pages.install, "DOWNLOAD_URL"), "https://github.com/gadots/quill/releases/latest");
  // The drag-to-Applications steps wait for a release that carries the app (#28, 0.2.0).
  assert.equal(typeof constOf(pages.install, "APP_READY"), "boolean");
  assert.match(constOf(pages.install, "APP_ASSET"), /\.zip$/);
  // The zip the guide names is the one the README and release.yml ship (#28).
  assert.ok(readme.includes("releases/latest/download/" + constOf(pages.install, "APP_ASSET")), "README links the same zip");
  assert.ok(read(".github/workflows/release.yml").includes(constOf(pages.install, "APP_ASSET")), "release.yml attaches it");
  // Homebrew: the same two lines as the README and the formula (#28).
  const brew = constOf(pages.install, "BREW_CMD");
  for (const line of brew.split("\n")) { assert.ok(readme.includes(line), line); assert.ok(read("Formula/quill.rb").includes(line), line); }
  // Updating names each way in: the app's zip, the Terminal line, brew upgrade.
  for (const lang of ["en", "es"]) {
    assert.ok(GUIDE[lang].upd.includes(constOf(pages.install, "APP_ASSET")), `${lang} update names the zip`);
    assert.match(GUIDE[lang].upd, /brew upgrade/);
  }
  // Requirements and the model size match the README.
  assert.match(readme, /macOS 15\+/);
  for (const S of [STRINGS.en.meta, GUIDE.en.needs]) assert.match(S, /macOS 15 or later/);
  assert.match(readme, /~600 MB/);
  assert.match(STRINGS.en.a1, /600 MB/);
  assert.match(JSON.stringify(GUIDE.en.steps), /600 MB/);
  // Gatekeeper wording, in Apple's terms, in both languages.
  for (const s of ["Open Anyway", "Privacy & Security"]) assert.ok(JSON.stringify(GUIDE.en).includes(s), s);
  for (const s of ["Abrir igualmente", "Privacidad y seguridad"]) assert.ok(JSON.stringify(GUIDE.es).includes(s), s);
});

test("no third-party scripts but the hub's strip and our own PostHog counter", () => {
  for (const [name, page] of Object.entries(pages)) {
    const hub = '<script src="https://gadots.github.io/shared/sidequest.js" defer></script>';
    assert.ok(page.includes(hub), "loads the SideQuest Labs strip and footer");
    assert.match(page, /<sidequest-strip>/);
    assert.match(page, /<sidequest-footer project="Quill">/);
    const counter = `<script src="${name === "install" ? "../" : ""}analytics.js" defer></script>`;
    assert.ok(page.includes(counter), `${name} loads the visit counter`);
    assert.doesNotMatch(page.replace(hub, "").replace(counter, ""), /<script[^>]+src=/);
    const outside = [...page.matchAll(/(?:src|href)="(https?:\/\/[^"]+)"/g)].map(m => new URL(m[1]).host);
    const allowed = new Set(["fonts.googleapis.com", "fonts.gstatic.com", "github.com", "gadots.github.io", "www.granola.ai"]);
    for (const host of outside) assert.ok(allowed.has(host), `unexpected host ${host}`);
    assert.doesNotMatch(page, /google-analytics|googletagmanager|plausible|gtag\(/);
  }
});

test("the visit counter keeps to what we promise", () => {
  const counter = read("site/analytics.js");
  for (const line of [/cookieless_mode: "always"/, /person_profiles: "never"/, /disable_session_recording: true/,
    /enable_heatmaps: false/, /disable_surveys: true/, /navigator\.doNotTrack/, /globalPrivacyControl/])
    assert.match(counter, line);
  assert.doesNotMatch(counter, /\.identify\(/);
  assert.match(counter, /"phc_[A-Za-z0-9]+"/);
  assert.doesNotMatch(counter, /phx_/);
  assert.match(counter, /app = "quill"/);
  for (const name of ["download_clicked", "github_clicked", "install_command_copied"]) assert.match(counter, new RegExp(name));
  assert.match(counter, /const REPO = "\/gadots\/quill"/);
  assert.match(pages.install, /quill:copied/);
  assert.match(STRINGS.en.a1, /PostHog, without cookies/);
  assert.match(STRINGS.es.a1, /PostHog, sin cookies/);
});

test("built for phones", () => {
  for (const page of Object.values(pages)) {
    assert.match(page, /<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">/);
    for (const [, px] of page.matchAll(/font(?:-size)?:\s*(\d+)px/g)) assert.ok(+px >= 16, `${px}px text`);
    for (const [, px] of page.matchAll(/min-height:\s*(\d+)px/g)) assert.ok(+px >= 48, `${px}px tap target`);
  }
});

test("link preview picture is 1200 by 630", () => {
  const png = readFileSync(root + "site/preview.png");
  assert.equal(png.toString("ascii", 1, 4), "PNG");
  assert.equal(png.readUInt32BE(16), 1200);
  assert.equal(png.readUInt32BE(20), 630);
  assert.match(pages.landing, /og:image" content="https:\/\/gadots\.github\.io\/quill\/preview\.png"/);
});

test("the hub card links to the page", () => {
  const card = JSON.parse(read(".github/project.json"));
  assert.equal(card.url, "https://gadots.github.io/quill/");
  assert.equal(card.status, "live");
  assert.match(readme, /https:\/\/gadots\.github\.io\/quill\//);
});

test("the page says what the app does today", () => {
  // Summaries aren't built: the page says so instead of promising them.
  assert.equal(STRINGS.en.r5q, "Not yet");
  assert.match(STRINGS.en.a4, /Summaries aren't built in yet/);
  for (const S of [STRINGS, GUIDE]) for (const s of Object.values(S))
    for (const v of Object.values(s)) if (typeof v === "string")
      assert.doesNotMatch(v, /coming soon|we'll|vamos a|próximamente/i, v);
  // 25 languages with the default model, as the README says.
  assert.match(readme, /25 European languages/);
  assert.match(STRINGS.en.a3, /25 European languages/);
  assert.match(STRINGS.en.f3, /23 more European languages/);
});
