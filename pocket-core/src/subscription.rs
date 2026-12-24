//! Network errors crossing the FFI boundary carry no server-supplied text.
use base64::{engine::general_purpose, Engine};
use flate2::read::MultiGzDecoder;
use reqwest::{header, redirect, Client, Response};
use serde::{Deserialize, Serialize};
use serde_yaml::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    io::Read,
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};
use url::Url;

const MAX_BYTES: u64 = 16 * 1024 * 1024;
const MAX_REDIRECTS: usize = 5;

#[derive(Debug, PartialEq, Eq, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum SubscriptionError {
    #[error("订阅链接无效，请检查协议、地址和端口，并移除登录信息")]
    InvalidUrl,
    #[error("订阅请求已超时，请稍后重试")]
    Timeout,
    #[error("订阅网络连接失败，请检查网络或服务器证书")]
    Network,
    #[error("订阅重定向无效或使用了不安全的协议")]
    UnsafeRedirect,
    #[error("订阅重定向超过五次")]
    TooManyRedirects,
    #[error("订阅访问被拒绝（403），请检查订阅权限")]
    Forbidden,
    #[error("订阅服务器返回异常状态（{status}）")]
    HttpStatus { status: u16 },
    #[error("订阅内容超过大小限制")]
    TooLarge,
    #[error("订阅内容为空")]
    Empty,
    #[error("订阅响应的压缩格式不受支持或数据损坏")]
    Encoding,
    #[error("订阅返回网页，可能需要登录或通过访问验证")]
    Html,
    #[error("无法解析订阅，请检查 YAML 和 proxies 列表")]
    InvalidYaml,
    #[error("第 {index} 个代理节点的格式无效，请检查名称、类型、地址和端口")]
    InvalidNode { index: u32 },
}

use SubscriptionError as Error;

fn padding(c: char) -> bool {
    c.is_whitespace() || matches!(c, '\u{200b}' | '\u{feff}')
}

