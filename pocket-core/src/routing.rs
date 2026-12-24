//! Offline routing policy. No DNS queries, network probes, or wall clock reads.
use regex::{Captures, Regex};
use serde::{Deserialize, Serialize};
use std::{
    net::{IpAddr, Ipv6Addr, SocketAddr},
    sync::LazyLock,
};

#[derive(Debug, Serialize, PartialEq, Eq, uniffi::Record)]
pub struct NodeRegion {
    pub code: String,
    pub label: String,
}

// Flags take priority over words. Keep CN last for names such as 中国香港.
const REGIONS: &[(&str, &str, &str, &[&str])] = &[
    (
        "JP",
        "日本",
        "🇯🇵",
        &["JAPAN", "TOKYO", "OSAKA", "东京", "東京", "大阪"],
    ),
    (
        "US",
        "美国",
        "🇺🇸",
        &[
            "USA",
            "UNITED STATES",
            "LOS ANGELES",
            "NEW YORK",
            "美國",
            "洛杉矶",
            "纽约",
        ],
    ),
    ("SG", "新加坡", "🇸🇬", &["SINGAPORE", "狮城", "獅城"]),
    ("HK", "香港", "🇭🇰", &["HONG KONG", "HONGKONG"]),
    (
        "TW",
        "台湾",
        "🇹🇼",
        &["TAIWAN", "TAIPEI", "台灣", "臺灣", "台北", "臺北"],
    ),
    (
        "KR",
        "韩国",
        "🇰🇷",
        &["KOREA", "SEOUL", "韓國", "首尔", "首爾", "서울"],
    ),
    (
        "GB",
        "英国",
        "🇬🇧",
        &[
            "UK",
            "UNITED KINGDOM",
            "BRITAIN",
            "LONDON",
            "英國",
            "伦敦",
            "倫敦",
        ],
    ),
    (
        "DE",
        "德国",
        "🇩🇪",
        &["GERMANY", "FRANKFURT", "德國", "法兰克福"],
    ),
    (
        "NL",
        "荷兰",
        "🇳🇱",
        &["NETHERLANDS", "AMSTERDAM", "荷蘭", "阿姆斯特丹"],
    ),
    ("FR", "法国", "🇫🇷", &["FRANCE", "PARIS", "法國", "巴黎"]),
    (
        "CA",
        "加拿大",
        "🇨🇦",
        &["CANADA", "TORONTO", "VANCOUVER", "多伦多", "温哥华"],
    ),
    (
        "AU",
        "澳大利亚",
        "🇦🇺",
        &["AUSTRALIA", "SYDNEY", "澳大利亞", "澳洲", "悉尼"],
    ),
    (
        "CN",
        "中国",
        "🇨🇳",
        &["CHINA", "BEIJING", "SHANGHAI", "中國", "北京", "上海"],
    ),
];

fn region_hint(input: &str) -> Option<(&'static str, &'static str)> {
    if let Some(&(code, label, _, _)) = REGIONS.iter().find(|r| input.contains(r.2)) {
        return Some((code, label));
    }
    let upper = input.to_ascii_uppercase();
    let word = |s: &str| {
        upper.match_indices(s).any(|(i, _)| {
            !upper[..i].ends_with(|c: char| c.is_ascii_alphabetic())
                && !upper[i + s.len()..].starts_with(|c: char| c.is_ascii_alphabetic())
        })
    };
    REGIONS.iter().find_map(|&(code, label, _, names)| {
        (input.contains(label)
            || word(code)
            || names.iter().any(|s| {
                if s.is_ascii() {
                    word(s)
                } else {
                    input.contains(s)
                }
            }))
        .then_some((code, label))
    })
}

fn region(name: &str, host: &str) -> (&'static str, &'static str) {
    region_hint(name)
        .or_else(|| region_hint(host))
        .unwrap_or(("UN", "未知"))
}

#[uniffi::export]
pub fn classify_node_region(name: String, host: String) -> NodeRegion {
    let (code, label) = region(&name, &host);
    NodeRegion {
        code: code.into(),
        label: label.into(),
    }
}

