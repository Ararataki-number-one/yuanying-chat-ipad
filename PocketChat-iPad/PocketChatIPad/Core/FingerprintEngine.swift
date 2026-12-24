import Foundation
import WebKit

struct ProbeResult: Decodable, Identifiable, Sendable {
    let name: String
    let passed: Bool
    let detail: String
    let status: String?
    var id: String { name }
}

@MainActor
enum FingerprintEngine {
    #if canImport(PocketCoreFFI)
    static let probeCount = 17
    private static let labels = [
        "user_agent": "User-Agent", "platform": "平台", "hardware_concurrency": "CPU",
        "device_memory_gb": "内存 (GB)", "screen_width": "屏幕宽度", "screen_height": "屏幕高度",
        "device_pixel_ratio": "DPR", "languages": "语言", "timezone": "时区", "webrtc_mode": "WebRTC",
        "canvas_noise": "Canvas 像素", "webgl_noise": "WebGL 像素", "webgl_vendor": "WebGL 厂商",
        "webgl_renderer": "WebGL 渲染器", "audio_noise": "音频样本",
        "client_rects_noise": "ClientRects", "do_not_track": "Do Not Track"
    ]
    #else
    static let probeCount = 19
    #endif

    static func install(_ profile: FingerprintProfile, in controller: WKUserContentController) throws {
        #if canImport(PocketCoreFFI)
        let injection = try RustCoreBridge.injection(for: profile)
        #else
        let injection = try invocation(installJS, profile: profile)
        #endif
        // Media capture and local font restrictions are iPad-specific options in both modes.
        let source = injection + "\n;(\(privacyJS))(\(profile.media), \(profile.fonts));"
        controller.addUserScript(WKUserScript(
            source: source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        ))
    }