fn invalid_character(c: char) -> bool {
    padding(c)
        || c.is_control()
        || matches!(c, '\\' | '<' | '>' | '"' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
}

// Check the original authority before the WHATWG parser can repair empty ports,
// empty userinfo or extra leading slashes. Keep path and query bytes untouched.
fn normalize(raw: &str) -> Result<String, Error> {
    let raw = raw.trim_matches(padding);
    let raw = raw
        .strip_prefix('<')
        .and_then(|s| s.strip_suffix('>'))
        .map(|s| s.trim_matches(padding))
        .unwrap_or(raw);
    let (scheme, rest) = raw.split_once("://").ok_or(Error::InvalidUrl)?;
    let scheme = scheme.to_ascii_lowercase();
    if !matches!(scheme.as_str(), "http" | "https") || rest.contains(invalid_character) {
        return Err(Error::InvalidUrl);
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
    if authority.is_empty() || authority.contains('@') || authority.ends_with(':') {
        return Err(Error::InvalidUrl);
    }
    let link = format!("{scheme}://{rest}");
    let url = Url::parse(&link).map_err(|_| Error::InvalidUrl)?;
    if !url.has_host()
        || url.port() == Some(0)
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(Error::InvalidUrl);
    }
    Ok(link)
}

#[uniffi::export]
pub fn normalize_subscription_url(raw: String) -> Result<String, SubscriptionError> {
    normalize(&raw)
}

fn trim_punctuation(mut s: &str) -> &str {
    loop {
        s = s.trim_end_matches(['.', ',', ';', '!']);
        if let Some(close @ (')' | ']' | '}')) = s.chars().next_back() {
            let open = match close {
                ')' => '(',
                ']' => '[',
                _ => '{',
            };
            if s.matches(open).count() < s.matches(close).count() {
                s = s.trim_end_matches(close);
                continue;
            }
        }
        return s;
    }
}

#[uniffi::export]
pub fn extract_single_subscription_url(raw: String) -> Option<String> {
    let mut links = distinct_links(&raw, 2);
    (links.len() == 1).then(|| links.remove(0))
}

pub(crate) fn extract_subscription_urls(raw: String) -> Vec<String> {
    distinct_links(&raw, usize::MAX)
}

fn distinct_links(raw: &str, limit: usize) -> Vec<String> {
    let mut found = Vec::new();
    let text = raw.trim_matches(padding);
    if text.starts_with('{')
        || (text.starts_with('[') && serde_json::from_str::<serde_json::Value>(text).is_ok())
    {
        return found;
    }
    let mut seen = HashSet::new();
    let lower = text.to_ascii_lowercase();
    let mut next = 0;
    for (i, _) in lower.match_indices("http") {
        if i < next
            || !(lower[i..].starts_with("https://") || lower[i..].starts_with("http://"))
            || i > 0 && lower.as_bytes()[i - 1].is_ascii_alphanumeric()
        {
            continue;
        }
        let tail = &text[i..];
        let end = tail
            .find(|c: char| {
                c.is_whitespace()
                    || matches!(
                        c,
                        '<' | '>'
                            | '"'
                            | '\''
                            | '\x60'
                            | '，'
                            | '。'
                            | '；'
                            | '、'
                            | '！'
                            | '？'
                            | '（'
                            | '）'
                            | '【'
                            | '】'
                            | '“'
                            | '”'
                            | '‘'
                            | '’'
                            | '《'
                            | '》'
                    )
            })
            .unwrap_or(tail.len());
        if let Ok(candidate) = normalize(trim_punctuation(&tail[..end])) {
            // Treat nested links in a query as part of one URL for JNI extraction.
            // UniFFI retains its stricter one-distinct-link policy.
            if limit == usize::MAX {
                next = i + end;
            }
            if seen.insert(candidate.clone()) {
                found.push(candidate);
                if found.len() == limit {
                    break;
                }
            }
        }
    }
    found
}

#[uniffi::export]
pub fn default_subscription_name(url: String) -> String {
    let Ok(url) = normalize(&url).and_then(|s| Url::parse(&s).map_err(|_| Error::InvalidUrl))
    else {
        return "订阅".into();
    };
    if let Some((stem, extension)) = url
        .path()
        .rsplit('/')
        .next()
        .and_then(|n| n.rsplit_once('.'))
    {
        if !stem.is_empty()
            && matches!(
                extension.to_ascii_lowercase().as_str(),
                "yaml" | "yml" | "conf" | "txt"
            )
        {
            return stem.into();
        }
    }
    url.host_str().unwrap_or("订阅").into()
}

fn redirect_url(base: &Url, location: &str) -> Result<Url, Error> {
    if location.is_empty() || location.contains(invalid_character) {
        return Err(Error::UnsafeRedirect);
    }
    // Resolve path references against the previous hop, but check any new
    // authority as written (including network-path references).
    let resolved = if location.starts_with("//") {
        format!("{}:{location}", base.scheme())
    } else if location
        .split(['/', '?', '#'])
        .next()
        .unwrap_or_default()
        .contains(':')
    {
        location.to_owned()
    } else {
        base.join(location)
            .map_err(|_| Error::UnsafeRedirect)?
            .to_string()
    };
    let checked = normalize(&resolved).map_err(|_| Error::UnsafeRedirect)?;
    let next = Url::parse(&checked).map_err(|_| Error::UnsafeRedirect)?;
    if base.scheme() == "https" && next.scheme() != "https" {
        return Err(Error::UnsafeRedirect);
    }
    Ok(next)
}

fn network_error(error: reqwest::Error) -> Error {
    if error.is_timeout() {
        Error::Timeout
    } else {
        Error::Network
    }
}

fn reject_webpage(body: &[u8]) -> Result<(), Error> {
    let body = body
        .strip_prefix(b"\xef\xbb\xbf")
        .unwrap_or(body)
        .trim_ascii_start();
    if body.is_empty() {
        return Err(Error::Empty);
    }
    let prefix = String::from_utf8_lossy(&body[..body.len().min(2048)]).to_ascii_lowercase();
    if prefix.starts_with('<')
        && [
            "<!doctype html",
            "<html",
            "<head",
            "<body",
            "<script",
            "<title",
            "<meta",
        ]
        .iter()
        .any(|tag| prefix.contains(tag))
    {
        return Err(Error::Html);
    }
    Ok(())
}

async fn read_body(
    mut response: Response,
    limit: u64,
    deadline: Instant,
) -> Result<Vec<u8>, Error> {
    if response
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(';').next())
        .is_some_and(|s| {
            matches!(
                s.trim().to_ascii_lowercase().as_str(),
                "text/html" | "application/xhtml+xml"
            )
        })
    {
        return Err(Error::Html);
    }
    if response.content_length().is_some_and(|n| n > limit) {
        return Err(Error::TooLarge);
    }
    let mut encodings = response.headers().get_all(header::CONTENT_ENCODING).iter();
    let gzip = match encodings.next() {
        None => false,
        Some(value) if value.as_bytes().eq_ignore_ascii_case(b"identity") => false,
        Some(value) if value.as_bytes().eq_ignore_ascii_case(b"gzip") => true,
        _ => return Err(Error::Encoding),
    };
    if encodings.next().is_some() {
        return Err(Error::Encoding);
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(network_error)? {
        if Instant::now() >= deadline {
            return Err(Error::Timeout);
        }
        if chunk.len() > limit as usize - bytes.len() {
            return Err(Error::TooLarge);
        }
        bytes.extend_from_slice(&chunk);
    }
    if gzip {
        let mut decoded = Vec::new();
        MultiGzDecoder::new(bytes.as_slice())
            .take(limit + 1)
            .read_to_end(&mut decoded)
            .map_err(|_| Error::Encoding)?;
        if decoded.len() as u64 > limit {
            return Err(Error::TooLarge);
        }
        bytes = decoded;
    }
    reject_webpage(&bytes)?;
    Ok(bytes)
}

async fn download(raw: String, limit: u64, deadline: Instant) -> Result<Vec<u8>, Error> {
    let mut url = Url::parse(&normalize(&raw)?).map_err(|_| Error::InvalidUrl)?;
    let client = Client::builder()
        .user_agent("mihomo")
        .http1_only()
        .no_proxy()
        .no_gzip()
        .referer(false)
        .redirect(redirect::Policy::none())
        .build()
        .map_err(network_error)?;
    for hop in 0..=MAX_REDIRECTS {
        let remaining = deadline
            .checked_duration_since(Instant::now())
            .ok_or(Error::Timeout)?;
        let response = client
            .get(url.clone())
            .header(header::ACCEPT_ENCODING, "gzip")
            .timeout(remaining)
            .send()
            .await
            .map_err(network_error)?;
        match response.status().as_u16() {
            301 | 302 | 303 | 307 | 308 => {
                if hop == MAX_REDIRECTS {
                    return Err(Error::TooManyRedirects);
                }
                let location = response
                    .headers()
                    .get(header::LOCATION)
                    .and_then(|value| value.to_str().ok())
                    .ok_or(Error::UnsafeRedirect)?;
                url = redirect_url(&url, location)?;
            }
            403 => return Err(Error::Forbidden),
            200..=299 => return read_body(response, limit, deadline).await,
            status => return Err(Error::HttpStatus { status }),
        }
    }
    Err(Error::TooManyRedirects)
}

/// Synchronous mobile API. Call from a background queue.
#[uniffi::export]
pub fn fetch_subscription(
    url: String,
    timeout_ms: u64,
    max_bytes: u64,
) -> Result<Vec<u8>, SubscriptionError> {
    let deadline = Instant::now()
        .checked_add(Duration::from_millis(timeout_ms))
        .ok_or(Error::Timeout)?;
    if timeout_ms == 0 {
        return Err(Error::Timeout);
    }
    let limit = max_bytes.min(MAX_BYTES);
    if limit == 0 {
        return Err(Error::TooLarge);
    }
    // A synchronous resolver, decompression or runtime shutdown can delay a
    // Tokio timeout. The independent receiver bounds the caller's wait as well.
    let (tx, rx) = mpsc::sync_channel(1);
    thread::Builder::new()
        .name("subscription".into())
        .spawn(move || {
            let result = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|_| Error::Network)
                .and_then(|runtime| {
                    let result = runtime.block_on(async {
                        tokio::time::timeout_at(deadline.into(), download(url, limit, deadline))
                            .await
                            .map_err(|_| Error::Timeout)?
                    });
                    runtime.shutdown_background();
                    result
                });
            let _ = tx.send(result);
        })
        .map_err(|_| Error::Network)?;
    let result = rx
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .map_err(|e| match e {
            mpsc::RecvTimeoutError::Timeout => Error::Timeout,
            mpsc::RecvTimeoutError::Disconnected => Error::Network,
        })?;
    if Instant::now() >= deadline {
        Err(Error::Timeout)
    } else {
        result
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, uniffi::Record)]
pub struct ProxyNode {
    pub name: String,
    pub proxy_type: String,
    pub server: String,
    pub port: u16,
    pub region_hint: Option<String>,
    pub config_fingerprint: String,
    pub ios_native_direct: bool,
    pub requires_mihomo_gateway: bool,
}

