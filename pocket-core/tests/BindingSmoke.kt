import com.pocketchat.core.*
import java.nio.file.Files
import java.security.MessageDigest
import java.util.zip.CRC32
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

private fun checkMemory() {
    val db = ":memory:"
    val item = MemoryItem(
        id = "note-1", envId = "smoke", kind = "note", title = "指纹浏览器",
        url = "", body = "示例", tags = "demo", updatedAt = 1_700_000_000L, pinned = true
    )
    check(memoryUpsertItem(db, item))
    check(memorySearch(db, item.envId, item.kind, "浏览", 5u).single() == item)
    val stats = memoryStats(db, null)
    check(stats.total == 1uL && stats.byKind["note"] == 1uL && stats.dbBytes > 0uL)
    check(memoryDeleteItem(db, item.id))
    check(memorySearch(db, null, null, "浏览", 5u).isEmpty())
}

private fun checkTransfer() {
    val gap = planDownloadRanges(12uL, 4uL, "[[8,11],[0,2],[1,3]]").single()
    check(gap.start == 4uL && gap.end == 7uL)

    val archive = Files.createTempFile("pocket-core-", ".zip")
    try {
        val payload = ByteArray(256 * 1024) { it.toByte() }
        val entry = ZipEntry("fixture.bin").apply {
            method = ZipEntry.STORED
            size = payload.size.toLong()
            compressedSize = size
            crc = CRC32().apply { update(payload) }.value
        }
        ZipOutputStream(Files.newOutputStream(archive)).use { zip ->
            zip.putNextEntry(entry)
            zip.write(payload)
            zip.closeEntry()
        }
        val manifest = """[{"name":"${entry.name}","crc32":${entry.crc},
            "compressed_size":${entry.compressedSize},"uncompressed_size":${entry.size},
            "compression_method":${entry.method}}]"""
        val reuse = planZipReuse(archive.toString(), manifest)
        check(reuse.matchedCount == 1u && reuse.reusableNames.single() == entry.name)
        check(reuse.reusedBytes == payload.size.toULong() && reuse.downloadBytes == 0uL)
        val expected = MessageDigest.getInstance("SHA-256").digest(Files.readAllBytes(archive))
            .joinToString("") { "%02x".format(it) }
        check(sha256FileHex(archive.toString()) == expected)
    } finally {
        Files.deleteIfExists(archive)
    }
}

// Desktop JVM smoke test for the Android sources against the host Rust cdylib.
fun main() {
    val version = coreVersion()
    check(version.version == "0.2.0" && version.modules == listOf(
        "subscription", "fingerprint", "vault", "adblock",
        "memory_store", "routing", "transfer", "cookie_engine"
    ))
    val url = "https://sub.example.com/Demo.yml"
    check(normalizeSubscriptionUrl(" <$url> ") == url)
    check(extractSingleSubscriptionUrl("feed <$url>") == url)
    check(defaultSubscriptionName(url) == "Demo")
    val failure = runCatching { fetchSubscription(url, 0uL, 4096uL) }.exceptionOrNull()
    check(failure is SubscriptionException && failure.message.orEmpty().contains("超时"))
    val yaml = "proxies: [{name: JP, type: http, server: sub.example.com, port: 18080}]"
    val node = parseClashYaml(yaml.encodeToByteArray()).single()
    check(node.iosNativeDirect && node.port.toInt() == 18080 && node.regionHint == "JP")
    val profile = generateRandomProfile(OsPreset.IPAD_OS, ULong.MAX_VALUE)
    check(compileInjectionScript(profile).contains("getImageData"))
    check(evaluateSelfCheck(profile, """{"platform":"MacIntel"}""").any { it.status == "pass" })
    val sealed = sealEnvironmentBundle("{}", "demo")
    check(openEnvironmentBundle(sealed, "demo") == "{}")
    check(generateTotp("MZXW6", 59uL).remainingSeconds == 1u)
    check(cookiesNetscapeToJson(cookiesJsonToNetscape("[]")) == "[]")
    check(shouldBlockRequest("https://ads.example.com/", "page.example.com", emptyList()))
    check(compileWebkitContentRules(emptyList()).contains("url-filter"))
    checkMemory()
    checkTransfer()
    check(vaultOriginMatches("https://SUB.example.com", url))
    check(!vaultOriginMatches("https://example.com", url))

    val region = classifyNodeRegion("东京", "sub.example.com")
    check(region.code == "JP" && region.label == "日本")
    val candidates = """[{"name":"US","reachable":false},{"name":"JP","verified":true,"rtt_ms":50}]"""
    val best = rankProxyCandidates(candidates, "JP").first()
    check(best.region == "JP" && "verified" in best.reasons)
    check(evaluateDnsLeakRisk(listOf("127.0.0.1"), true, true, "JP", "JP").verdict == "safe")
    val clean = sanitizeDiagnosticText("peer=203.0.113.48 local=127.0.0.1")
    check("203.0.113.48" !in clean && "127.0.0.1" in clean)

    val now = 1_700_000_000L
    val cookie = parseSetCookieHeader("theme=light; Secure; HttpOnly; SameSite=Lax", url, now)
    check(cookie.secure && cookie.httpOnly && cookie.sameSite == "Lax")
    val jar = """[{"domain":"sub.example.com","path":"/","name":"theme","value":"light","secure":true}]"""
    check(filterCookiesForUrl(jar, url, now).single().value == "light")
    check(filterCookiesForUrl(jar, url.replace("https:", "http:"), now).isEmpty())
    check(mergeCookieSets(jar, jar.replace("light", "dark"), 1u).single().value == "dark")
    println("Kotlin/JNA: all 31 UniFFI functions passed")
    val hosts = listOf("news.example.com")
    val probes = listOf("https://ads.example.com/img", "https://sub.example.com/file.txt")
    fun sample(index: Int) {
        val i = index % 2
        check(shouldBlockRequest(probes[i], "page.example.com", hosts) == (i == 0))
    }
    repeat(500, ::sample)
    val elapsed = kotlin.system.measureNanoTime { repeat(10_000, ::sample) }
    println("10,000 alternating requests, mean ${elapsed / 10_000.0 / 1_000} us per JNA call")
}
