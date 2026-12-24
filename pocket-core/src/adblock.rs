//! Both renderers use these literal DNS labels and path fragments. No remote lists.
use aho_corasick::AhoCorasick;
use serde_json::{json, Value};
use std::sync::LazyLock;
use url::{Host, Url};

// A whole label followed by a dot. This also covers first-party tracking aliases.
const LABELS: &[&str] = &[
    "ads.",
    "adserver.",
    "adservice.",
    "adservices.",
    "adnetwork.",
    "adclick.",
    "adexchange.",
    "adtech.",
    "adtrack.",
    "adsystem.",
    "doubleclick.",
    "googlesyndication.",
    "googleadservices.",
    "googletagservices.",
    "googletagmanager.",
    "google-analytics.",
    "analytics.",
    "telemetry.",
    "tracker.",
    "tracking.",
    "trackers.",
    "pixel.",
    "adstats.",
    "clicktrack.",
    "clickstream.",
    "beacon.",
    "hotjar.",
    "scorecardresearch.",
    "quantserve.",
    "taboola.",
    "outbrain.",
    "criteo.",
    "adsrvr.",
    "adnxs.",
];
const PATHS: &[&str] = &[
    "/ads/",
    "/adserver/",
    "/adserve/",
    "/adclick/",
    "/adverts/",
    "/advertising/",
    "/pagead/",
    "/adsbygoogle.js",
    "/gampad/ads",
    "/ad-impression/",
    "/prebid.js",
    "/tracking/",
    "/tracker.js",
    "/track.js",
    "/tracking.js",
    "/analytics.js",
    "/analytics/collect",
    "/g/collect",
    "/collect.gif",
    "/track.gif",
    "/pixel.gif",
    "/tracking-pixel",
    "/beacon.gif",
    "/fbevents.js",
    "/matomo.php",
    "/piwik.php",
    "/session-replay/",
    "/telemetry/collect",
];
static HOST_MATCHER: LazyLock<AhoCorasick> = LazyLock::new(|| AhoCorasick::new(LABELS).unwrap());
static PATH_MATCHER: LazyLock<AhoCorasick> = LazyLock::new(|| {
    AhoCorasick::builder()
        .ascii_case_insensitive(true)
        .build(PATHS)
        .unwrap()
});

fn domain(raw: &str) -> Option<String> {
    let raw = raw.trim().trim_end_matches('.');
    if raw.contains(['%', '*']) {
        return None;
    }
    let host = Host::parse(raw).ok()?.to_string();
    if host.len() > 253
        || host.split('.').any(|label| {
            !(1..=63).contains(&label.len())
                || label.starts_with('-')
                || label.ends_with('-')
                || !label
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'-')
        })
    {
        return None;
    }
    Some(host)
}

fn whitelisted(page: &str, hosts: &[String]) -> bool {
    if hosts.is_empty() {
        return false;
    }
    let Some(page) = domain(page) else {
        return false;
    };
    hosts.iter().filter_map(|h| domain(h)).any(|h| {
        page == h
            || page
                .strip_suffix(&h)
                .is_some_and(|prefix| prefix.ends_with('.'))
    })
}

/// Provide the top-level page's hostname, without its scheme or port.
#[uniffi::export]
pub fn should_block_request(
    request_url: String,
    page_host: String,
    whitelist_hosts: Vec<String>,
) -> bool {
    let Ok(url) = Url::parse(&request_url) else {
        return false;
    };
    if !matches!(url.scheme(), "http" | "https") {
        return false;
    }
    let host = url.host_str().unwrap_or_default();
    let matched = HOST_MATCHER
        .find_overlapping_iter(host)
        .any(|m| m.start() == 0 || host.as_bytes()[m.start() - 1] == b'.')
        || PATH_MATCHER.is_match(url.path());
    matched && !whitelisted(&page_host, &whitelist_hosts)
}

/// Emit only WebKit's ASCII regex subset. Query strings and fragments aren't paths.
#[uniffi::export]
pub fn compile_webkit_content_rules(whitelist_hosts: Vec<String>) -> String {
    let mut exclusions: Vec<_> = whitelist_hosts
        .iter()
        .filter_map(|h| domain(h))
        .map(|s| format!("*{s}"))
        .collect();
    exclusions.sort_unstable();
    exclusions.dedup();
    let hosts = LABELS.iter().map(|s| {
        format!(
            r"^https?://([^/?#@]*@)?([^/?#@]*\.)?{}",
            s.replace('.', r"\.")
        )
    });
    let paths = PATHS
        .iter()
        .map(|s| format!(r"^https?://[^/?#]+(/[^?#]*)?{}", s.replace('.', r"\.")));
    let rules: Vec<Value> = hosts
        .chain(paths)
        .map(|filter| {
            let mut trigger = json!({"url-filter": filter, "url-filter-is-case-sensitive": false});
            if !exclusions.is_empty() {
                trigger["unless-domain"] = json!(exclusions);
            }
            json!({"trigger": trigger, "action": {"type": "block"}})
        })
        .collect();
    Value::Array(rules).to_string()
}

