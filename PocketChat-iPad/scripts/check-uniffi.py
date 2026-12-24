#!/usr/bin/env python3
"""Exercise the checked-in UniFFI ABI with a trusted host cdylib, Python 3.10+.

Run python scripts/check-uniffi.py [path/to/pocket_core.dll] after a host
cargo build -p pocket-core. No external network, Swift runtime or pip dependencies.
"""
import argparse
import ctypes as c
import gzip
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import re
import struct
import sys
import tempfile
import textwrap
import threading
import zipfile

ROOT = Path(__file__).resolve().parents[1]
BINDINGS = ROOT / "RustCore"


class Buffer(c.Structure):
    _fields_ = [("capacity", c.c_uint64), ("length", c.c_uint64), ("data", c.c_void_p)]


class Status(c.Structure):
    _fields_ = [("code", c.c_int8), ("error", Buffer)]


class Core:
    def __init__(self, path):
        library = c.CDLL(str(path.resolve(strict=True)))

        def bind(name, result, inputs=()):
            fn = getattr(library, name)
            fn.restype, fn.argtypes = result, inputs
            return fn

        swift = (BINDINGS / "PocketCore.swift").read_text(encoding="utf-8")
        contract = int(re.search(r"let bindings_contract_version = (\d+)", swift)[1])
        assert contract == 30 == bind("ffi_pocket_core_uniffi_contract_version", c.c_uint32)()
        checks = dict(re.findall(r"uniffi_pocket_core_checksum_func_(\w+)\(\) != (\d+)", swift))
        assert len(checks) == 31
        for name, expected in checks.items():
            assert bind("uniffi_pocket_core_checksum_func_" + name, c.c_uint16)() == int(expected), name

        status = c.POINTER(Status)
        self.alloc = bind("ffi_pocket_core_rustbuffer_alloc", Buffer, [c.c_uint64, status])
        self.free = bind("ffi_pocket_core_rustbuffer_free", None, [Buffer, status])
        types = {"RustBuffer": Buffer, "uint64_t": c.c_uint64, "int8_t": c.c_int8,
                 "int64_t": c.c_int64, "uint32_t": c.c_uint32}
        header = (BINDINGS / "PocketCoreFFI.h").read_text(encoding="utf-8")
        self.functions, self.called = {}, set()
        for result, name, args in re.findall(r"(\w+) uniffi_pocket_core_fn_func_(\w+)\((.*?)RustCallStatus", header):
            inputs = [types[arg.split()[0]] for arg in args.split(",") if arg.strip()]
            self.functions[name] = bind("uniffi_pocket_core_fn_func_" + name, types[result], inputs + [status])
        assert self.functions.keys() == checks.keys()
        print(f"PASS UniFFI contract {contract}, {len(checks)} Swift checksums and C exports")

    def lower(self, value):
        # Rust takes ownership of every input. Use its allocator for each call.
        status = Status()
        buf = self.alloc(len(value), c.byref(status))
        assert status.code == 0 and buf.capacity >= len(value)
        c.memmove(buf.data, value, len(value))
        buf.length = len(value)
        return buf

    def lift(self, buf):
        data = c.string_at(buf.data, buf.length)
        status = Status()
        self.free(buf, c.byref(status))
        assert status.code == 0
        return data

    def __call__(self, name, *args, error=None):
        fn = self.functions[name]
        status = Status()
        values = [self.lower(v) if typ is Buffer else v for typ, v in zip(fn.argtypes[:-1], args, strict=True)]
        result = fn(*values, c.byref(status))
        self.called.add(name)
        if status.code:
            detail = self.lift(status.error)
            assert status.code == 1 and error and detail[:4] == u32(error), (name, detail)
            return
        data = self.lift(result) if fn.restype is Buffer else result
        assert error is None, f"{name} accepted invalid input"
        return data


# Strings use raw UTF-8 at the ABI boundary. Data, sequences and embedded
# strings use a big-endian 32-bit length prefix.
def u32(value):
    return struct.pack(">I", value)


def prefixed(data):
    return u32(len(data)) + data


def memory(call):
    modules = (b"subscription", b"fingerprint", b"vault", b"adblock", b"memory_store",
               b"routing", b"transfer", b"cookie_engine")
    assert call("core_version") == prefixed(b"0.2.0") + u32(len(modules)) + b"".join(map(prefixed, modules))
    with tempfile.TemporaryDirectory() as folder:
        db = str(Path(folder) / "test.sqlite3").encode()
        fields = [b"i", b"e", b"note", b"Pocket", b"", "留白记忆搜索".encode(), b""]
        item = b"".join(map(prefixed, fields)) + struct.pack(">q?", 1700000000, True)
        assert call("memory_upsert_item", db, item) == 1
        for query in ("记忆", "白记忆 pocket", "Pocket"):
            assert call("memory_search", db, b"\0", b"\1" + prefixed(b"note"), query.encode(), 5) == u32(1) + item
        assert call("memory_stats", db, b"\0")[:8] == struct.pack(">Q", 1)
        assert call("memory_delete_item", db, b"i") == 1
        assert call("memory_search", db, b"\0", b"\0", b"Pocket", 5) == u32(0)
    print("PASS Core 0.2.0, 8 modules, SQLite FTS5 CJK + English, stats and deletion")