#[derive(Debug, uniffi::Error, thiserror::Error)]
#[uniffi(flat_error)]
pub enum RoutingError {
    #[error("节点列表或延迟数据无效。")]
    InvalidCandidates,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct Candidate {
    id: String,
    name: String,
    #[serde(alias = "server")]
    host: String,
    #[serde(alias = "region_hint", alias = "regionHint")]
    region: Option<String>,
    #[serde(alias = "type", alias = "proxy_type", alias = "proxyType")]
    protocol: String,
    verified: bool,
    reachable: Option<bool>,
    #[serde(alias = "ewmaMs")]
    ewma_ms: Option<f64>,
    #[serde(alias = "rttMs", alias = "latency_ms", alias = "latencyMs")]
    rtt_ms: Option<f64>,
    #[serde(alias = "failureStreak")]
    failure_streak: u32,
    congested: bool,
    // Remaining duration from a common snapshot, never an absolute timestamp.
    #[serde(alias = "cooldownMs", alias = "cooldown_remaining_ms")]
    cooldown_ms: u64,
}

#[derive(Debug, Serialize, PartialEq, Eq, uniffi::Record)]
pub struct RankedProxy {
    pub index: u32,
    pub id: String,
    pub name: String,
    pub region: String,
    pub protocol: String,
    pub score: i32,
    pub reasons: Vec<String>,
}

impl Candidate {
    fn rank(self, index: u32, preferred: Option<&str>) -> Result<RankedProxy, RoutingError> {
        if (self.id.trim().is_empty() && self.name.trim().is_empty() && self.host.trim().is_empty())
            || [self.ewma_ms, self.rtt_ms]
                .into_iter()
                .flatten()
                .any(|n| !n.is_finite() || n < 0.0)
        {
            return Err(RoutingError::InvalidCandidates);
        }
        let code = self
            .region
            .as_deref()
            .and_then(region_hint)
            .unwrap_or_else(|| region(&self.name, &self.host))
            .0;
        let (mut score, state) = match (self.reachable, self.verified) {
            (Some(false), _) => (-2000, "unreachable"),
            (_, true) => (1000, "verified"),
            (Some(true), false) => (500, "reachable"),
            (None, false) => (0, "unverified"),
        };
        let mut reasons = vec![state.to_string()];
        if self.ewma_ms.is_some() {
            reasons.push("ewma".into());
        }
        let (latency, bucket) = match self.ewma_ms.or(self.rtt_ms) {
            Some(ms) if ms <= 80.0 => (120, "rtt_fast"),
            Some(ms) if ms <= 180.0 => (80, "rtt_normal"),
            Some(ms) if ms <= 350.0 => (20, "rtt_slow"),
            Some(_) => (-80, "rtt_high"),
            None => (0, "rtt_unknown"),
        };
        score += latency;
        reasons.push(bucket.into());
        let (protocol, weight) = match self.protocol.to_ascii_lowercase().as_str() {
            "hysteria2" | "hy2" => ("hysteria2", 60),
            "vless" => ("vless", 50),
            "trojan" => ("trojan", 40),
            "ss" | "shadowsocks" => ("ss", 30),
            "vmess" => ("vmess", 20),
            "socks5" => ("socks5", 10),
            "http" => ("http", 0),
            _ => ("unknown", -10),
        };
        score += weight;
        reasons.push(format!("protocol_{protocol}"));
        if preferred == Some(code) {
            score += 100;
            reasons.push("preferred_region".into());
        }
        if self.failure_streak > 0 {
            score -= 50 * self.failure_streak.min(8) as i32;
            reasons.push("failure_streak".into());
        }
        if self.congested {
            score -= 250;
            reasons.push("congested".into());
        }
        if self.cooldown_ms > 0 {
            score -= 1500;
            reasons.push("cooldown".into());
        }
        Ok(RankedProxy {
            index,
            id: self.id,
            name: self.name,
            region: code.into(),
            protocol: protocol.into(),
            score,
            reasons,
        })
    }
}

#[uniffi::export]
pub fn rank_proxy_candidates(
    candidates_json: String,
    preferred_region_opt: Option<String>,
) -> Result<Vec<RankedProxy>, RoutingError> {
    let candidates: Vec<Candidate> =
        serde_json::from_str(&candidates_json).map_err(|_| RoutingError::InvalidCandidates)?;
    let preferred = preferred_region_opt
        .as_deref()
        .and_then(region_hint)
        .map(|r| r.0);
    let mut ranked = candidates
        .into_iter()
        .enumerate()
        .map(|(index, candidate)| candidate.rank(index as u32, preferred))
        .collect::<Result<Vec<_>, _>>()?;
    // Stable sort preserves the caller's order within identical score buckets.
    ranked.sort_by_key(|r| std::cmp::Reverse(r.score));
    Ok(ranked)
}

#[derive(Debug, Serialize, uniffi::Record)]
pub struct DnsLeakVerdict {
    pub verdict: String,
    pub explanation: String,
}

fn is_local_dns(server: &str) -> bool {
    let server = server.trim();
    server.eq_ignore_ascii_case("localhost")
        || server.parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback())
        || server
            .parse::<SocketAddr>()
            .is_ok_and(|addr| addr.ip().is_loopback())
}

