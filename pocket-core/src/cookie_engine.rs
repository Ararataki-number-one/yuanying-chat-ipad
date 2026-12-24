//! HTTP cookie scope, expiry and merging. Cookie values never enter error messages.
use crate::vault::{valid_domain, VaultError, VaultError::InvalidCookie};
use serde::{Deserialize, Serialize};
use std::{
    cmp::Reverse,
    collections::HashSet,
    time::{SystemTime, UNIX_EPOCH},
};
use url::{Host, Url};

const MAX_EXPIRY: i64 = 253_402_300_799; // End of year 9999 (UTC).
const MAX_JSON: usize = 16 * 1024 * 1024;

/// The Netscape JSON fields plus SameSite. Expires is in Unix seconds.
/// Zero denotes a session cookie. -1 represents an immediate deletion.
#[derive(Debug, Clone, Serialize, uniffi::Record)]
pub struct BrowserCookie {
    pub name: String,
    pub value: String,
    pub domain: String,
    pub include_subdomains: bool,
    pub path: String,
    pub secure: bool,
    pub http_only: bool,
    pub expires: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub same_site: Option<String>,
}

// Resolve both spellings of domain scope before admitting a cookie into the jar.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CookieInput {
    name: String,
    value: String,
    domain: String,
    #[serde(alias = "includeSubdomains")]
    include_subdomains: Option<bool>,
    #[serde(alias = "hostOnly")]
    host_only: Option<bool>,
    path: String,
    #[serde(default)]
    secure: bool,
    #[serde(default, alias = "httpOnly")]
    http_only: bool,
    #[serde(default)]
    expires: i64,
    #[serde(alias = "sameSite")]
    same_site: Option<String>,
}

// RFC 6265 token and cookie-octet. Keep optional surrounding quotes intact.
pub(crate) fn valid_pair(name: &str, value: &str) -> bool {
    let value = value
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .unwrap_or(value);
    let token = |c: u8| c.is_ascii_alphanumeric() || b"!#$%&'*+-.^_\x60|~".contains(&c);
    let octet = |c| matches!(c, 0x21 | 0x23..=0x2b | 0x2d..=0x3a | 0x3c..=0x5b | 0x5d..=0x7e);
    !name.is_empty() && name.bytes().all(token) && value.bytes().all(octet)
}

impl CookieInput {
    fn normalize(self) -> Result<BrowserCookie, VaultError> {
        let dotted = self.domain.starts_with('.');
        let subdomains = self
            .include_subdomains
            .or_else(|| self.host_only.map(|host_only| !host_only))
            .unwrap_or(dotted);
        if self.host_only == Some(subdomains) || (dotted && !subdomains) {
            return Err(InvalidCookie);
        }
        let raw = self.domain.strip_prefix('.').unwrap_or(&self.domain);
        // URL hosts and Domain attributes must be compared in the same ASCII form.
        let domain = Host::parse(raw).map_err(|_| InvalidCookie)?.to_string();
        let same_site = match self.same_site.as_deref() {
            None => None,
            Some(s) if s.eq_ignore_ascii_case("strict") => Some("Strict".into()),
            Some(s) if s.eq_ignore_ascii_case("lax") => Some("Lax".into()),
            Some(s) if s.eq_ignore_ascii_case("none") && self.secure => Some("None".into()),
            _ => return Err(InvalidCookie),
        };
        if raw.contains('%')
            || domain.starts_with('.')
            || !valid_domain(&domain, subdomains)
            || (subdomains && psl::domain_str(&domain).is_none())
            || !valid_pair(&self.name, &self.value)
            || !self.path.starts_with('/')
            || !self
                .path
                .bytes()
                .all(|c| (0x20..=0x7e).contains(&c) && c != b';')
            || self.expires > MAX_EXPIRY
            || (self.name.starts_with("__Secure-") && !self.secure)
            || (self.name.starts_with("__Host-")
                && (!self.secure || subdomains || self.path != "/"))
        {
            return Err(InvalidCookie);
        }
        Ok(BrowserCookie {
            name: self.name,
            value: self.value,
            domain,
            include_subdomains: subdomains,
            path: self.path,
            secure: self.secure,
            http_only: self.http_only,
            expires: self.expires.max(-1),
            same_site,
        })
    }
}

impl BrowserCookie {
    fn accepts_host(&self, host: &str) -> bool {
        host == self.domain
            || (self.include_subdomains
                && host
                    .strip_suffix(&self.domain)
                    .is_some_and(|prefix| prefix.ends_with('.')))
    }

