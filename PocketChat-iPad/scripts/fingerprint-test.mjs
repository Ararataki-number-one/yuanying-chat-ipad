// Executes the actual JS embedded in Swift against small test doubles for WebKit's DOM.
// This catches syntax errors, random-stream drift and hook/probe disagreement, not WKWebView availability.
import { strict as assert } from "node:assert";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { createContext, runInContext } from "node:vm";

const swift = readFileSync(new URL("../PocketChatIPad/Core/FingerprintEngine.swift", import.meta.url), "utf8");
function body(name) {
  const start = "private static let " + name + ' = #"""';
  assert.equal(swift.split(start).length, 2, name);
  return swift.split(start)[1].split('"""#')[0].trim();
}
const random = body("randomJS");
function run(name, profile, context) {
  return runInContext("(" + body(name) + ")(" + JSON.stringify(profile) + ", " + random + ");", context,
    { filename: name + ".js", timeout: 3000 });
}
function installPrivacy(profile, context) {
  runInContext("(" + body("privacyJS") + ")(" + profile.media + ", " + profile.fonts + ");", context,
    { filename: "privacyJS.js", timeout: 3000 });
}
const base = {
  seed: 752, userAgent: 'Pocket/"qa");throw Error(1);//', platform: 'iPad', cpu: 8, memory: 4,
  languages: ['zh-CN','zh','en'], timeZone: 'America/New_York', dpr: 1.25, width: 1024, height: 1366,
  vendor: 'Apple Inc.', renderer: 'Apple GPU', rtc: 'disabled',
  canvas:true, webGL:true, audio:true, rects:true, fonts:true, media:true, dnt:true
};
const fixtures = `
  globalThis.window = globalThis;
  globalThis.screen = {};
  globalThis.RTCPeerConnection = class Peer {
    constructor(c) { this.c = c; }
    getConfiguration() { return this.c; }
    setConfiguration(c) { this.c = c; }
    close() {}
  };
  globalThis.webkitRTCPeerConnection = RTCPeerConnection;
  class Devices { async enumerateDevices() { return [{}]; } }
  class Nav { constructor() { this.mediaDevices = new Devices(); } }
  globalThis.navigator = new Nav();
  globalThis.CanvasRenderingContext2D = class {
    x = 128;
    fillRect() {}
    drawImage(src) { this.x = src.ctx.x; }
    putImageData(img) { this.x = img.data[0]; }
    getImageData() { return {width:1, height:1, data: new Uint8ClampedArray([this.x, 128, 128, 255])}; }
  };
  globalThis.WebGLRenderingContext = class {
    RGBA = 6408;
    UNSIGNED_BYTE = 5121;
    getParameter() { return 'native'; }
    clear() {}
    clearColor() {}
    disable() {}
    getExtension() {}
    readPixels(x,y,w,h,f,t,a,offset=0) { a[offset] = 102; a[offset+3] = 255; }
  };
  globalThis.HTMLCanvasElement = class {
    ctx = new CanvasRenderingContext2D();
    width = 1;
    height = 1;
    getContext(kind) { return kind === '2d' ? this.ctx : new WebGLRenderingContext(); }
    toDataURL() { return String(this.ctx.x); }
    toBlob(cb) { cb(this.ctx.x); }
  };
  globalThis.Element = class {
    style = {};
    remove() { this.attached = false; }
    getBoundingClientRect() { return {x:0,y:0,width:this.attached ? 8 : 0,height:this.attached ? 8 : 0}; }
    getClientRects() { return [{x:0,y:0}]; }
  };
  globalThis.Range = class {};
  globalThis.AudioBuffer = class {
    samples = new Float32Array(64);
    getChannelData() { return this.samples; }
    copyFromChannel(a) { a.set(this.samples); }
    copyToChannel(a) { this.samples.set(a); }
  };
  class Fonts { check() { return true; } }
  globalThis.document = {
    documentElement: {appendChild(e) { e.attached = true; }},
    createElement: k => k === 'canvas' ? new HTMLCanvasElement() : new Element(),
    fonts: new Fonts()
  };
`;
const configured = async profile => {
  const context = createContext({setTimeout: f => setTimeout(f, 500).unref()});
  runInContext(fixtures, context);
  run("installJS", profile, context);
  installPrivacy(profile, context);
  const results = JSON.parse(await run("probeJS", profile, context));
  assert.equal(results.length, 19);
  assert.equal(new Set(results.map(x => x.name)).size, 19);
  assert.deepEqual(results.filter(x => !x.passed), []);
  assert.equal(runInContext('new Intl.DateTimeFormat("en", {timeZone:"UTC"}).resolvedOptions().timeZone', context), 'UTC');
  const canvas = runInContext('new HTMLCanvasElement()', context);
  const pixel = canvas.ctx.getImageData().data[0];
  assert.equal(canvas.toDataURL(), String(pixel));
  canvas.toBlob(x => assert.equal(x, pixel));
  assert.equal(canvas.ctx.x, 128);
  const sample = runInContext('new AudioBuffer()', context);
  sample.copyToChannel([.25], 0);
  const read = sample.getChannelData(0)[0];
  assert.equal(sample.getChannelData(0)[0], read);
  const out = new Float32Array(64);
  sample.copyFromChannel(out, 0);
  assert.equal(out[0], read);
  return { results, context };
};
const first = await configured(base);
const second = await configured(base);
assert.deepEqual(first.results, second.results);
const another = await configured({...base, seed: 4294967295});
const dx = ctx => runInContext('new Element().getClientRects()[0].x', ctx);
assert.notEqual(dx(first.context), dx(another.context));
assert.deepEqual(first.results.filter(x => x.name === "时差").map(x => x.passed), [true]);
assert.equal(runInContext('new Date("2024-01-15T00:00Z").getTimezoneOffset()', first.context), 300);
assert.equal(runInContext('new Date("2024-07-15T00:00Z").getTimezoneOffset()', first.context), 240);
runInContext('Object.defineProperty(navigator, "deviceMemory", {value: 2})', first.context);
const changed = JSON.parse(await run("probeJS", base, first.context));
assert.deepEqual(changed.filter(x => !x.passed).map(x => x.name), ["内存 (GB)"]);
const unrestricted = await configured({...base, timeZone:'Asia/Shanghai', rtc:'relay', canvas:false,
  audio:false, webGL:false, rects:false, fonts:false, media:false, dnt:false});