fn region(name: &str) -> Option<String> {
    let mut previous = None;
    for c in name.chars() {
        if ('🇦'..='🇿').contains(&c) {
            let letter = (b'A' + (c as u32 - '🇦' as u32) as u8) as char;
            if let Some(first) = previous {
                return Some(format!("{first}{letter}"));
            }
            previous = Some(letter);
        } else {
            previous = None;
        }
    }
    let upper = name.to_ascii_uppercase();
    for (code, cities) in [
        ("HK", &["香港", "HONG KONG", "HONGKONG"][..]),
        ("TW", &["台湾", "台灣", "臺灣", "台北", "TAIWAN", "TAIPEI"]),
        ("JP", &["日本", "东京", "東京", "大阪", "JAPAN", "TOKYO"]),
        ("SG", &["新加坡", "狮城", "SINGAPORE"]),
        ("US", &["美国", "美國", "洛杉矶", "纽约", "UNITED STATES"]),
        ("KR", &["韩国", "韓國", "首尔", "KOREA", "SEOUL"]),
        ("GB", &["英国", "英國", "伦敦", "LONDON"]),
        ("DE", &["德国", "德國", "GERMANY"]),
        ("CA", &["加拿大", "CANADA"]),
        ("AU", &["澳大利亚", "澳洲", "AUSTRALIA"]),
        ("CN", &["中国", "中國", "CHINA"]),
    ] {
        if cities.iter().any(|city| upper.contains(city)) {
            return Some(code.into());
        }
    }
    upper
        .split(|c: char| !c.is_ascii_alphabetic())
        .find_map(|code| match code {
            "UK" => Some("GB".into()),
            "USA" => Some("US".into()),
            "HK" | "TW" | "JP" | "SG" | "US" | "KR" | "GB" | "DE" | "FR" | "CA" | "AU" | "CN"
            | "NL" | "RU" | "IN" | "VN" | "TH" | "MY" | "BR" | "TR" | "PH" | "ID" | "MO" | "NZ"
            | "SE" | "FI" | "ES" | "IT" | "CH" | "MX" | "ZA" | "AE" | "PL" => Some(code.into()),
            _ => None,
        })
}

