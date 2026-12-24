package local.pocketchat;

import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.zip.CRC32;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;

// javac -d target/jni-smoke tests/PocketRustCore.java
// java -cp target/jni-smoke local.pocketchat.PocketRustCore <absolute host library path>
public final class PocketRustCore {
    private static native String nativeVersion();
    private static native String nativeCleanSubscriptionUrl(String raw);
    private static native String nativeExtractSubscriptionUrls(String raw);
    private static native String nativeParseSubscriptionPayload(String text);
    private static native String nativeCompileFingerprint(String profile);
    private static native String nativeEvaluateFingerprintSelfCheck(String profile, String observed);
    private static native String nativeSealBundleV2(String json, String password);
    private static native String nativeOpenBundleV2(String bundle, String password);
    private static native String nativeGenerateTotp(String secret, long seconds);
    private static native String nativeCheckAdblockUrl(String url);
    private static native String nativeMemoryUpsert(String db, String item);
    private static native String nativeMemorySearch(String db, String env, String kind, String query, int limit);
    private static native String nativeMemoryDelete(String db, String id);
    private static native String nativeMemoryStats(String db, String env);
    private static native String nativeVaultOriginMatches(String saved, String current);
    private static native String nativeClassifyRegion(String name, String host);
    private static native String nativeRankProxyCandidates(String candidates, String preferred);
    private static native String nativeEvaluateDnsLeak(String servers, boolean proxy, boolean doh,
                                                       String exitCountry, String resolverCountry);
    private static native String nativeSanitizeDiagnostic(String raw);
    private static native String nativePlanDownloadRanges(long total, long chunk, String done);
    private static native String nativePlanZipReuse(String path, String manifest);
    private static native String nativeFilterCookiesForUrl(String input, String url, long now);
    private static native String nativeMergeCookies(String existing, String incoming, int max);

    private static void check(boolean passed) {
        if (!passed) throw new AssertionError("Direct JNI contract failed");
    }

    private static String data(String response) {
        String prefix = "{\"ok\":true,\"data\":";
        check(response != null && response.startsWith(prefix) && response.endsWith("}"));
        check(response.chars().allMatch(c -> c < 128));
        return response.substring(prefix.length(), response.length() - 1);
    }

    private static void legacy() {
        String info = data(nativeVersion());
        check(info.contains("\"version\":\"0.2.0\""));
        check(info.contains("[\"subscription\",\"fingerprint\",\"vault\",\"adblock\","
                + "\"memory_store\",\"routing\",\"transfer\",\"cookie_engine\"]"));
        String url = "https://sub.example.com/Demo.yml";
        check(data(nativeCleanSubscriptionUrl(" <" + url + "> ")).equals("\"" + url + "\""));
        check(data(nativeExtractSubscriptionUrls("feed " + url)).equals("[\"" + url + "\"]"));
        String yaml = "proxies: [{name: JP, type: http, server: sub.example.com, port: 18080}]";
        check(data(nativeParseSubscriptionPayload(yaml)).contains("\"count\":1"));
        String profile = "{\"seed\":7,\"os\":\"windows11\"}";
        check(data(nativeCompileFingerprint(profile)).contains("getImageData"));
        check(data(nativeEvaluateFingerprintSelfCheck(profile, "{\"platform\":\"Win32\"}"))
                .contains("\"score\":100"));
        String sealed = data(nativeSealBundleV2("{}", "demo"));
        check(sealed.startsWith("\"PCENV.v2."));
        check(data(nativeOpenBundleV2(sealed.substring(1, sealed.length() - 1), "demo")).equals("\"{}\""));
        check(data(nativeGenerateTotp("MZXW6", 59)).contains("\"remaining_seconds\":1"));
        check(data(nativeCheckAdblockUrl("https://ads.example.com/")).contains("\"blocked\":true"));
    }