    fn accepts_path(&self, path: &str) -> bool {
        path.strip_prefix(&self.path).is_some_and(|rest| {
            rest.is_empty() || self.path.ends_with('/') || rest.starts_with('/')
        })
    }

    fn active(&self, now: i64) -> bool {
        self.expires == 0 || self.expires > now
    }
}

fn cookie_url(raw: &str, now: i64) -> Result<Url, VaultError> {
    let url = Url::parse(raw).map_err(|_| InvalidCookie)?;
    if !matches!(url.scheme(), "https" | "http")
        || !url.has_host()
        || !(0..=MAX_EXPIRY).contains(&now)
        || raw.chars().any(char::is_control)
    {
        return Err(InvalidCookie);
    }
    Ok(url)
}

// RFC 6265 §5.1.1 accepts legacy separators and two-digit years. Weekday names
// are ignored. Keep pre-epoch deletions distinct from the Netscape session marker.
fn parse_expires(value: &str) -> Option<i64> {
    const MONTHS: [&str; 12] = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ];
    fn digits(s: &str) -> &str {
        &s[..s.bytes().take_while(u8::is_ascii_digit).count()]
    }
    fn parse_time(token: &str) -> Option<(i64, i64, i64)> {
        let mut fields = token.splitn(3, ':');
        let number = |s: &str| {
            if s.len() <= 2 && s.bytes().all(|b| b.is_ascii_digit()) {
                s.parse::<i64>().ok()
            } else {
                None
            }
        };
        Some((
            number(fields.next()?)?,
            number(fields.next()?)?,
            number(digits(fields.next()?))?,
        ))
    }
    let mut time = None;
    let mut day = None;
    let mut month = None;
    let mut year = None;
    for token in value.split(|c: char| c.is_ascii() && !c.is_ascii_alphanumeric() && c != ':') {
        if time.is_none() && token.contains(':') {
            time = parse_time(token);
            if time.is_some() {
                continue;
            }
        }
        let number = digits(token);
        if day.is_none() && (1..=2).contains(&number.len()) {
            day = number.parse::<i64>().ok();
        } else if year.is_none() && (2..=4).contains(&number.len()) {
            year = number.parse::<i64>().ok();
        } else if month.is_none() {
            month = MONTHS
                .iter()
                .position(|m| token.get(..3).is_some_and(|s| s.eq_ignore_ascii_case(m)));
        }
    }
    let (hour, min, sec) = time?;
    let (day, month) = (day?, month?);
    let year = match year? {
        y @ 0..=69 => y + 2000,
        y @ 70..=99 => y + 1900,
        y @ 1601..=9999 => y,
        _ => return None,
    };
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let lengths = [
        31,
        28 + i64::from(leap),
        31,
        30,
        31,
        30,
        31,
        31,
        30,
        31,
        30,
        31,
    ];
    if !(1..=lengths[month]).contains(&day) || hour > 23 || min > 59 || sec > 59 {
        return None;
    }
    let through = |y: i64| y * 365 + y / 4 - y / 100 + y / 400;
    let days = through(year - 1) - through(1969) + lengths[..month].iter().sum::<i64>() + day - 1;
    let seconds = ((days * 24 + hour) * 60 + min) * 60 + sec;
    Some(if seconds <= 0 { -1 } else { seconds })
}

fn max_age_expiry(value: &str, now: i64) -> Option<i64> {
    let digits = value.strip_prefix('-').unwrap_or(value);
    if digits.is_empty() || !digits.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let age = digits.parse::<i64>().unwrap_or(i64::MAX);
    Some(if value.starts_with('-') || age == 0 {
        -1
    } else {
        now.saturating_add(age).min(MAX_EXPIRY)
    })
}