fn parse_node(mut node: Value) -> Option<ProxyNode> {
    node.apply_merge().ok()?;
    let field = |key: &str| {
        node.get(key)?
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    };
    let name = field("name")?;
    let proxy_type = field("type")?.to_ascii_lowercase();
    let server = field("server")?;
    let port = node.get("port")?;
    let port = match port.as_u64() {
        Some(n) => u16::try_from(n).ok()?,
        None => port.as_str()?.parse::<u16>().ok()?,
    };
    if port == 0
        || name.contains(char::is_control)
        || !proxy_type
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        || server.contains(invalid_character)
        || server.contains(['@', '/', '#', '?'])
        || (server.parse::<std::net::Ipv6Addr>().is_err() && url::Host::parse(server).is_err())
    {
        return None;
    }
    // Order-independent, including nested transport settings and credentials.
    let mut canonical = serde_json::to_value(&node).ok()?;
    canonical.sort_all_objects();
    let digest = Sha256::digest(serde_json::to_vec(&canonical).ok()?);
    let direct = matches!(proxy_type.as_str(), "socks5" | "http");
    Some(ProxyNode {
        name: name.into(),
        proxy_type,
        server: server.into(),
        port,
        region_hint: region(name),
        config_fingerprint: format!("{digest:x}"),
        ios_native_direct: direct,
        requires_mihomo_gateway: !direct,
    })
}

#[derive(Deserialize)]
struct Config {
    proxies: Vec<Value>,
}