assert.equal(dx(unrestricted.context), 0);
console.log("PASS fingerprint scripts: 19 probes, 4 profiles, relay reconfiguration, stable noise, canvas exports, DST, mismatch detection.");

// Exercise the exact page-side reader even when the sibling Rust checkout isn't available.
const readMeasurements = context => JSON.parse(run("observationJS", {}, context));
const observations = readMeasurements(unrestricted.context);
assert.equal(Object.keys(observations).length, 17);
assert.equal(observations.webrtcMode, "relay_only");
assert.equal(observations.canvasNoise, false);
assert.equal(observations.audioNoise, false);
assert.equal(observations.clientRectsNoise, false);
runInContext("HTMLCanvasElement.prototype.getContext = () => null", unrestricted.context);
const missing = readMeasurements(unrestricted.context);
assert.equal(Object.keys(missing).length, 13);
assert.equal("webglRenderer" in missing || "canvasNoise" in missing, false);
console.log("PASS Rust observation reader: 17 measurements, unavailable APIs omitted.");

const rustPath = process.env.POCKET_CORE_DIR ? resolve(process.env.POCKET_CORE_DIR, "src/fingerprint.js")
  : new URL("../../pocket-core/src/fingerprint.js", import.meta.url);
if (process.env.POCKET_CORE_DIR || existsSync(rustPath)) {
  const template = readFileSync(rustPath, "utf8");
  for (const enabled of [true, false]) {
    const profile = {
      user_agent: base.userAgent, platform: base.platform, hardware_concurrency: base.cpu,
      device_memory_gb: base.memory, screen_width: base.width, screen_height: base.height,
      device_pixel_ratio: base.dpr, languages: base.languages, timezone: base.timeZone,
      webgl_vendor: base.vendor, webgl_renderer: base.renderer, seed: base.seed,
      webrtc_mode: enabled ? "disabled" : "relay_only", do_not_track: enabled,
      canvas_noise: enabled, webgl_noise: enabled, audio_noise: enabled, client_rects_noise: enabled
    };
    const context = createContext();
    runInContext(fixtures, context);
    runInContext(template.replace("__POCKET_PROFILE__", () => JSON.stringify(profile)), context);
    installPrivacy({...base, fonts: enabled, media: enabled}, context);
    assert.deepEqual(readMeasurements(context), {
      userAgent: base.userAgent, platform: base.platform, hardwareConcurrency: base.cpu,
      deviceMemory: base.memory, screenWidth: base.width, screenHeight: base.height,
      devicePixelRatio: base.dpr, languages: base.languages, timeZone: base.timeZone,
      webglVendor: base.vendor, webglRenderer: base.renderer, webrtcMode: profile.webrtc_mode,
      doNotTrack: enabled ? "1" : null, canvasNoise: enabled, webglNoise: enabled,
      audioNoise: enabled, clientRectsNoise: enabled
    });
    assert.equal(runInContext("document.fonts.check('16px Helvetica')", context), !enabled);
    assert.equal((await runInContext("navigator.mediaDevices.enumerateDevices()", context)).length, enabled ? 0 : 1);
    runInContext('Object.defineProperty(navigator, "hardwareConcurrency", {value: 99})', context);
    assert.equal(readMeasurements(context).hardwareConcurrency, 99);
  }
  console.log("PASS pocket-core JS template + iPad observation reader: all 17 measurements for both noise modes, media/font restrictions and changed CPU.");
}