fn country(value: Option<String>) -> Option<String> {
    let value = value?.trim().to_ascii_uppercase();
    match value.as_str() {
        "" | "UN" | "UNKNOWN" | "未知" => None,
        _ => Some(region_hint(&value).map_or(value, |r| r.0.into())),
    }
}

#[uniffi::export]
pub fn evaluate_dns_leak_risk(
    dns_servers: Vec<String>,
    proxy_active: bool,
    doh_enabled: bool,
    observed_exit_country: Option<String>,
    dns_resolver_country: Option<String>,
) -> DnsLeakVerdict {
    let mismatch = country(observed_exit_country)
        .zip(country(dns_resolver_country))
        .is_some_and(|(a, b)| a != b);
    let local = !dns_servers.is_empty() && dns_servers.iter().all(|s| is_local_dns(s));
    let (verdict, explanation) = if proxy_active && mismatch && !doh_enabled {
        (
            "leak",
            "代理出口与 DNS 解析地区不一致，存在泄漏风险。请检查 DNS 是否经代理转发并启用 DoH。",
        )
    } else if proxy_active && mismatch {
        (
            "warning",
            "DoH 解析地区与代理出口不一致。请确认加密解析请求也走代理。",
        )
    } else if !(doh_enabled || proxy_active && local) {
        (
            "warning",
            "未确认 DNS 受到保护。请启用 DoH 或使用代理提供的本地解析服务。",
        )
    } else {
        (
            "safe",
            "当前未发现明显的 DNS 泄漏迹象。切换网络后请重新检测。",
        )
    };
    DnsLeakVerdict {
        verdict: verdict.into(),
        explanation: explanation.into(),
    }
}

// Keep the key or scheme but discard the entire sensitive value. Quoted scalars
// may include spaces, separators, and escaped quotes. Unquoted YAML can contain
// spaces, so redact to end of line. Also remove folded HTTP header continuations.
static PRIVATE: LazyLock<Regex> = LazyLock::new(|| {
    let key = r#"(?:password|pwd|token|secret|uuid|key|auth|authorization|cookie)["']?[ \t]*"#;
    let quoted = r#""(?:\\.|[^"\\])*"?|'(?:''|\\.|[^'\\])*'?"#;
    Regex::new(&format!(
        concat!(
            r"(?is)(?<header>\b(?:set-cookie|cookie|authorization)[\t ]*:)[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*",
            r#"|(?<url>//)[^\s/?#@"]+(?:@[^\s/?#@"]*)*(?<at>@)"#,
            r#"|(?<sub>/sub/)[^\s"'<>]*"#,
            r#"|(?<auth>\b(?:bearer|basic)[ \t]+)[^\s"',;]+"#,
            r"|(?<pair>{key}=[ \t]*)(?:(?:bearer|basic)[ \t]+)?(?:{quoted}|[^\s&]+)",
            r"|(?<field>{key}:\s*)(?:{quoted}|[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*)",
        ),
        key = key, quoted = quoted,
    )).expect("static redaction pattern")
});

// Match complete runs before IPv4 so IPv4-mapped IPv6 cannot leave a prefix
// behind. The loose match also covers punctuation adjacent to address literals.
static IPV6: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\[[a-f0-9:.]+(?:%[\w.-]+)?\](?::[0-9]+)?|[a-f0-9:.]*:[a-f0-9:.]*:[a-f0-9:.]*")
        .expect("static IPv6 pattern")
});
static IPV4: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"((?:[0-9]{1,3}\.){3}[0-9]{1,3})(?::[0-9]+)?").expect("static IPv4 pattern")
});