#[uniffi::export]
pub fn parse_clash_yaml(yaml_bytes: Vec<u8>) -> Result<Vec<ProxyNode>, SubscriptionError> {
    if yaml_bytes.len() as u64 > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    reject_webpage(&yaml_bytes)?;
    let config: Config = serde_yaml::from_slice(&yaml_bytes).map_err(|_| Error::InvalidYaml)?;
    config
        .proxies
        .into_iter()
        .enumerate()
        .map(|(i, node)| {
            parse_node(node).ok_or(Error::InvalidNode {
                index: i as u32 + 1,
            })
        })
        .collect()
}

fn decode_base64(input: &str) -> Option<String> {
    let text = input.trim_end_matches('=');
    let bytes = general_purpose::STANDARD_NO_PAD
        .decode(text)
        .or_else(|_| general_purpose::URL_SAFE_NO_PAD.decode(text))
        .ok()?;
    String::from_utf8(bytes).ok()
}

// Preview only. Never return credentials, transport options or a raw link.
fn parse_uri_node(link: &str) -> Option<ProxyNode> {
    let (scheme, rest) = link.split_once("://")?;
    let (body, fragment) = rest.split_once('#').unwrap_or((rest, ""));
    let scheme = scheme.to_ascii_lowercase();
    let mut kind = scheme.as_str();
    let mut name = url::form_urlencoded::parse(format!("n={fragment}").as_bytes())
        .next()?
        .1
        .into_owned();
    let (server, port) = match kind {
        "vmess" if !body.contains('@') => {
            let config: serde_json::Value = serde_json::from_str(&decode_base64(body)?).ok()?;
            if name.is_empty() {
                name = config["ps"].as_str().unwrap_or_default().to_owned();
            }
            let port = &config["port"];
            let port = match port.as_str() {
                Some(s) => s.parse::<u16>().ok()?,
                None => u16::try_from(port.as_u64()?).ok()?,
            };
            (config["add"].as_str()?.to_owned(), port)
        }
        "ssr" => {
            let decoded = decode_base64(body)?;
            let (base, query) = decoded.split_once("/?").unwrap_or((&decoded, ""));
            let mut parts = base.rsplitn(6, ':').skip(4);
            let port = parts.next()?.parse::<u16>().ok()?;
            if let Some((_, value)) =
                url::form_urlencoded::parse(query.as_bytes()).find(|(key, _)| key == "remarks")
            {
                name = decode_base64(&value)?;
            }
            (parts.next()?.to_owned(), port)
        }
        "ss" | "vmess" | "vless" | "trojan" | "socks" | "socks5" | "http" | "https"
        | "hysteria" | "hy2" | "hysteria2" | "tuic" | "anytls" | "wireguard" => {
            kind = match kind {
                "socks" => "socks5",
                "hy2" => "hysteria2",
                "https" => "http",
                _ => kind,
            };
            let authority = if kind == "ss" && !body.contains('@') {
                decode_base64(body.split('?').next()?.trim_end_matches('/'))?
            } else {
                body.to_owned()
            };
            // A non-special scheme retains explicitly supplied default ports.
            let url = Url::parse(&format!("proxy://{authority}")).ok()?;
            (url.host_str()?.to_owned(), url.port()?)
        }
        _ => return None,
    };
    if name.is_empty() {
        name = kind.to_owned();
    }
    let mut node = parse_node(
        serde_yaml::to_value(serde_json::json!({
            "name":name, "type":kind, "server":server, "port":port
        }))
        .ok()?,
    )?;
    node.config_fingerprint = format!("{:x}", Sha256::digest(link.as_bytes()));
    Some(node)
}

fn parse_text(text: &str) -> Result<(&'static str, Vec<ProxyNode>), Error> {
    let text = text.trim_matches(padding);
    let mut lines = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .peekable();
    if lines
        .peek()
        .and_then(|line| line.split_once("://"))
        .is_some_and(|(s, _)| s.bytes().all(|c| c.is_ascii_alphanumeric()))
    {
        let nodes = lines
            .enumerate()
            .map(|(i, line)| {
                parse_uri_node(line).ok_or(Error::InvalidNode {
                    index: i as u32 + 1,
                })
            })
            .collect::<Result<_, _>>()?;
        Ok(("uri", nodes))
    } else {
        Ok(("clash", parse_clash_yaml(text.as_bytes().to_vec())?))
    }
}