def routing(call):
    assert call("classify_node_region", b"Tokyo", b"") == prefixed(b"JP") + prefixed("日本".encode())
    candidates = b'[{"name":"US"},{"name":"Tokyo","verified":true}]'
    assert call("rank_proxy_candidates", candidates, b"\0")[:8] == u32(2) + u32(1)
    assert call("evaluate_dns_leak_risk", u32(0), 1, 0, b"\1"+prefixed(b"JP"),
                b"\1"+prefixed(b"US")).startswith(prefixed(b"leak"))
    assert call("sanitize_diagnostic_text", b"192.0.2.1 token=sample") == b"[REDACTED] token=[REDACTED]"
    probes = [
        b"Cookie: session=private-one; foo=private-two\r\n\tprivate-folded",
        b"Authorization: Bearer private-three",
        b"https://" + b"private-user:private-pass@node.example.org/sub/private-link",
        b'{"apiKey":"private value","pwd":"private-four"}',
        b"secret: |\n  private-five\n  private-six",
        b"[2001:db8::8]:80 ::ffff:192.0.2.10 203.0.113.48:443",
    ]
    for probe in probes:
        safe = call("sanitize_diagnostic_text", probe)
        assert b"[REDACTED]" in safe and not any(token in safe for token in
                                                (b"private", b"db8", b"192.0.", b"203.0.", b"ffff"))
    print("PASS region, ranking, DNS assessment and redaction")


def cookies(call):
    origin = b"https://example.org"
    assert call("vault_origin_matches", origin, origin + b":443/path") == 1
    assert call("vault_origin_matches", origin, origin + b":444/path") == 0
    assert call("vault_origin_matches", origin, origin + b".example.net") == 0
    cookie = call("parse_set_cookie_header", b"name=value; Path=/; Secure", origin, 1)
    call("parse_set_cookie_header", b"name=value; Domain=example.net", origin, 1, error=9)
    jar = b'[{"name":"name","value":"value","domain":"example.org","path":"/","secure":true}]'
    assert call("filter_cookies_for_url", jar, origin, 1) == u32(1) + cookie
    assert call("filter_cookies_for_url", jar, b"http://example.org", 1) == u32(0)
    assert call("merge_cookie_sets", jar, jar, 10) == u32(1) + cookie
    print("PASS strict origin, Set-Cookie validation, secure scope and merge")


def transfer(call):
    assert call("plan_download_ranges", 8, 4, b"[[0,3]]") == u32(1) + struct.pack(">QQ", 4, 7)
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "test.zip"
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("data", b"x" * 262144)
            info = archive.getinfo("data")
        manifest = json.dumps([dict(name=info.filename, crc32=info.CRC, compressedSize=info.compress_size,
                                    uncompressedSize=info.file_size, method=info.compress_type)]).encode()
        assert call("plan_zip_reuse", str(path).encode(), manifest)[:4] == u32(1)
        assert call("sha256_file_hex", str(path).encode()) == hashlib.sha256(path.read_bytes()).hexdigest().encode()
    print("PASS byte ranges, ZIP reuse plan and file digest")