#[uniffi::export]
pub fn sanitize_diagnostic_text(raw: String) -> String {
    let redacted = PRIVATE.replace_all(&raw, "$header$url$sub$auth$pair$field[REDACTED]$at");
    let redacted = IPV6.replace_all(&redacted, |caps: &Captures| {
        let text = &caps[0];
        let addr = text
            .trim_start_matches('[')
            .split(']')
            .next()
            .unwrap_or(text);
        if (addr.contains("::") || addr.matches(':').count() >= 6)
            && !addr
                .trim_matches('.')
                .parse::<Ipv6Addr>()
                .is_ok_and(|ip| ip.is_loopback())
        {
            "[REDACTED]".to_owned()
        } else {
            text.to_owned()
        }
    });
    IPV4.replace_all(&redacted, |caps: &Captures| {
        if caps[1].parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback()) {
            caps[0].to_owned()
        } else {
            "[REDACTED]".to_owned()
        }
    })
    .into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn region_codes_flags_and_labels_round_trip() {
        for &(code, label, flag, _) in REGIONS {
            for hint in [code, label, flag] {
                let classified = classify_node_region(hint.into(), String::new());
                assert_eq!(classified.code, code);
                assert_eq!(classified.label, label);
            }
        }
    }

    #[test]
    fn region_uses_name_before_host_and_flag_before_text() {
        assert_eq!(region("🇬🇧 us", "jp.example.com"), ("GB", "英国"));
        assert_eq!(region("中国香港", "sg.example.com"), ("HK", "香港"));
        assert_eq!(region("法兰克福", ""), ("DE", "德国"));
        assert_eq!(region("UK-1", ""), ("GB", "英国"));
    }

    #[test]
    fn region_respects_word_boundaries() {
        assert_eq!(region("business", "node.example.com"), ("UN", "未知"));
        assert_eq!(region("auto", "nl02.example.com"), ("NL", "荷兰"));
        assert_eq!(region("", "203.0.113.48"), ("UN", "未知"));
    }

    fn order(raw: &str) -> Vec<u32> {
        rank_proxy_candidates(raw.into(), None)
            .unwrap()
            .into_iter()
            .map(|item| item.index)
            .collect()
    }

    #[test]
    fn verified_reachable_beats_unknown_and_failed_nodes() {
        let raw = r#"[{"id":"a","reachable":false,"verified":true,"latency_ms":1},
                      {"id":"b","verified":true,"reachable":true,"rtt_ms":480},
                      {"id":"c","reachable":true},{"id":"d"}]"#;
        assert_eq!(order(raw), [1, 2, 3, 0]);
    }

    #[test]
    fn ewma_overrides_last_rtt_and_ties_are_stable() {
        let raw = r#"[{"id":"a","rtt_ms":10,"ewma_ms":375.25},
                      {"id":"b","rtt_ms":70},{"id":"c","rtt_ms":30}]"#;
        assert_eq!(order(raw), [1, 2, 0]);
        let ranked = rank_proxy_candidates(raw.into(), None).unwrap();
        assert!(ranked[2].reasons.iter().any(|code| code == "ewma"));
        assert_eq!(ranked, rank_proxy_candidates(raw.into(), None).unwrap());
    }

    #[test]
    fn protocol_weights_and_affinity_use_subscription_fields() {
        let raw = r#"[{"name":"a","proxy_type":"http","region_hint":"JP"},
                      {"name":"b","type":"HYSTERIA2","region_hint":null},
                      {"name":"c","protocol":"ss"},{"name":"d","type":"trojan"},
                      {"name":"e","type":"socks5"},{"name":"f","type":"vless"},
                      {"name":"g","type":"vmess"}]"#;
        assert_eq!(order(raw), [1, 5, 3, 2, 6, 4, 0]);
        let ranked = rank_proxy_candidates(raw.into(), Some("jp".into())).unwrap();
        assert_eq!(ranked[0].name, "a");
        assert!(ranked[0]
            .reasons
            .iter()
            .any(|code| code == "preferred_region"));
    }

    #[test]
    fn cooldown_congestion_and_failures_are_bounded_penalties() {
        let raw = r#"[{"id":"a","verified":true,"cooldown_ms":1},
                      {"id":"b","congested":true},{"id":"c","failure_streak":4294967295},
                      {"id":"d","cooldown_ms":0},{"id":"e","failure_streak":1}]"#;
        assert_eq!(order(raw), [3, 4, 1, 2, 0]);
    }

    #[test]
    fn invalid_candidates_do_not_echo_input() {
        for raw in [
            r#"{"name":"fixture"}"#,
            r#"[{}]"#,
            r#"[{"name":"fixture","rtt_ms":-1}]"#,
        ] {
            let error = rank_proxy_candidates(raw.into(), None).unwrap_err();
            assert!(!error.to_string().contains("fixture"));
        }
        assert!(order("[]").is_empty());
    }

    fn dns(server: &str, doh: bool, resolver: &str) -> DnsLeakVerdict {
        evaluate_dns_leak_risk(
            vec![server.into()],
            true,
            doh,
            Some("jp".into()),
            Some(resolver.into()),
        )
    }

    #[test]
    fn dns_country_mismatch_is_actionable_and_never_echoes_resolver() {
        let leak = dns("203.0.113.48", false, "US");
        assert_eq!(leak.verdict, "leak");
        assert!(leak.explanation.contains("代理"));
        assert!(!leak.explanation.contains("203.0.113.48"));
        assert_eq!(dns("203.0.113.48", true, "US").verdict, "warning");
    }

    #[test]
    fn dns_locality_and_protected_transport() {
        for local in ["127.0.0.1", "::1", "localhost"] {
            assert_eq!(dns(local, false, "JP").verdict, "safe");
        }
        assert_eq!(dns("localhost.example.com", false, "JP").verdict, "warning");
        assert_eq!(dns("203.0.113.48", true, "日本").verdict, "safe");
    }

    #[test]
    fn dns_unknown_countries_are_not_observed_mismatches() {
        assert_eq!(dns("203.0.113.48", false, "UN").verdict, "warning");
        assert_eq!(
            evaluate_dns_leak_risk(vec![], false, false, None, None).verdict,
            "warning"
        );
    }

    #[test]
    fn sanitizes_authorization_and_cookie_headers_including_folding() {
        let raw = "Authorization: Bearer fixture-a\r\nCookie: a=fixture-b; b=fixture-c\r\n\tfixture-d\r\nSet-Cookie: session=fixture-e; Secure\nproxy-authorization: basic fixture-f\nOK";
        let result = sanitize_diagnostic_text(raw.into());
        assert!(!result.contains("fixture"));
        assert!(result.ends_with("OK"));
        assert!(result.contains("Cookie:[REDACTED]"));
        assert_eq!(
            sanitize_diagnostic_text("Bearer fixture-a basic fixture-b".into()),
            "Bearer [REDACTED] basic [REDACTED]"
        );
        assert_eq!(
            sanitize_diagnostic_text("auth=Bearer fixture".into()),
            "auth=[REDACTED]"
        );
    }

    #[test]
    fn sanitizes_query_and_scalar_secrets_case_insensitively() {
        for key in [
            "password",
            "PwD",
            "access_token",
            "SECRET",
            "uuid",
            "apiKey",
            "auth",
        ] {
            let raw = format!(
                "?{key}=fixture&next=1\n{key}: fixture phrase\n\"{key}\": \"fixture & phrase\""
            );
            let result = sanitize_diagnostic_text(raw);
            assert!(!result.contains("fixture"));
            assert!(!result.contains("phrase"));
            assert!(result.contains("&next=1"));
        }
    }

    #[test]
    fn sanitizes_escaped_quotes_and_block_values() {
        let raw = r#"{"token":"fixture \"phrase\" & text","password":"fixture2"}
pwd: 'fixture with ''text'''
secret: |
  fixture line
  second line
done"#;
        let result = sanitize_diagnostic_text(raw.into());
        for word in ["fixture", "phrase", "text", "line"] {
            assert!(!result.contains(word));
        }
        assert!(result.ends_with("done"));
    }

    #[test]
    fn sanitizes_url_credentials_and_subscription_tail() {
        let raw = "https://fixture:fixture@sub.example.com/sub/fixture/download?token=fixture";
        assert_eq!(
            sanitize_diagnostic_text(raw.into()),
            "https://[REDACTED]@sub.example.com/sub/[REDACTED]"
        );
    }

    #[test]
    fn sanitizes_external_addresses_including_mapped_and_bracketed_ipv6() {
        for addr in [
            "203.0.113.48",
            "2001:db8::8",
            "[2001:db8::8]",
            "2001:0db8:0000:0000:0000:0000:0000:0001",
            "::ffff:203.0.113.48",
        ] {
            assert_eq!(
                sanitize_diagnostic_text(format!("peer={addr}")),
                "peer=[REDACTED]"
            );
        }
    }

    #[test]
    fn preserves_loopback_and_ordinary_diagnostics() {
        let raw = "代理 127.0.0.1 ::1 http://[::1] 12:34:56 phase=ok";
        assert_eq!(sanitize_diagnostic_text(raw.into()), raw);
    }
}
