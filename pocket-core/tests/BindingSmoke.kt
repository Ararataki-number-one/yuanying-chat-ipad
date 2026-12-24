import com.pocketchat.core.*

// Desktop JVM smoke test for the Android sources against the host Rust cdylib.
fun main() {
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
    println("Kotlin/JNA: all 15 UniFFI calls passed")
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
