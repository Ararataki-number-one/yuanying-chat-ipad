// Install once in each document's page world. No network or storage access.
((p) => {
  'use strict';
  const w = globalThis;

  // Some browser builds expose individual properties as non-configurable.
  function define(target, key, descriptor) {
    if (!target) return;
    try {
      const own = Object.getOwnPropertyDescriptor(target, key);
      Object.defineProperty(target, key, {
        configurable: true, enumerable: own ? own.enumerable : true, ...descriptor
      });
    } catch (_) { /* Leave read-only host descriptors available to the probe. */ }
  }
  function expose(target, key, value) {
    define(target, key, { get: () => value });
  }
  function patch(target, key, apply) {
    if (!target || typeof target[key] !== 'function') return;
    define(target, key, { writable: true, value: new Proxy(target[key], { apply }) });
  }

  const nav = w.Navigator?.prototype || w.navigator;
  const display = w.Screen?.prototype || w.screen;
  expose(nav, 'userAgent', p.user_agent);
  expose(nav, 'platform', p.platform);
  expose(nav, 'hardwareConcurrency', p.hardware_concurrency);
  expose(nav, 'deviceMemory', p.device_memory_gb);
  expose(nav, 'language', p.languages[0]);
  expose(nav, 'languages', Object.freeze(p.languages));
  expose(nav, 'doNotTrack', p.do_not_track ? '1' : null);
  expose(w, 'doNotTrack', p.do_not_track ? '1' : null);
  expose(display, 'width', p.screen_width);
  expose(display, 'height', p.screen_height);
  expose(display, 'availWidth', p.screen_width);
  expose(display, 'availHeight', p.screen_height);
  expose(w, 'devicePixelRatio', p.device_pixel_ratio);

  // Preserve explicitly requested locales and time zones.
  function installTimeZone() {
    const DTF = w.Intl?.DateTimeFormat;
    if (!DTF) return;
    let clock;
    try {
      new DTF(p.languages);
      clock = new DTF('en-US-u-ca-gregory-nu-latn', {
        timeZone: p.timezone, hourCycle: 'h23', year: 'numeric',
        month: 'numeric', day: 'numeric', hour: 'numeric', minute: 'numeric'
      });
    } catch (_) { return; }
    function withZone([locales = p.languages, options = {}]) {
      if (options === null || options.timeZone !== undefined) return [locales, options];
      const override = Object.create(Object(options));
      Object.defineProperty(override, 'timeZone', { value: p.timezone });
      return [locales, override];
    }
    define(w.Intl, 'DateTimeFormat', { writable: true, value: new Proxy(DTF, {
      apply: (fn, self, args) => Reflect.apply(fn, self, withZone(args)),
      construct: (fn, args, ctor) => Reflect.construct(fn, withZone(args), ctor)
    }) });
    for (const method of ['toLocaleDateString', 'toLocaleTimeString', 'toLocaleString']) {
      patch(Date.prototype, method, (fn, self, args) => Reflect.apply(fn, self, withZone(args)));
    }
    const timeOf = Date.prototype.getTime;
    function offsetAt(time) {
      if (!Number.isFinite(time)) return NaN;
      const parts = {};
      for (const part of clock.formatToParts(time)) parts[part.type] = Number(part.value);
      const local = new Date(0);
      local.setUTCFullYear(parts.year, parts.month - 1, parts.day);
      local.setUTCHours(parts.hour, parts.minute);
      return Math.floor(time / 60000) - local.getTime() / 60000;
    }
    patch(Date.prototype, 'getTimezoneOffset', (_, self) => offsetAt(timeOf.call(self)));
    // Local read APIs should agree across midnight and daylight-saving transitions.
    for (const name of ['FullYear', 'Month', 'Date', 'Day', 'Hours', 'Minutes', 'Seconds']) {
      const readUTC = Date.prototype['getUTC' + name];
      patch(Date.prototype, 'get' + name, (_, self) => {
        const time = timeOf.call(self);
        return readUTC.call(new Date(time - offsetAt(time) * 60000));
      });
    }
    const utcString = Date.prototype.toUTCString;
    const two = n => String(n).padStart(2, '0');
    for (const name of ['toString', 'toDateString', 'toTimeString']) {
      patch(Date.prototype, name, (_, self) => {
        const time = timeOf.call(self);
        if (!Number.isFinite(time)) return 'Invalid Date';
        const offset = offsetAt(time);
        const wallTime = new Date(time - offset * 60000);
        const [weekday, day, month, year, hms] = utcString.call(wallTime).split(' ');
        const date = [weekday.slice(0, 3), month, day, year].join(' ');
        const minutes = Math.abs(offset);
        const zone = (offset > 0 ? '-' : '+') + two(Math.floor(minutes / 60)) + two(minutes % 60);
        const value = hms + ' GMT' + zone;
        if (name === 'toDateString') return date;
        if (name === 'toTimeString') return value;
        return date + ' ' + value;
      });
    }
  }
  installTimeZone();

  function installWebRTC() {
    if (p.webrtc_mode === 'default') return;
    const constructors = new Map();
    const relay = options => ({ ...options, iceTransportPolicy: 'relay' });
    for (const key of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'mozRTCPeerConnection']) {
      const ctor = w[key];
      if (typeof ctor !== 'function') continue;
      if (p.webrtc_mode === 'disabled') {
        define(w, key, { value: undefined, writable: false });
        continue;
      }
      if (!constructors.has(ctor)) {
        patch(ctor.prototype, 'setConfiguration', (fn, self, args) =>
          Reflect.apply(fn, self, [relay(args[0])]));
        constructors.set(ctor, new Proxy(ctor, {
          construct(fn, args, target) {
            args[0] = relay(args[0]);
            return Reflect.construct(fn, args, target);
          }
        }));
      }
      define(w, key, { value: constructors.get(ctor), writable: true });
    }
  }
  installWebRTC();

  // Stateless, domain-separated noise. Re-reading a surface does not advance a PRNG.
  function jitter(domain, index) {
    let x = p.seed ^ domain ^ Math.imul(index, 0x9e3779b1);
    x = Math.imul(x ^ (x >>> 16), 0x7feb352d);
    x = Math.imul(x ^ (x >>> 15), 0x846ca68b);
    return ((x ^ (x >>> 16)) >>> 0) / 4294967296 - 0.5;
  }
  // Perturb one color component per 64 pixels, never the alpha channel.
  function maskPixels(bytes, start, count, domain) {
    if (!bytes || count <= 0 || start < 0 || start + count * 4 > bytes.length) return;
    for (let i = 0; i < count; i += 64) {
      const channel = Math.floor((jitter(domain, i) + 0.5) * 3);
      bytes[start + i * 4 + channel] ^= 1;
    }
  }
  if (p.canvas_noise) {
    const contexts = new Set([w.CanvasRenderingContext2D, w.OffscreenCanvasRenderingContext2D]);
    for (const Context of contexts) {
      patch(Context?.prototype, 'getImageData', (fn, self, args) => {
        const image = Reflect.apply(fn, self, args);
        if (image.data.BYTES_PER_ELEMENT === 1)
          maskPixels(image.data, 0, image.width * image.height, 1);
        return image;
      });
    }
    // Export a temporary copy, preserving the source pixels and origin checks.
    function maskedCopy(canvas, offscreen) {
      const { width, height } = canvas;
      if (!width || !height) return canvas;
      const copy = offscreen ? new w.OffscreenCanvas(width, height) : w.document.createElement('canvas');
      if (!offscreen) {
        copy.width = width;
        copy.height = height;
      }
      const ctx = copy.getContext('2d');
      if (!ctx) return canvas;
      ctx.drawImage(canvas, 0, 0);
      // The getImageData wrapper above applies the same mask as direct readback.
      ctx.putImageData(ctx.getImageData(0, 0, width, height), 0, 0);
      return copy;
    }
    for (const key of ['toDataURL', 'toBlob']) {
      patch(w.HTMLCanvasElement?.prototype, key, (fn, self, args) =>
        Reflect.apply(fn, maskedCopy(self, false), args));
    }
    patch(w.OffscreenCanvas?.prototype, 'convertToBlob', (fn, self, args) => {
      try { return Reflect.apply(fn, maskedCopy(self, true), args); }
      catch (error) { return Promise.reject(error); }
    });
  }

  for (const GL of new Set([w.WebGLRenderingContext, w.WebGL2RenderingContext])) {
    patch(GL?.prototype, 'getParameter', (fn, self, args) => {
      switch (args[0]) {
        case 0x1f00: case 0x9245: return p.webgl_vendor;
        case 0x1f01: case 0x9246: return p.webgl_renderer;
        default: return Reflect.apply(fn, self, args);
      }
    });
    if (!p.webgl_noise) continue;
    patch(GL?.prototype, 'readPixels', (fn, self, args) => {
      const result = Reflect.apply(fn, self, args);
      const [, , width, height, format, type, output, offset = 0] = args;
      // Only contiguous RGBA8 reads. Never touch pixel buffer offsets or row padding.
      if (format !== 0x1908 || type !== 0x1401 || !(output instanceof Uint8Array) ||
          width <= 0 || height <= 0 || !Number.isInteger(offset)) return result;
      if (self.getParameter(self.PACK_ALIGNMENT) === 8 && width % 2 !== 0) return result;
      if (self.PACK_ROW_LENGTH !== undefined && (self.getParameter(self.PACK_ROW_LENGTH) ||
          self.getParameter(self.PACK_SKIP_PIXELS) || self.getParameter(self.PACK_SKIP_ROWS))) return result;
      maskPixels(output, offset, width * height, 2);
      return result;
    });
  }

  if (p.audio_noise) {
    const seen = new WeakSet();
    function maskAudio(data, domain, length = data.length) {
      for (let i = 0; i < length; i += 83) {
        if (Number.isFinite(data[i])) data[i] += jitter(domain, i) * 1e-6;
      }
    }
    const buffer = w.AudioBuffer?.prototype;
    patch(buffer, 'getChannelData', (fn, self, args) => {
      // Preserve the live Float32Array used by audio writers. Apply noise only once.
      const channel = Reflect.apply(fn, self, args);
      if (!seen.has(channel)) {
        maskAudio(channel, 3);
        seen.add(channel);
      }
      return channel;
    });
    patch(buffer, 'copyFromChannel', (fn, self, args) => {
      self.getChannelData(args[1]);
      return Reflect.apply(fn, self, args);
    });
    for (const method of ['getFloatFrequencyData', 'getFloatTimeDomainData']) {
      patch(w.AnalyserNode?.prototype, method, (fn, self, args) => {
        const result = Reflect.apply(fn, self, args);
        const size = method === 'getFloatFrequencyData' ? self.frequencyBinCount : self.fftSize;
        maskAudio(args[0], 4, Math.min(size, args[0].length));
        return result;
      });
    }
  }

  if (p.client_rects_noise) {
    // DOMRect snapshots are detached from layout. Preserve DOMRectList.item and iterators.
    function shift(rect) {
      if (!rect || (!rect.width && !rect.height)) return;
      try {
        rect.x += jitter(5, 0) / 128;
        rect.y += jitter(5, 1) / 128;
      } catch (_) { /* Older engines may expose read-only rectangles. */ }
    }
    for (const cls of [w.Element, w.Range]) {
      patch(cls?.prototype, 'getBoundingClientRect', (fn, self, args) => {
        const rect = Reflect.apply(fn, self, args);
        shift(rect);
        return rect;
      });
      patch(cls?.prototype, 'getClientRects', (fn, self, args) => {
        const rects = Reflect.apply(fn, self, args);
        for (let i = 0; i < rects.length; i++) shift(rects[i]);
        return rects;
      });
    }
  }
})(__POCKET_PROFILE__);