    private static void memory() {
        String db = ":memory:";
        String item = """
                {"id":"m","env_id":"a","kind":"note","title":"\u6307\u7eb9\u6d4f\u89c8\u5668\ud83d\ude00",
                 "url":"","body":"","tags":"","updated_at":1,"pinned":true}
                """;
        check(data(nativeMemoryUpsert(db, item)).equals("true"));
        String found = data(nativeMemorySearch(db, null, "note", "\u6d4f\u89c8", 5));
        check(found.contains("\"id\":\"m\"") && found.contains("\\ud83d\\ude00"));
        check(data(nativeMemorySearch(db, "b", null, "", 5)).equals("[]"));
        check(data(nativeMemoryStats(db, "a")).contains("\"note\":1"));
        check(data(nativeMemoryDelete(db, "m")).equals("true"));
        check(data(nativeMemoryStats(db, null)).contains("\"total\":0"));
    }

    private static void routing() {
        check(data(nativeClassifyRegion("Tokyo", "sub.example.com")).contains("\"code\":\"JP\""));
        String ranked = data(nativeRankProxyCandidates("[{\"name\":\"US\"},{\"name\":\"JP\"}]", "JP"));
        check(ranked.indexOf("\"JP\"") >= 0 && ranked.indexOf("\"JP\"") < ranked.indexOf("\"US\""));
        check(data(nativeEvaluateDnsLeak("[\"203.0.113.48\"]", true, false, "JP", "US"))
                .contains("\"verdict\":\"leak\""));
        String cleaned = data(nativeSanitizeDiagnostic("127.0.0.1 203.0.113.48 token=demo"));
        check(cleaned.contains("127.0.0.1") && !cleaned.contains("203.0.113.48") && !cleaned.contains("demo"));
    }

    private static void transfer() throws Exception {
        check(data(nativePlanDownloadRanges(10, 4, "[[2,5]]")).equals("[[0,1],[6,9]]"));
        check(nativePlanDownloadRanges(-1, 4, "[]").equals("{\"ok\":false,\"error\":\"invalid_input\"}"));
        var file = Files.createTempFile("pocket-jni-", ".zip");
        try {
            byte[] payload = new byte[262144];
            var crc = new CRC32();
            crc.update(payload);
            try (var zip = new ZipOutputStream(Files.newOutputStream(file))) {
                var member = new ZipEntry("data.bin");
                member.setMethod(ZipEntry.STORED);
                member.setSize(payload.length);
                member.setCrc(crc.getValue());
                zip.putNextEntry(member);
                zip.write(payload);
            }
            String manifest = """
                    [{"name":"data.bin","crc32":%d,"compression_method":0,
                      "compressed_size":262144,"uncompressed_size":262144}]
                    """.formatted(crc.getValue());
            check(data(nativePlanZipReuse(file.toString(), manifest)).contains("\"reused_bytes\":262144"));
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(Files.readAllBytes(file));
            check(data(nativePlanZipReuse(file.toString(), null)).equals("\"" + HexFormat.of().formatHex(digest) + "\""));
        } finally {
            Files.deleteIfExists(file);
        }
    }

    private static void cookies() {
        String origin = "https://sub.example.com";
        check(data(nativeVaultOriginMatches(origin, origin + "/demo")).equals("true"));
        check(data(nativeVaultOriginMatches(origin, "https://other.example.com")).equals("false"));
        String header = "Set-Cookie: theme=demo; Secure; HttpOnly; Path=/";
        String cookie = data(nativeFilterCookiesForUrl(header, origin, 1));
        check(cookie.contains("\"http_only\":true"));
        String jar = data(nativeMergeCookies("[]", "[" + cookie + "]", 1));
        check(data(nativeFilterCookiesForUrl(jar, origin, 1)).contains("\"name\":\"theme\""));
        check(data(nativeFilterCookiesForUrl(jar, "http://sub.example.com", 1)).equals("[]"));
    }

    public static void main(String[] args) throws Exception {
        if (args.length != 1) throw new IllegalArgumentException("Expected absolute host library path");
        System.load(args[0]);
        legacy();
        memory();
        routing();
        transfer();
        cookies();
        System.out.println("Direct JNI smoke passed for all 23 methods");
    }
}