def subscriptions(call):
    link = b"https://example.org/Office.YML?Token=A%2fb+#copy"
    assert call("extract_single_subscription_url", b"Link: <" + link + b">") == b"\1" + prefixed(link)
    assert call("extract_single_subscription_url", b'{"url":"' + link + b'"}') == b"\0"
    assert call("normalize_subscription_url", b"HTTPS" + link[5:]) == link
    assert call("default_subscription_name", link) == b"Office"
    call("normalize_subscription_url", b"https://user@example.org/feed", error=1)
    call("parse_clash_yaml", prefixed(b"proxies: [{name: A, type: http}]"), error=13)

    source = (ROOT / "Tests/PocketBrowserCoreTests/ProxyTests.swift").read_text(encoding="utf-8")
    fixtures = re.findall(r'let (?:document|inline) = """\n(.*?)\n *"""', source, re.S)
    feeds = [textwrap.dedent(fixture).encode() for fixture in fixtures]
    for feed, count in zip(feeds, [4, 2, 4, 1], strict=True):
        assert call("parse_clash_yaml", prefixed(feed))[:4] == u32(count)

    class Feed(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path == "/redirect":
                self.send_response(302)
                self.send_header("Location", "/yaml")
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/yaml")
            self.send_header("Content-Encoding", "gzip")
            self.end_headers()
            self.wfile.write(gzip.compress(feeds[0]))

    with http.server.HTTPServer(("127.0.0.1", 0), Feed) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        url = f"http://127.0.0.1:{server.server_port}/redirect".encode()
        try:
            assert call("fetch_subscription", url, 5000, 16 << 20) == prefixed(feeds[0])
            call("fetch_subscription", url, 5000, 10, error=8)
            call("fetch_subscription", url, 0, 4096, error=2)
        finally:
            server.shutdown()
            worker.join()
    print("PASS subscription URLs, 4 XCTest YAML fixtures, loopback redirect + gzip, limits and timeout")


def vault(call):
    # Independent Node.js test vector from pocket-core/src/vault.rs.
    vector = (b"PCENV.v2.AAECAwQFBgcICQoLDA0ODw.EBESExQVFhcYGRob."
              b"EON0eJ9l9oKlRbgcDqWQW_mCtWAnmuDXr7Fpe0EbNoQv0wZuTqBzjZEh")
    password = "demo-短语".encode()
    assert call("open_environment_bundle", vector, password) == b'{"host":"sub.example.com"}'
    tests = (ROOT / "Tests/PocketBrowserCoreTests/EnvironmentArchiveTests.swift").read_bytes()
    kotlin = re.search(rb'let kotlinFixture = "([^"]+)"', tests)[1]
    bundle = (ROOT / "scripts/fixtures/environment-v2.json").read_text(encoding="utf-8").strip().encode()
    assert call("open_environment_bundle", kotlin, password) == bundle
    sealed = call("seal_environment_bundle", bundle, password)
    assert sealed.startswith(b"PCENV.v2.") and sealed != call("seal_environment_bundle", bundle, password)
    assert call("open_environment_bundle", sealed, password) == bundle
    call("open_environment_bundle", sealed, b"wrong", error=7)
    call("open_environment_bundle", vector.replace(b".EON", b".FON"), password, error=7)
    call("seal_environment_bundle", bundle, b"", error=3)

    for seconds, code in [(59, b"287082"), (1111111109, b"081804"), (1111111111, b"050471"),
                          (1234567890, b"005924"), (2000000000, b"279037"), (20000000000, b"353130")]:
        token = call("generate_totp", b"GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", seconds)
        assert token == prefixed(code) + u32(30 - seconds % 30)
    cookies = b"# Netscape HTTP Cookie File\n#HttpOnly_.example.org\tTRUE\t/\tTRUE\t2000000000\ttest\tabc\n"
    encoded = call("cookies_netscape_to_json", cookies)
    assert json.loads(encoded)[0]["http_only"] is True
    assert call("cookies_json_to_netscape", encoded) == cookies
    print("PASS PCENV.v2 vector, randomized round trip, rejected wrong/empty password + tamper, 6 RFC 6238 cases, cookies")


def fingerprint(call):
    def check(profile, sample):
        report = io.BytesIO(call("evaluate_self_check", profile, sample))
        assert report.read(4) == u32(17)
        results = {}
        for _ in range(17):
            field, state, message = [report.read(int.from_bytes(report.read(4), "big")) for _ in range(3)]
            assert field and message
            results[field] = state
        assert len(results) == 17 and not report.read()
        return results

    for preset in range(1, 5):
        args = (u32(preset), 2**64 - 1)
        profile = call("generate_random_profile", *args)
        assert profile == call("generate_random_profile", *args)
        js = call("compile_injection_script", profile)
        assert b"getImageData" in js and b"__POCKET_PROFILE__" not in js
        literal = js.rstrip().rsplit(b"})(", 1)[1].removesuffix(b");")
        observed = json.loads(literal)
        assert set(check(profile, literal).values()) == {b"pass"}
        partial = json.dumps({"platform": observed["platform"], "timezone": "invalid"}).encode()
        result = check(profile, partial)
        assert result[b"platform"] == b"pass" and result[b"timezone"] == b"fail"
        assert list(result.values()).count(b"warn") == 15
    print("PASS 4 deterministic presets, JS compilation and 17 checks per preset on synthetic observations")


def rules(call):
    allow = u32(1) + prefixed(b"example.org")
    entries = json.loads(call("compile_webkit_content_rules", allow))
    assert len(entries) == len({rule["trigger"]["url-filter"] for rule in entries}) == 62
    assert all(r["action"]["type"] == "block" and r["trigger"]["unless-domain"] == ["*example.org"] for r in entries)
    target = b"https://ads.example.com/banner"
    assert call("should_block_request", target, b"example.com", allow) == 1
    assert call("should_block_request", target, b"news.example.org", allow) == 0
    print("PASS 62 WebKit JSON rules, request blocking and subdomain exception")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Run without -O to enable assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    core = Path(os.environ.get("POCKET_CORE_DIR", ROOT.parent / "pocket-core"))
    filename = {"win32": "pocket_core.dll", "darwin": "libpocket_core.dylib"}.get(sys.platform, "libpocket_core.so")
    parser.add_argument("library", type=Path, nargs="?", default=core / "target/debug" / filename)
    api = Core(parser.parse_args().library)
    for test in (memory, routing, cookies, transfer, subscriptions, vault, fingerprint, rules):
        test(api)
    assert api.called == api.functions.keys()
    print(f"PASS all {len(api.called)} host ABI calls. Xcode, Swift and WebKit execution require Apple platform tests.")