/// Parse one Set-Cookie field. The optional header name is accepted.
#[uniffi::export]
pub fn parse_set_cookie_header(
    header: String,
    request_url: String,
    now_epoch_secs: i64,
) -> Result<BrowserCookie, VaultError> {
    let url = cookie_url(&request_url, now_epoch_secs)?;
    let host = url.host_str().ok_or(InvalidCookie)?;
    if header.len() > 16 * 1024 || header.chars().any(|c| c.is_control() && c != '\t') {
        return Err(InvalidCookie);
    }
    let header = header.trim();
    let header = match header.split_once(':') {
        Some((key, rest)) if key.eq_ignore_ascii_case("set-cookie") => rest,
        _ => header,
    };
    let mut parts = header.split(';');
    let (name, value) = parts
        .next()
        .and_then(|p| p.split_once('='))
        .ok_or(InvalidCookie)?;
    let name = name.trim();
    let mut domain = None;
    let mut path = None;
    let mut secure = false;
    let mut http_only = false;
    let mut expires = None;
    let mut max_age = None;
    let mut same_site = None;
    for part in parts {
        let (key, attr) = part.split_once('=').unwrap_or((part, ""));
        let attr = attr.trim();
        match key.trim().to_ascii_lowercase().as_str() {
            "domain" => domain = Some(attr),
            "path" => path = Some(attr),
            "secure" => secure = true,
            "httponly" => http_only = true,
            "samesite" => same_site = Some(attr.to_owned()),
            "max-age" => max_age = max_age_expiry(attr, now_epoch_secs).or(max_age),
            "expires" => expires = parse_expires(attr).or(expires),
            // No partition key is available on this API. Never widen that scope.
            "partitioned" => return Err(InvalidCookie),
            _ => {}
        }
    }
    if (secure && url.scheme() != "https") || (name.starts_with("__Host-") && path != Some("/")) {
        return Err(InvalidCookie);
    }
    let default_path =
        url.path().rsplit_once('/').map_or(
            "/",
            |(parent, _)| {
                if parent.is_empty() {
                    "/"
                } else {
                    parent
                }
            },
        );
    let cookie = CookieInput {
        name: name.to_owned(),
        value: value.trim().to_owned(),
        domain: domain.unwrap_or(host).to_owned(),
        include_subdomains: Some(domain.is_some()),
        host_only: None,
        path: path
            .filter(|v| v.starts_with('/'))
            .unwrap_or(default_path)
            .to_owned(),
        secure,
        http_only,
        expires: max_age.or(expires).unwrap_or(0),
        same_site,
    }
    .normalize()?;
    if !cookie.accepts_host(host) {
        return Err(InvalidCookie);
    }
    Ok(cookie)
}

fn read_jar(text: &str) -> Result<Vec<BrowserCookie>, VaultError> {
    if text.len() > MAX_JSON {
        return Err(VaultError::TooLarge);
    }
    serde_json::from_str::<Vec<CookieInput>>(text)
        .map_err(|_| InvalidCookie)?
        .into_iter()
        .map(CookieInput::normalize)
        .collect()
}

/// URL-level matching for HTTP requests. The host browser has the top-level
/// navigation context needed to enforce SameSite and script access restrictions.
#[uniffi::export]
pub fn filter_cookies_for_url(
    cookies_json: String,
    target_url: String,
    now_epoch_secs: i64,
) -> Result<Vec<BrowserCookie>, VaultError> {
    let url = cookie_url(&target_url, now_epoch_secs)?;
    let host = url.host_str().ok_or(InvalidCookie)?;
    let mut cookies = read_jar(&cookies_json)?;
    cookies.retain(|cookie| {
        cookie.active(now_epoch_secs)
            && (!cookie.secure || url.scheme() == "https")
            && cookie.accepts_host(host)
            && cookie.accepts_path(url.path())
    });
    cookies.sort_by_key(|c| Reverse(c.path.len()));
    Ok(cookies)
}

/// Last occurrence wins. An expired replacement removes the previous value.
/// When capped, retain the last live entries in their original relative order.
#[uniffi::export]
pub fn merge_cookie_sets(
    existing_json: String,
    incoming_json: String,
    max_count: u32,
) -> Result<Vec<BrowserCookie>, VaultError> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| InvalidCookie)?
        .as_secs() as i64;
    let existing = read_jar(&existing_json)?;
    let incoming = read_jar(&incoming_json)?;
    let mut seen = HashSet::new();
    let mut merged: Vec<_> = existing
        .iter()
        .chain(&incoming)
        .rev()
        .filter(|c| seen.insert((&c.name, &c.domain, &c.path)) && c.active(now))
        .take(max_count as usize)
        .cloned()
        .collect();
    merged.reverse();
    Ok(merged)
}

#[cfg(test)]
mod tests {
    use super::*;

    const PAGE: &str = "https://sub.example.com/docs/index";
    const NOW: i64 = 1_700_000_000;

    fn parse(header: &str) -> Result<BrowserCookie, VaultError> {
        parse_set_cookie_header(header.into(), PAGE.into(), NOW)
    }

    fn jar(headers: &[&str]) -> String {
        let cookies: Vec<_> = headers.iter().map(|s| parse(s).unwrap()).collect();
        serde_json::to_string(&cookies).unwrap()
    }

    fn names(cookies: &[BrowserCookie]) -> Vec<&str> {
        cookies.iter().map(|c| c.name.as_str()).collect()
    }