pub(crate) fn parse_subscription_payload(
    payload: String,
) -> Result<(&'static str, Vec<ProxyNode>), Error> {
    if payload.len() as u64 > MAX_BYTES {
        return Err(Error::TooLarge);
    }
    if !payload.contains(':') {
        let mut compact = payload;
        compact.retain(|c| !padding(c));
        let text = decode_base64(&compact).ok_or(Error::Encoding)?;
        return Ok(("base64", parse_text(&text)?.1));
    }
    parse_text(&payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{write::GzEncoder, Compression};
    use std::{
        io::{BufRead, BufReader, Write},
        net::{TcpListener, TcpStream},
    };

    #[test]
    fn preview_clash_uri_and_base64_without_exposing_login() {
        let yaml = "proxies: [{name: 测试, type: socks5, server: 203.0.113.48, port: 18080}]";
        let (kind, nodes) = parse_subscription_payload(yaml.into()).unwrap();
        assert_eq!((kind, nodes.len()), ("clash", 1));
        let vmess = general_purpose::STANDARD
            .encode(r#"{"ps":"示例","add":"sub.example.com","port":"18080"}"#);
        let text = format!("socks5://demo@203.0.113.48:18080#%E6%B5%8B%E8%AF%95\nvmess://{vmess}");
        let (kind, items) = parse_subscription_payload(text.clone()).unwrap();
        assert_eq!((kind, items.len()), ("uri", 2));
        assert_eq!(items[0].name, "测试");
        assert_eq!(items[1].name, "示例");
        assert!(!serde_json::to_string(&items).unwrap().contains("demo"));
        let encoded = general_purpose::URL_SAFE_NO_PAD.encode(text);
        assert_eq!(
            parse_subscription_payload(encoded).unwrap(),
            ("base64", items)
        );
        assert!(parse_subscription_payload("socks5://sub.example.com:0".into()).is_err());
    }

    #[test]
    fn extraction_preserves_distinct_order() {
        let a = "https://sub.example.com/a";
        let b = "https://sub.example.com/b";
        assert_eq!(extract_subscription_urls(format!("{a}，{b} {a}")), [a, b]);
        let nested = format!("{a}?next={b}");
        assert_eq!(extract_subscription_urls(nested.clone()), [nested]);
    }

    #[test]
    fn clipboard_preserves_path_and_query_and_rejects_ambiguous_authority() {
        let raw =
            "\u{200b}\u{3000}<\u{feff} HTTPs://sub.example.com:65535/AbC%2f?Tag=zB9+/= >\u{a0}\r\n";
        assert_eq!(
            normalize_subscription_url(raw.into()).unwrap(),
            "https://sub.example.com:65535/AbC%2f?Tag=zB9+/="
        );
        assert!(normalize("http://[::1]:1/").is_ok());
        for raw in [
            "https://user:pass@sub.example.com",
            "https://@sub.example.com",
            "https:///sub.example.com",
            "https://sub.example.com:",
            "https://sub.example.com:0",
            "https://sub.example.com:65536",
            "https://sub.example.com:1.2",
            "https://sub.example.com:abc",
            "ssh://sub.example.com",
            "https://sub.example.com/a b",
            "https://sub.example.com/x\u{200b}y",
            "https://sub.example.com/x\0y",
            "https://sub.example.com/\ty",
        ] {
            assert_eq!(normalize(raw), Err(Error::InvalidUrl));
        }
    }

    #[test]
    fn extracts_only_one_distinct_link_and_names_it() {
        let link = "https://sub.example.com/Feed.YML?Name=Demo";
        assert_eq!(
            extract_single_subscription_url(format!("订阅地址：<{link}>，请保存。{link}。"))
                .as_deref(),
            Some(link)
        );
        assert_eq!(
            extract_single_subscription_url(format!("{link} https://other.example.com")),
            None
        );
        assert_eq!(
            extract_single_subscription_url(format!(r#"{{"url":"{link}"}}"#)),
            None
        );
        assert_eq!(default_subscription_name(link.into()), "Feed");
        assert_eq!(
            default_subscription_name("https://sub.example.com/opaque".into()),
            "sub.example.com"
        );
    }

    fn serve(count: usize, respond: impl Fn(usize, &mut TcpStream) + Send + 'static) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        thread::spawn(move || {
            for i in 0..count {
                let (mut socket, _) = listener.accept().unwrap();
                socket
                    .set_read_timeout(Some(Duration::from_secs(5)))
                    .unwrap();
                let mut headers = String::new();
                let mut reader = BufReader::new(&socket);
                while !headers.ends_with("\r\n\r\n") {
                    if reader.read_line(&mut headers).unwrap() == 0 {
                        return;
                    }
                }
                assert!(headers
                    .to_ascii_lowercase()
                    .contains("\r\nuser-agent: mihomo\r\n"));
                assert!(!headers.to_ascii_lowercase().contains("\r\nreferer:"));
                respond(i, &mut socket);
            }
        });
        format!("http://{address}/feed?Tag=Demo")
    }

    fn single(response: &'static [u8]) -> Result<Vec<u8>, Error> {
        let url = serve(1, move |_, socket| socket.write_all(response).unwrap());
        fetch_subscription(url, 5000, u64::MAX)
    }

    fn gzip(data: &[u8]) -> Vec<u8> {
        let mut encoder = GzEncoder::new(Vec::new(), Compression::fast());
        encoder.write_all(data).unwrap();
        encoder.finish().unwrap()
    }

    const REDIRECT: &[u8] = b"HTTP/1.1 302 Found\r\nLocation: /other.yml\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

    #[test]
    fn http_11_302_to_http_10_gzip() {
        let body = b"proxies: []\n";
        let url = serve(2, move |i, socket| {
            if i == 0 {
                socket.write_all(REDIRECT).unwrap();
            } else {
                socket
                    .write_all(b"HTTP/1.0 200 OK\r\nContent-Encoding: gzip\r\n\r\n")
                    .unwrap();
                socket.write_all(&gzip(body)).unwrap();
            }
        });
        assert_eq!(fetch_subscription(url, 5000, MAX_BYTES).unwrap(), body);
    }

    #[test]
    fn http_11_chunked_and_size_limits() {
        assert_eq!(single(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n1\r\nc\r\n0\r\n\r\n").unwrap(), b"abc");
        assert_eq!(
            single(b"HTTP/1.1 200 OK\r\nContent-Length: 16777217\r\n\r\n"),
            Err(Error::TooLarge)
        );
        let url = serve(1, |_, socket| {
            socket
                .write_all(b"HTTP/1.0 200 OK\r\nContent-Encoding: gzip\r\n\r\n")
                .unwrap();
            socket.write_all(&gzip(&[b'a'; 8192])).unwrap();
        });
        assert_eq!(fetch_subscription(url, 5000, 512), Err(Error::TooLarge));
    }

    #[test]
    fn html_forbidden_and_error_privacy() {
        assert_eq!(
            single(b"HTTP/1.1 200 OK\r\nContent-Type: Text/Html; charset=UTF-8\r\n\r\n"),
            Err(Error::Html)
        );
        assert_eq!(
            single(b"HTTP/1.0 200 OK\r\n\r\n\xef\xbb\xbf \n<!DOCTYPE html>"),
            Err(Error::Html)
        );
        let error = single(b"HTTP/1.0 403 Forbidden\r\n\r\nTag=Demo").unwrap_err();
        assert_eq!(error, Error::Forbidden);
        for term in ["127.0.0.1", "http", "Demo", "feed"] {
            assert!(!format!("{error:?} {error}").contains(term));
        }
        assert_eq!(
            single(b"HTTP/1.0 200 OK\r\nContent-Encoding: gzip\r\n\r\nbad"),
            Err(Error::Encoding)
        );
    }

    #[test]
    fn redirect_limit_and_scheme_policy() {
        let url = serve(6, |_, socket| socket.write_all(REDIRECT).unwrap());
        assert_eq!(
            fetch_subscription(url, 5000, MAX_BYTES),
            Err(Error::TooManyRedirects)
        );
        let base = Url::parse("http://sub.example.com/").unwrap();
        let https = redirect_url(&base, "https://next.example.com/path").unwrap();
        assert_eq!(redirect_url(&https, "../file").unwrap().path(), "/file");
        for invalid in [
            "http://sub.example.com/",
            "file:///data",
            "//user@sub.example.com",
            "//@sub.example.com",
            "//sub.example.com:0",
        ] {
            assert_eq!(redirect_url(&https, invalid), Err(Error::UnsafeRedirect));
        }
    }

    #[test]
    fn fifth_redirect_is_allowed_and_errors_stay_local() {
        let url = serve(6, |i, socket| {
            socket
                .write_all(if i == 5 {
                    b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
                } else {
                    REDIRECT
                })
                .unwrap();
        });
        assert_eq!(fetch_subscription(url, 5000, 2).unwrap(), b"ok");
        assert_eq!(
            single(b"HTTP/1.1 302 Found\r\nLocation: file:///private\r\n\r\n"),
            Err(Error::UnsafeRedirect)
        );
        assert_eq!(
            single(b"HTTP/1.0 503 Unavailable\r\n\r\n"),
            Err(Error::HttpStatus { status: 503 })
        );
        assert_eq!(single(b"HTTP/1.0 200 OK\r\n\r\n"), Err(Error::Empty));
    }

    #[test]
    fn total_deadline_survives_continuous_activity() {
        let url = serve(1, |_, socket| {
            let _ = socket.write_all(b"HTTP/1.0 200 OK\r\n\r\n");
            for _ in 0..40 {
                if socket.write_all(b"x").is_err() {
                    break;
                }
                thread::sleep(Duration::from_millis(40));
            }
        });
        let start = Instant::now();
        assert_eq!(fetch_subscription(url, 250, 1024), Err(Error::Timeout));
        assert!(start.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn parses_mihomo_nodes_flags_and_transport_capabilities() {
        let yaml = r#"
defaults: &server
  server: 203.0.113.48
  port: 18080
proxies:
  - { <<: *server, name: "🇯🇵 Tokyo 1", type: SOCKS5 }
  - { name: "HK-1", type: http, server: sub.example.com, port: "18080" }
  - { <<: *server, name: "新加坡", type: vless }
  - { <<: *server, name: "demo", type: hysteria2 }
  - { <<: *server, name: "demo", type: trojan }
  - { <<: *server, name: "demo", type: ss }
"#;
        let nodes = parse_clash_yaml(yaml.as_bytes().to_vec()).unwrap();
        assert_eq!(nodes.len(), 6);
        assert_eq!(nodes[0].proxy_type, "socks5");
        assert_eq!(nodes[0].server, "203.0.113.48");
        assert_eq!(nodes[1].port, 18080);
        for (node, expected) in nodes.iter().zip(["JP", "HK", "SG"]) {
            assert_eq!(node.region_hint.as_deref(), Some(expected));
        }
        assert_eq!(nodes[3].region_hint, None);
        for (index, node) in nodes.iter().enumerate() {
            assert_eq!(node.ios_native_direct, index < 2);
            assert_eq!(node.requires_mihomo_gateway, index >= 2);
            assert_eq!(node.config_fingerprint.len(), 64);
        }
    }

    #[test]
    fn yaml_fingerprint_ignores_mapping_order_but_includes_options() {
        let parse = |line: &str| {
            parse_clash_yaml(format!("proxies:\n  - {line}").into_bytes())
                .unwrap()
                .remove(0)
        };
        let a =
            parse("{name: Demo, type: ss, port: 80, server: sub.example.com, opts: {x: 1, y: 2}}");
        let b =
            parse("{server: sub.example.com, type: ss, opts: {y: 2, x: 1}, name: Demo, port: 80}");
        let c =
            parse("{server: sub.example.com, type: ss, opts: {y: 3, x: 1}, name: Demo, port: 80}");
        assert_eq!(a.config_fingerprint, b.config_fingerprint);
        assert_ne!(a.config_fingerprint, c.config_fingerprint);
        assert_eq!(
            parse_clash_yaml(b"missing: []".to_vec()),
            Err(Error::InvalidYaml)
        );
        assert_eq!(
            parse_clash_yaml(
                b"proxies: [{name: Demo, type: ss, server: sub.example.com, port: 99999}]".to_vec()
            ),
            Err(Error::InvalidNode { index: 1 })
        );
    }
}