    /// Main-frame measurements are diagnostics. Page code can modify the measured APIs.
    static func inspect(_ webView: WKWebView, profile: FingerprintProfile) async throws -> [ProbeResult] {
        let url = webView.url
        #if canImport(PocketCoreFFI)
        let source = "(\(observationJS))();"
        #else
        let source = try invocation(probeJS, profile: profile)
        #endif
        let value = try await webView.callAsyncJavaScript(
            "return " + source,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        guard url == webView.url, let response = value as? String, response.utf8.count <= 65_536 else {
            throw FingerprintProfile.InvalidSetting(message: "页面已切换或自检返回异常，请重新检测。")
        }
        #if canImport(PocketCoreFFI)
        let rows = try RustCoreBridge.evaluate(response, for: profile).map { item in
            ProbeResult(name: labels[item.field] ?? item.field, passed: item.status == "pass",
                        detail: item.message, status: item.status)
        }
        #else
        let rows = try JSONDecoder().decode([ProbeResult].self, from: Data(response.utf8))
        #endif
        // The page can tamper with both labels and values. Redact before storing results
        // so the inspector and fingerprint panel cannot expose raw diagnostic text.
        let sanitized = rows.map { row in
            ProbeResult(name: RustCoreBridge.sanitizeDiagnosticText(raw: row.name), passed: row.passed,
                        detail: RustCoreBridge.sanitizeDiagnosticText(raw: row.detail), status: row.status)
        }
        guard sanitized.count == probeCount, Set(sanitized.map(\.id)).count == sanitized.count else {
            throw FingerprintProfile.InvalidSetting(message: "网页返回的自检结果不完整。")
        }
        return sanitized
    }

    private static let privacyJS = #"""
    (media, fonts) => {
        const define = (target, key, descriptor) => {
            try { Object.defineProperty(target, key, {configurable: true, ...descriptor}); }
            catch { /* Read-only host property. */ }
        };
        const override = (target, key, value) => define(target, key, {get: () => value});
        if (media) {
            const devices = navigator.mediaDevices;
            if (devices) {
                override(devices, 'enumerateDevices', async () => []);
                override(devices, 'getUserMedia', async () => {
                    throw new DOMException('Media disabled', 'NotAllowedError');
                });
            }
            for (const name of ['getUserMedia', 'webkitGetUserMedia']) {
                if (name in navigator) override(Object.getPrototypeOf(navigator), name, undefined);
            }
        }
        if (fonts) {
            const generic = /(?:^|\s)(?:serif|sans-serif|monospace|system-ui|cursive|fantasy|ui-serif|ui-sans-serif|ui-monospace)$/i;
            const check = document.fonts?.check;
            if (typeof check === 'function') {
                define(document.fonts, 'check', {writable: true, value: function (...args) {
                    return generic.test(String(args[0]).trim()) && check.apply(this, args);
                }});
            }
            if ('queryLocalFonts' in window) override(window, 'queryLocalFonts', undefined);
        }
    }
    """#

    #if canImport(PocketCoreFFI)
    // Only observed values cross the page boundary. An unavailable API leaves the
    // corresponding property absent so evaluateSelfCheck can return "warn".
    private static let observationJS = #"""
    () => {
        const observed = Object.create(null);
        const read = (key, measure) => {
            try { observed[key] = measure(); } catch { /* unavailable */ }
        };
        for (const key of ['userAgent', 'platform', 'hardwareConcurrency', 'deviceMemory', 'doNotTrack']) {
            read(key, () => navigator[key]);
        }
        read('languages', () => Array.from(navigator.languages));
        read('screenWidth', () => screen.width);
        read('screenHeight', () => screen.height);
        read('devicePixelRatio', () => window.devicePixelRatio);
        read('timeZone', () => Intl.DateTimeFormat().resolvedOptions().timeZone);
        read('webrtcMode', () => {
            const Peer = window.RTCPeerConnection || window.webkitRTCPeerConnection;
            if (!Peer) return 'disabled';
            const peer = new Peer({iceServers: []});
            try {
                if (peer.getConfiguration().iceTransportPolicy !== 'relay') return 'default';
                peer.setConfiguration({iceServers: [], iceTransportPolicy: 'all'});
                return peer.getConfiguration().iceTransportPolicy === 'relay' ? 'relay_only' : 'default';
            } finally { peer.close(); }
        });
        const canvas = () => {
            const c = document.createElement('canvas');
            c.width = c.height = 1;
            return c;
        };
        read('canvasNoise', () => {
            const ctx = canvas().getContext('2d');
            ctx.fillStyle = '#808080';
            ctx.fillRect(0, 0, 1, 1);
            const rgba = ctx.getImageData(0, 0, 1, 1).data;
            return rgba[0] !== 128 || rgba[1] !== 128 || rgba[2] !== 128;
        });
        let gl;
        try { gl = canvas().getContext('webgl') || canvas().getContext('webgl2'); } catch {}
        if (gl) {
            read('webglVendor', () => gl.getParameter(0x1f00));
            read('webglRenderer', () => gl.getParameter(0x1f01));
            read('webglNoise', () => {
                gl.disable(gl.DITHER);
                gl.clearColor(.4, 0, 0, 1);
                gl.clear(gl.COLOR_BUFFER_BIT);
                const rgba = new Uint8Array(4);
                gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, rgba);
                if (rgba[3] !== 255) return undefined;
                return rgba[0] !== 102 || rgba[1] !== 0 || rgba[2] !== 0;
            });
            try { gl.getExtension('WEBGL_lose_context')?.loseContext(); } catch {}
        }
        read('audioNoise', () => {
            const buffer = new AudioBuffer({numberOfChannels: 1, length: 256, sampleRate: 44100});
            return buffer.getChannelData(0).some(sample => sample !== 0);
        });
        read('clientRectsNoise', () => {
            const element = document.createElement('div');
            element.style.cssText = 'all: initial !important;position: fixed !important;top: 0 !important;' +
                'left: 0 !important;width: 8px !important;height: 8px !important;visibility: hidden !important';
            document.documentElement.appendChild(element);
            try {
                const rect = element.getBoundingClientRect();
                if (!rect.width || !rect.height || Math.abs(rect.x) > .01 || Math.abs(rect.y) > .01) return undefined;
                return rect.x !== 0 || rect.y !== 0;
            } finally { element.remove(); }
        });
        return JSON.stringify(observed);
    }
    """#
    #else
    private static func invocation(_ program: String, profile: FingerprintProfile) throws -> String {
        try profile.validate()
        let data = try JSONEncoder().encode(profile)
        guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FingerprintProfile.InvalidSetting(message: "无法读取指纹设置。")
        }
        fields["userAgent"] = profile.userAgent
        fields["seed"] = UInt32(truncatingIfNeeded: profile.seed ^ (profile.seed >> 32))
        let payload = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        let json = String(decoding: payload, as: UTF8.self)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return "(\(program))(\(json), \(randomJS));"
    }

    // A fresh xorshift32 sequence per API and read keeps repeated reads stable.
    private static let randomJS = #"""
    (seed, domain) => {
        let x = (seed ^ Math.imul(domain, 0x9e3779b9)) >>> 0 || 1;
        return () => {
            x ^= x << 13;
            x ^= x >>> 17;
            x ^= x << 5;
            return (x >>> 0) / 4294967296;
        };
    }
    """#

    private static let installJS = #"""
    (p, random) => {
        'use strict';
        function define(target, key, descriptor) {
            if (!target) return;
            try { Object.defineProperty(target, key, {configurable: true, ...descriptor}); }
            catch { /* Some WebKit properties are read-only. The probe reports the mismatch. */ }
        }
        const override = (target, key, value) => define(target, key, {get: () => value});
        function wrap(target, key, handler) {
            const original = target?.[key];
            if (typeof original !== 'function') return;
            define(target, key, {writable: true, value: function (...args) {
                return handler.call(this, original, args);
            }});
        }

        const nav = Object.getPrototypeOf(navigator);
        for (const [key, value] of Object.entries({
            userAgent: p.userAgent, platform: p.platform, hardwareConcurrency: p.cpu,
            deviceMemory: p.memory, language: p.languages[0], languages: Object.freeze([...p.languages]),
            doNotTrack: p.dnt ? '1' : null
        })) override(nav, key, value);
        for (const key of ['width', 'height']) {
            override(screen, key, p[key]);
            override(screen, key === 'width' ? 'availWidth' : 'availHeight', p[key]);
        }
        override(window, 'devicePixelRatio', p.dpr);

        // Preserve explicit application time zones, including UTC. Use the requested zone's
        // rules at the specific date, rather than the current offset, for DST transitions.
        const originalFormat = Intl.DateTimeFormat;
        let defaultLocale;
        try { defaultLocale = Intl.getCanonicalLocales(p.languages[0])[0]; }
        catch { defaultLocale = undefined; }
        const localized = args => {
            const [locale, options] = args;
            if (options === null || options?.timeZone !== undefined) return args;
            return [locale ?? defaultLocale, Object.create(options ?? {}, {
                timeZone: {value: p.timeZone, enumerable: true}
            })];
        };
        define(Intl, 'DateTimeFormat', {writable: true, value: new Proxy(originalFormat, {
            construct: (target, args, type) => Reflect.construct(target, localized(args), type),
            apply: (target, receiver, args) => Reflect.apply(target, receiver, localized(args))
        })});
        for (const key of ['toLocaleString', 'toLocaleTimeString', 'toLocaleDateString']) {
            wrap(Date.prototype, key, function (fn, args) { return fn.apply(this, localized(args)); });
        }
        try {
            const clock = new originalFormat('en-US', {
                timeZone: p.timeZone, hourCycle: 'h23', year: 'numeric', month: 'numeric',
                day: 'numeric', hour: 'numeric', minute: 'numeric', second: 'numeric'
            });
            wrap(Date.prototype, 'getTimezoneOffset', function () {
                if (!Number.isFinite(this.getTime())) return NaN;
                const t = Object.fromEntries(clock.formatToParts(this).map(x => [x.type, +x.value]));
                const local = Date.UTC(t.year, t.month - 1, t.day, t.hour, t.minute, t.second, this.getUTCMilliseconds());
                return (this.getTime() - local) / 60000;
            });
        } catch { /* The system ICU database may differ from JavaScriptCore. */ }

        // Force relay for both the initial connection and subsequent reconfiguration.
        // TURN protects candidate disclosure to peers. It is not a system VPN.
        const relay = config => ({...config, iceTransportPolicy: 'relay'});
        const patched = new Set();
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
            const peer = window[name];
            if (!peer) continue;
            if (p.rtc !== 'relay') {
                override(window, name, undefined);
                continue;
            }
            if (!patched.has(peer.prototype)) {
                patchPeer(peer.prototype);
                patched.add(peer.prototype);
            }
            try {
                const replacement = new Proxy(peer, {
                    construct: (type, args, subclass) => Reflect.construct(type, [relay(args[0])], subclass)
                });
                override(peer.prototype, 'constructor', replacement);
                override(window, name, replacement);
            } catch { override(window, name, undefined); }
        }
        function patchPeer(proto) {
            wrap(proto, 'setConfiguration', function (fn, args) {
                return fn.call(this, relay(args[0]));
            });
        }