    #[test]
    fn parses_flags_scope_and_quoted_value() {
        let c = parse(r#"Set-Cookie: theme="demo=1"; DOMAIN=.Example.COM; pAth=/; SECURE; httponly; SameSite=lAx"#).unwrap();
        assert_eq!(c.name, "theme");
        assert_eq!(c.value, r#""demo=1""#);
        assert_eq!(c.domain, "example.com");
        assert!(c.include_subdomains && c.secure && c.http_only);
        assert_eq!(c.same_site.as_deref(), Some("Lax"));
        assert_eq!(c.expires, 0);
    }

    #[test]
    fn default_path_uses_the_request_directory() {
        let c = parse("a=; Path=relative").unwrap();
        assert_eq!(c.path, "/docs");
        assert_eq!(c.domain, "sub.example.com");
        assert!(!c.include_subdomains);
        let root =
            parse_set_cookie_header("a=".into(), "https://example.com/index".into(), NOW).unwrap();
        assert_eq!(root.path, "/");
    }

    #[test]
    fn denies_unrelated_domains_and_partial_labels() {
        for attr in [
            "example.org",
            "ub.example.com",
            "example.com.",
            "..example.com",
            "",
        ] {
            assert!(parse(&format!("a=1; Domain={attr}")).is_err());
        }
    }

    #[test]
    fn public_suffix_checks_apply_to_headers_and_imports() {
        assert!(parse("a=1; Domain=com").is_err());
        for suffix in ["com", "co.uk", "github.io"] {
            let jar = format!(r#"[{{"name":"a","value":"1","domain":".{suffix}","path":"/"}}]"#);
            assert!(read_jar(&jar).is_err());
        }
    }

    #[test]
    fn address_literals_are_host_only() {
        for host in ["127.0.0.1", "[::1]"] {
            let url = format!("http://{host}/");
            let c = parse_set_cookie_header("id=1".into(), url.clone(), NOW).unwrap();
            assert_eq!(c.domain, host);
            assert!(!c.include_subdomains);
            assert!(parse_set_cookie_header(format!("id=1; Domain={host}"), url, NOW).is_err());
        }
    }

    #[test]
    fn rejects_injection_and_insecure_scope_changes() {
        for header in [
            "bad name=1",
            "a=bad value",
            "no-equals",
            "=1",
            "a=1\r\nb=2",
            "a=1; Partitioned; Secure",
            "a=1; SameSite=None",
            "a=1; SameSite=bad",
        ] {
            assert!(parse(header).is_err());
        }
        assert!(
            parse_set_cookie_header("a=1; Secure".into(), "http://example.com".into(), NOW)
                .is_err()
        );
        let c = parse("a=1; samesite=none; Secure").unwrap();
        assert_eq!(c.same_site.as_deref(), Some("None"));
    }

    #[test]
    fn secure_and_host_prefixes_require_explicit_scope() {
        for header in [
            "__Host-a=1; Secure",
            "__Host-a=1; Path=/",
            "__Host-a=1; Path=/; Secure; Domain=sub.example.com",
            "__Secure-a=1",
        ] {
            assert!(parse(header).is_err());
        }
        assert!(parse("__Host-a=1; Path=/; Secure").is_ok());
        assert!(parse("__Secure-a=1; Secure").is_ok());
    }

    #[test]
    fn parses_cookie_dates_with_legacy_separators_and_years() {
        for date in [
            "Sun, 06 Nov 1994 08:49:37 GMT",
            "Sunday, 06-Nov-94 08:49:37 GMT",
            "Sun Nov  6 08:49:37 1994",
            "6-Nov-1994 8:49:37 GMT",
        ] {
            assert_eq!(parse_expires(date), Some(784_111_777));
        }
        assert_eq!(parse_expires("29 Feb 1900 00:00:00"), None);
        assert_eq!(parse_expires("29 Feb 2000 00:00:00"), Some(951_782_400));
        assert_eq!(parse_expires("31 Dec 9999 23:59:59"), Some(MAX_EXPIRY));
        assert_eq!(parse_expires("30 Feb 2030 10:00:00"), None);
    }

    #[test]
    fn zero_epoch_and_nonpositive_age_are_deletions() {
        for attr in [
            "Expires=Thu, 01 Jan 1970 00:00:00 GMT",
            "Expires=01 Jan 1900 00:00:00",
            "Max-Age=0",
            "Max-Age=-1",
        ] {
            let c = parse(&format!("a=1; {attr}")).unwrap();
            assert_eq!(c.expires, -1);
            assert!(!c.active(0));
        }
    }

    #[test]
    fn max_age_precedes_expires_and_saturates() {
        let c = parse("a=1; Max-Age=90; Expires=Sun, 06 Nov 1994 08:49:37 GMT").unwrap();
        assert_eq!(c.expires, NOW + 90);
        let c = parse("a=1; Max-Age=bad; Expires=Sun, 06 Nov 1994 08:49:37 GMT").unwrap();
        assert_eq!(c.expires, 784_111_777);
        assert_eq!(
            parse("a=1; Max-Age=9999999999999999999999")
                .unwrap()
                .expires,
            MAX_EXPIRY
        );
    }

    #[test]
    fn domain_scope_cannot_leak_across_labels() {
        let input = jar(&["a=1", "b=1; Domain=.example.com"]);
        let check = |url: &str| filter_cookies_for_url(input.clone(), url.into(), NOW).unwrap();
        assert_eq!(names(&check(PAGE)), ["a", "b"]);
        assert_eq!(names(&check("https://deep.sub.example.com/docs")), ["b"]);
        assert_eq!(names(&check("https://example.com/docs")), ["b"]);
        assert!(check("https://example.org/docs").is_empty());
    }

    #[test]
    fn path_match_observes_boundaries_and_stable_order() {
        let input = jar(&["a=1; Path=/", "b=1", "c=1; Path=/docs/", "d=1"]);
        let check = |url: &str| filter_cookies_for_url(input.clone(), url.into(), NOW).unwrap();
        assert_eq!(names(&check(PAGE)), ["c", "b", "d", "a"]);
        assert_eq!(
            names(&check("https://sub.example.com/docs")),
            ["b", "d", "a"]
        );
        assert_eq!(names(&check("https://sub.example.com/docset")), ["a"]);
    }

    #[test]
    fn filter_observes_secure_exact_expiry_and_session_scope() {
        let input = jar(&["a=1; Secure", "b=1; Max-Age=1", "c=1; HttpOnly"]);
        let check =
            |url: &str, time| filter_cookies_for_url(input.clone(), url.into(), time).unwrap();
        assert_eq!(names(&check(PAGE, NOW)), ["a", "b", "c"]);
        assert_eq!(names(&check("http://sub.example.com/docs", NOW + 1)), ["c"]);
        assert!(filter_cookies_for_url(input, "file:///docs".into(), NOW).is_err());
    }

    #[test]
    fn netscape_import_and_reexport_preserve_flags() {
        let netscape = "#HttpOnly_.example.com\tTRUE\t/docs\tTRUE\t0\ta\t1\n";
        let json = crate::cookies_netscape_to_json(netscape.into()).unwrap();
        let cookies = filter_cookies_for_url(json, PAGE.into(), NOW).unwrap();
        assert_eq!(names(&cookies), ["a"]);
        assert!(cookies[0].http_only && cookies[0].secure && cookies[0].include_subdomains);
        let text =
            crate::cookies_json_to_netscape(serde_json::to_string(&cookies).unwrap()).unwrap();
        assert!(text.contains("#HttpOnly_example.com\tTRUE\t/docs\tTRUE\t0\ta\t1\n"));
    }

    #[test]
    fn imported_flags_must_agree_and_values_are_validated() {
        let valid =
            r#"[{"name":"a","value":"1","domain":"example.com","path":"/","hostOnly":true}]"#;
        assert!(!read_jar(valid).unwrap()[0].include_subdomains);
        for bad in [
            valid.replace("true", "true,\"include_subdomains\":true"),
            valid.replace("\"1\"", "\"bad\\nline\""),
            valid.replace("true", "true,\"sameSite\":\"None\""),
        ] {
            assert!(read_jar(&bad).is_err());
        }
    }

    #[test]
    fn merge_replaces_by_name_domain_path_with_last_value() {
        let old = jar(&["a=1", "a=2; Path=/", "a=3; Domain=example.com"]);
        let new = jar(&["a=4; Domain=.EXAMPLE.COM", "a=5; Domain=example.com"]);
        let merged = merge_cookie_sets(old, new, 10).unwrap();
        assert_eq!(
            merged.iter().map(|c| c.value.as_str()).collect::<Vec<_>>(),
            ["1", "2", "5"]
        );
    }

    #[test]
    fn expired_replacements_remove_old_values_before_eviction() {
        let old = jar(&["a=1", "b=1", "c=1"]);
        let new = jar(&[
            "b=; Max-Age=0",
            "d=1",
            "e=1; Expires=Thu, 01 Jan 1970 00:00:01 GMT",
        ]);
        assert_eq!(
            names(&merge_cookie_sets(old.clone(), new.clone(), 3).unwrap()),
            ["a", "c", "d"]
        );
        assert_eq!(
            names(&merge_cookie_sets(old.clone(), new.clone(), 2).unwrap()),
            ["c", "d"]
        );
        assert!(merge_cookie_sets(old, new, 0).unwrap().is_empty());
    }
}