pub(crate) fn adblock_rule_count() -> usize {
    LABELS.len() + PATHS.len()
}

// Android applies its per-page exclusions before checking subresources.
pub(crate) fn should_block_url(url: String) -> bool {
    should_block_request(url, String::new(), Vec::new())
}

#[cfg(test)]
mod tests {
    use super::*;
    use regex::RegexBuilder;

    #[test]
    fn host_and_path_boundaries() {
        let block = |url: &str| should_block_request(url.into(), "page.example.com".into(), vec![]);
        for url in [
            "https://ads.example.com/banner",
            "http://cdn.tracker.example.com:18080/",
            "https://example.com/static/PIXEL.GIF?v=1",
            "https://example.com/ads/data",
        ] {
            assert!(block(url));
        }
        for url in [
            "https://downloads.example.com",
            "https://noads.example.com/",
            "data:,ads.example.com",
            "https://example.com/help?next=/ads/track.js",
            "https://example.com/analyticsXjs",
            "https://example.com/#/tracking/",
            "https://example.com/ads.example.com",
        ] {
            assert!(!block(url));
        }
    }

    #[test]
    fn exceptions_apply_to_pages_and_their_children_only() {
        let list = vec![
            " Page.Example.com. ".into(),
            "page.example.com".into(),
            "*".into(),
        ];
        let block = |page: &str| {
            should_block_request("https://ads.example.com/".into(), page.into(), list.clone())
        };
        assert!(!block("page.example.com"));
        assert!(!block("News.Page.EXAMPLE.COM"));
        assert!(block("badpage.example.com"));
        assert!(block("page.example.com.example.org"));
        assert!(block("ads.example.com"));
        let rules: Value = serde_json::from_str(&compile_webkit_content_rules(list)).unwrap();
        for rule in rules.as_array().unwrap() {
            assert_eq!(
                rule["trigger"]["unless-domain"],
                json!(["*page.example.com"])
            );
        }
    }

    #[test]
    fn idn_exceptions_use_the_same_ascii_domain() {
        let hosts = vec!["测试.example.com".into(), "https://example.com/".into()];
        assert!(!should_block_request(
            "https://tracker.example.com/".into(),
            "news.xn--0zwm56d.example.com".into(),
            hosts.clone()
        ));
        let rules: Value = serde_json::from_str(&compile_webkit_content_rules(hosts)).unwrap();
        assert_eq!(
            rules[0]["trigger"]["unless-domain"],
            json!(["*xn--0zwm56d.example.com"])
        );
    }

    #[test]
    fn webkit_json_and_rust_match_the_same_corpus() {
        let rules: Vec<Value> =
            serde_json::from_str(&compile_webkit_content_rules(vec![])).unwrap();
        assert_eq!(rules.len(), LABELS.len() + PATHS.len());
        let filters: Vec<_> = rules
            .iter()
            .map(|rule| {
                assert_eq!(rule["action"], json!({"type":"block"}));
                let trigger = &rule["trigger"];
                assert!(trigger.get("unless-domain").is_none());
                assert_eq!(trigger["url-filter-is-case-sensitive"], false);
                let re = trigger["url-filter"].as_str().unwrap();
                assert!(re.is_ascii() && !re.contains(['|', '{', '}']));
                RegexBuilder::new(re)
                    .case_insensitive(true)
                    .build()
                    .unwrap()
            })
            .collect();
        let compare = |url: String, expected| {
            assert_eq!(
                should_block_request(url.clone(), String::new(), vec![]),
                expected,
                "{url}"
            );
            assert_eq!(
                filters.iter().any(|re| re.is_match(&url)),
                expected,
                "{url}"
            );
        };
        for label in LABELS {
            compare(format!("https://img.{label}example.com/file"), true);
            compare(format!("https://x{label}example.com/file"), false);
        }
        for path in PATHS {
            compare(format!("http://sub.example.com:18080/dir{path}"), true);
            compare(format!("http://sub.example.com/?next={path}"), false);
        }
    }
}
