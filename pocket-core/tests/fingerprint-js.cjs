// Optional smoke test. Run with "node tests/fingerprint-js.cjs".
// Node supplies ECMAScript and Intl. Small in-memory substitutes exercise the DOM hooks.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const template = fs.readFileSync(path.join(__dirname, '../src/fingerprint.js'), 'utf8');
const defaults = {
  user_agent: 'Synthetic Browser', platform: 'Win32', hardware_concurrency: 8,
  device_memory_gb: 8, screen_width: 1920, screen_height: 1080, device_pixel_ratio: 1,
  languages: ['en-US', 'en'], timezone: 'America/New_York', webrtc_mode: 'disabled',
  canvas_noise: true, webgl_noise: true, webgl_vendor: 'Synthetic Vendor',
  webgl_renderer: 'Synthetic Renderer', audio_noise: true, client_rects_noise: true,
  do_not_track: true, seed: 12345
};
function page(changes = {}) {
  const ctx = vm.createContext({});
  const run = source => vm.runInContext(source, ctx);
  run(`
    this.Navigator = class {};
    this.navigator = new Navigator();
    this.Screen = class {};
    this.screen = new Screen();
    this.RTCPeerConnection = class {
      constructor(options) { this.options = options; }
      setConfiguration(options) { this.options = options; }
    };
    this.webkitRTCPeerConnection = RTCPeerConnection;
    this.CanvasRenderingContext2D = class {
      constructor() { this.data = new Uint8ClampedArray(4096).fill(128); }
      drawImage(source) { this.data.set(source.ctx.data); this.tainted = source.ctx.tainted; }
      getImageData() {
        if (this.tainted) throw new Error('tainted');
        return { data: this.data.slice(), width: 32, height: 32 };
      }
      putImageData(image) { this.data.set(image.data); }
    };
    this.HTMLCanvasElement = class {
      constructor() { this.width = this.height = 32; this.ctx = new CanvasRenderingContext2D(); }
      getContext() { return this.ctx; }
      toDataURL() { return this.ctx.data.join(','); }
      toBlob(callback) { callback(this.ctx.data.join(',')); }
    };
    this.document = { createElement: () => new HTMLCanvasElement() };
    this.WebGL2RenderingContext = class {
      getParameter() { return 4; }
      readPixels(x, y, width, height, format, type, output, offset) {
        output.fill(7, offset, offset + width * height * 4);
      }
    };
    this.AudioBuffer = class {
      constructor() { this.channel = new Float32Array(1000).fill(0.5); }
      getChannelData() { return this.channel; }
      copyFromChannel(dest) { dest.set(this.channel); }
    };
    this.Element = class {
      getBoundingClientRect() { return {x: 1, y: 2, width: 3, height: 4}; }
      getClientRects() { return [{x: 1, y: 2, width: 3, height: 4}]; }
    };
    this.canvas = new HTMLCanvasElement();
    this.gl = new WebGL2RenderingContext();
    this.audio = new AudioBuffer();
    this.element = new Element();
  `);
  run(template.replace('__POCKET_PROFILE__', () => JSON.stringify({ ...defaults, ...changes })));
  return run;
}
const run = page();
assert.equal(run('navigator.userAgent'), defaults.user_agent);
assert.equal(run('navigator.hardwareConcurrency'), 8);
assert.equal(run('navigator.deviceMemory'), 8);
assert.equal(run('navigator.languages[0]'), run('navigator.language'));
assert.equal(run('navigator.doNotTrack'), '1');
assert.equal(run('screen.width'), 1920);
assert.equal(run('devicePixelRatio'), 1);
assert.equal(run('Intl.DateTimeFormat().resolvedOptions().timeZone'), 'America/New_York');
assert.equal(run("new Intl.DateTimeFormat('ja', { timeZone:'UTC' }).resolvedOptions().timeZone"), 'UTC');
assert.equal(run('new Date(Date.UTC(2026,0,1)).getTimezoneOffset()'), 300);
assert.equal(run('new Date(Date.UTC(2026,6,1)).getTimezoneOffset()'), 240);
assert.equal(run('new Date(Date.UTC(2026,0,1)).getHours()'), 19);
assert.equal(run('new Date(Date.UTC(2026,0,1)).getFullYear()'), 2025);
assert.equal(run('new Date(Date.UTC(2026,0,1)).toString()'), 'Wed Dec 31 2025 19:00:00 GMT-0500');
assert.equal(run('new Date(Date.UTC(2026,6,1)).toTimeString()'), '20:00:00 GMT-0400');
assert.equal(run('new Date(NaN).toString()'), 'Invalid Date');
assert.equal(page({ timezone: 'Asia/Kathmandu' })('new Date(Date.UTC(2026,0,1)).getMinutes()'), 45);
assert.equal(run('typeof RTCPeerConnection'), 'undefined');
assert.equal(run('typeof webkitRTCPeerConnection'), 'undefined');
const relay = page({webrtc_mode: 'relay_only'});
assert.equal(relay('this.pc = new RTCPeerConnection(); pc.options.iceTransportPolicy'), 'relay');
assert.equal(relay('pc.setConfiguration({iceTransportPolicy:"all"}); pc.options.iceTransportPolicy'), 'relay');
assert.equal(relay('new webkitRTCPeerConnection().options.iceTransportPolicy'), 'relay');
assert.equal(run('gl.getParameter(0x9245)'), 'Synthetic Vendor');
assert.equal(run('gl.getParameter(0x9246)'), 'Synthetic Renderer');
assert.equal(run('gl.getParameter(42)'), 4);
const pixels = run('this.pixels = new Uint8Array(10); gl.readPixels(0,0,1,1,0x1908,0x1401,pixels,4); pixels');
assert.deepEqual([...pixels.slice(0,4)], [0,0,0,0]);
assert.deepEqual([...pixels.slice(7)], [7,0,0]);
assert.ok(pixels.slice(4,7).includes(6));
const image = run('canvas.toDataURL()');
assert.equal(run('canvas.ctx.getImageData().data.join(",")'), image);
assert.equal(run('canvas.toBlob(x => this.encoded = x); encoded'), image);
assert.equal(run('canvas.toDataURL()'), image);
assert.equal(page()('canvas.toDataURL()'), image);
assert.notEqual(page({ seed: 42 })('canvas.toDataURL()'), image);
assert.notEqual(run('canvas.ctx.data.join(",")'), image);
assert.throws(() => run('canvas.ctx.tainted = true; canvas.toDataURL()'), /tainted/);
const samples = run('audio.getChannelData(0).join(",")');
assert.equal(run('audio.getChannelData(0).join(",")'), samples);
assert.equal(run('this.pcm = new Float32Array(1000); audio.copyFromChannel(pcm, 0); pcm.join(",")'), samples);
assert.notEqual(run('audio.getChannelData(0)[0]'), 0.5);
assert.notEqual(run('element.getBoundingClientRect().x'), 1);
assert.equal(run('element.getClientRects()[0].x'), run('element.getBoundingClientRect().x'));

const plain = page({canvas_noise:false, webgl_noise:false, audio_noise:false,
                    client_rects_noise:false, do_not_track:false, webrtc_mode:'default'});
assert.equal(plain('navigator.doNotTrack'), null);
assert.equal(plain('canvas.ctx.data.join(",")'), plain('canvas.toDataURL()'));
assert.equal(plain('audio.getChannelData(0)[0]'), 0.5);
assert.equal(plain('element.getBoundingClientRect().x'), 1);
assert.equal(plain('new RTCPeerConnection({iceTransportPolicy:"all"}).options.iceTransportPolicy'), 'all');
console.log('Fingerprint JavaScript smoke tests passed (Node VM, simulated DOM)');