        function pixels(bytes, domain, start = 0, length = bytes.length) {
            if (!bytes || bytes.BYTES_PER_ELEMENT !== 1 || start < 0 || start + length > bytes.length) return;
            const next = random(p.seed, domain);
            for (let i = start; i + 3 < start + length; i += 128) {
                const step = next() < .5 ? -1 : 1;
                bytes[i] = bytes[i] === 0 ? 1 : bytes[i] === 255 ? 254 : bytes[i] + step;
            }
        }
        if (p.canvas) {
            const proto = window.CanvasRenderingContext2D?.prototype;
            const read = proto?.getImageData;
            wrap(proto, 'getImageData', function (fn, args) {
                const image = fn.apply(this, args);
                pixels(image.data, 1);
                return image;
            });
            // Encode a private copy. Avoid modifying application pixels or encoding a tainted canvas.
            for (const key of ['toDataURL', 'toBlob']) {
                wrap(window.HTMLCanvasElement?.prototype, key, function (fn, args) {
                    if (!this.width || !this.height) return fn.apply(this, args);
                    const clone = document.createElement('canvas');
                    clone.width = this.width;
                    clone.height = this.height;
                    const context = clone.getContext('2d');
                    if (!context) throw new DOMException('Canvas memory limit', 'InvalidStateError');
                    context.drawImage(this, 0, 0);
                    const image = read.call(context, 0, 0, clone.width, clone.height);
                    pixels(image.data, 1);
                    context.putImageData(image, 0, 0);
                    return fn.apply(clone, args);
                });
            }
        }
        for (const type of [window.WebGLRenderingContext, window.WebGL2RenderingContext]) {
            wrap(type?.prototype, 'getParameter', function (fn, args) {
                if (args[0] === 0x9245) return p.vendor;
                if (args[0] === 0x9246) return p.renderer;
                return fn.apply(this, args);
            });
            if (p.webGL) wrap(type?.prototype, 'readPixels', function (fn, args) {
                const result = fn.apply(this, args);
                const [, , width, height, format, dataType, target, offset = 0] = args;
                if (target && format === this.RGBA && dataType === this.UNSIGNED_BYTE && width > 0 && height > 0) {
                    pixels(target, 2, offset, 4 * width * height);
                }
                return result;
            });
        }
        if (p.audio) {
            // Keep getChannelData's writable view. Skip silence and never accumulate noise.
            const visited = new WeakSet();
            const sample = random(p.seed, 3)() < .5 ? -1e-7 : 1e-7;
            const protect = array => {
                if (!array || visited.has(array)) return;
                const at = array.findIndex(v => v !== 0);
                if (at < 0) return;
                array[at] += sample;
                visited.add(array);
            };
            const proto = window.AudioBuffer?.prototype;
            wrap(proto, 'getChannelData', function (fn, args) {
                const array = fn.apply(this, args);
                protect(array);
                return array;
            });
            wrap(proto, 'copyFromChannel', function (fn, args) {
                this.getChannelData(args[1]);
                return fn.apply(this, args);
            });
            for (const key of ['getFloatFrequencyData', 'getFloatTimeDomainData']) {
                wrap(window.AnalyserNode?.prototype, key, function (fn, args) {
                    const result = fn.apply(this, args);
                    if (Number.isFinite(args[0][0])) args[0][0] += sample;
                    return result;
                });
            }
        }
        if (p.rects) {
            const dx = (random(p.seed, 4)() + 1) / 8192;
            for (const proto of [Element.prototype, Range.prototype]) {
                wrap(proto, 'getBoundingClientRect', function (fn, args) {
                    const rect = fn.apply(this, args);
                    rect.x += dx;
                    rect.y -= dx;
                    return rect;
                });
                wrap(proto, 'getClientRects', function (fn, args) {
                    const list = fn.apply(this, args);
                    for (let i = 0; i < list.length; i++) {
                        list[i].x += dx;
                        list[i].y -= dx;
                    }
                    return list;
                });
            }
        }
    }
    """#

    private static let probeJS = #"""
    async (p, random) => {
        const results = [];
        function verify(name, expected, read, summary) {
            try {
                const value = read();
                const passed = value === expected;
                const actual = String(value).slice(0, 256);
                results.push({name, passed, detail: passed ? (summary || actual) : actual + ' · 预期 ' + String(expected).slice(0, 256)});
            } catch {
                results.push({name, passed: false, detail: '当前页面无法测量'});
            }
        }
        verify('User-Agent', p.userAgent, () => navigator.userAgent);
        verify('平台', p.platform, () => navigator.platform);
        verify('CPU', p.cpu, () => navigator.hardwareConcurrency);
        verify('内存 (GB)', p.memory, () => navigator.deviceMemory);
        verify('语言', p.languages.join(', '), () =>
            navigator.language === navigator.languages[0] ? navigator.languages.join(', ') : navigator.language);
        verify('屏幕', p.width + ' × ' + p.height, () => screen.width + ' × ' + screen.height);
        verify('DPR', p.dpr, () => window.devicePixelRatio);
        verify('时区', true, () =>
            Intl.DateTimeFormat().resolvedOptions().timeZone ===
            Intl.DateTimeFormat('en', {timeZone: p.timeZone}).resolvedOptions().timeZone, p.timeZone);
        verify('时差', true, () => {
            const dates = [new Date('2024-01-15T12:00:00Z'), new Date('2024-07-15T12:00:00Z')];
            const clock = new Intl.DateTimeFormat('en-US', {
                hourCycle: 'h23', hour: 'numeric', minute: 'numeric', year: 'numeric', month: 'numeric',
                day: 'numeric', timeZone: p.timeZone
            });
            return dates.every(d => {
                const parts = Object.fromEntries(clock.formatToParts(d).map(part => [part.type, +part.value]));
                const local = Date.UTC(parts.year, parts.month - 1, parts.day, parts.hour, parts.minute);
                return d.getTimezoneOffset() === (d.getTime() - local) / 60000;
            });
        }, '冬季和夏季偏移均符合配置');
        verify('Do Not Track', p.dnt ? '1' : null, () => navigator.doNotTrack, p.dnt ? '请求不跟踪' : '未声明');
        verify('WebRTC', p.rtc, () => {
            const Peer = window.RTCPeerConnection || window.webkitRTCPeerConnection;
            if (!Peer) return 'disabled';
            if (p.rtc !== 'relay') return '可连接';
            const peer = new Peer({iceServers: []});
            try {
                if (peer.getConfiguration().iceTransportPolicy !== 'relay') return 'all';
                peer.setConfiguration({iceServers: [], iceTransportPolicy: 'all'});
                return peer.getConfiguration().iceTransportPolicy;
            } finally { peer.close(); }
        }, p.rtc === 'relay' ? '仅允许中继候选' : '已禁用连接');
        let mediaResult = '不可用';
        try {
            const devices = navigator.mediaDevices;
            if (p.media && devices) {
                const exposed = await Promise.race([
                    devices.enumerateDevices(), new Promise(resolve => setTimeout(() => resolve(null), 1200))
                ]);
                if (Array.isArray(exposed)) mediaResult = exposed.length === 0 ? '已隐藏' : '可枚举';
            } else if (!p.media && (!devices ||
                devices.enumerateDevices === Object.getPrototypeOf(devices).enumerateDevices)) {
                mediaResult = '系统默认';
            }
        } catch { /* No access in insecure contexts. */ }
        verify('媒体设备', p.media ? '已隐藏' : '系统默认', () => mediaResult);
        verify('字体查询', p.fonts, () => {
            const list = document.fonts;
            const own = list.check !== Object.getPrototypeOf(list).check;
            if (!p.fonts) return own;
            return own && !list.check('16px "Helvetica"') && !window.queryLocalFonts;
        }, p.fonts ? '限制字体查询' : '系统默认');
        const expected = (base, enabled, domain) => enabled ? base + (random(p.seed, domain)() < .5 ? -1 : 1) : base;
        const canvas = () => {
            const c = document.createElement('canvas');
            c.width = c.height = 1;
            return c;
        };
        verify('Canvas 像素', expected(128, p.canvas, 1), () => {
            const ctx = canvas().getContext('2d');
            ctx.fillStyle = '#808080';
            ctx.fillRect(0, 0, 1, 1);
            return ctx.getImageData(0, 0, 1, 1).data[0];
        });
        let gl;
        try {
            gl = canvas().getContext('webgl') || canvas().getContext('webgl2');
            gl?.getExtension('WEBGL_debug_renderer_info');
        } catch { /* Return an unavailable row for each requested reading. */ }
        verify('WebGL 厂商', p.vendor, () => gl.getParameter(0x9245));
        verify('WebGL 渲染器', p.renderer, () => gl.getParameter(0x9246));
        verify('WebGL 像素', expected(102, p.webGL, 2), () => {
            gl.disable(gl.DITHER);
            gl.clearColor(.4, 0, 0, 1);
            gl.clear(gl.COLOR_BUFFER_BIT);
            const bytes = new Uint8Array(4);
            gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, bytes);
            return bytes[0];
        });
        try { gl?.getExtension('WEBGL_lose_context')?.loseContext(); } catch {}
        const delta = p.audio ? (random(p.seed, 3)() < .5 ? -1e-7 : 1e-7) : 0;
        verify('音频样本', Math.fround(.25 + delta), () => {
            const buffer = new AudioBuffer({numberOfChannels: 1, length: 64, sampleRate: 44100});
            buffer.copyToChannel(new Float32Array([.25]), 0);
            return buffer.getChannelData(0)[0];
        });
        const offset = p.rects ? (random(p.seed, 4)() + 1) / 8192 : 0;
        verify('ClientRects', true, () => {
            const rect = document.createElement('div').getBoundingClientRect();
            return Math.abs(rect.x - offset) < 1e-8 && Math.abs(rect.y + offset) < 1e-8;
        }, p.rects ? '位置微扰符合当前种子' : '未添加微扰');
        return JSON.stringify(results);
    }
    """#
    #endif
}
