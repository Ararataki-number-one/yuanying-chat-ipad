//! Versioned, self-contained environment files and stateless import/export codecs.
use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Nonce,
};
use argon2::{Algorithm, Argon2, Params, Version};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use data_encoding::{BASE32, BASE32_NOPAD};
use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha1::Sha1;
use std::fmt::Write;
use zeroize::Zeroizing;

const VERSION: &str = "PCENV.v2";
const MAX_BYTES: usize = 16 * 1024 * 1024;
const TAG_BYTES: usize = 16;
const MAX_SEALED: usize = VERSION.len() + 3 + 22 + 16 + ((MAX_BYTES + TAG_BYTES) * 4).div_ceil(3);

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum VaultError {
    #[error("环境数据应为有效的 JSON 对象")]
    InvalidEnvironment,
    #[error("数据超过大小限制")]
    TooLarge,
    #[error("加密口令不能为空")]
    EmptyPassphrase,
    #[error("无法生成安全随机数")]
    RandomSource,
    #[error("无法完成加密操作")]
    Encryption,
    #[error("环境包格式无效或版本不受支持")]
    InvalidEnvelope,
    #[error("口令错误或环境包已被篡改")]
    Authentication,
    #[error("TOTP 密钥不是有效的 Base32")]
    InvalidSecret,
    #[error("Cookie 格式或字段无效")]
    InvalidCookie,
}

fn check_bundle(text: &str) -> Result<(), VaultError> {
    if text.len() > MAX_BYTES {
        return Err(VaultError::TooLarge);
    }
    match serde_json::from_str::<serde_json::Value>(text) {
        Ok(serde_json::Value::Object(_)) => Ok(()),
        _ => Err(VaultError::InvalidEnvironment),
    }
}

fn cipher(passphrase: &str, salt: &[u8; 16]) -> Result<Aes256Gcm, VaultError> {
    if passphrase.is_empty() {
        return Err(VaultError::EmptyPassphrase);
    }
    // v2 fixes the cost on both platforms. An imported file cannot raise it.
    let params = Params::new(19_456, 2, 1, Some(32)).map_err(|_| VaultError::Encryption)?;
    let mut key = Zeroizing::new([0; 32]);
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(passphrase.as_bytes(), salt, &mut *key)
        .map_err(|_| VaultError::Encryption)?;
    Ok(Aes256Gcm::new((&*key).into()))
}

/// Encrypt a UTF-8 JSON object without reserializing its contents.
#[uniffi::export]
pub fn seal_environment_bundle(
    bundle_json: String,
    passphrase: String,
) -> Result<String, VaultError> {
    let passphrase = Zeroizing::new(passphrase);
    let bundle = Zeroizing::new(bundle_json);
    check_bundle(&bundle)?;
    let mut salt = [0; 16];
    let mut nonce = [0; 12];
    getrandom::getrandom(&mut salt).map_err(|_| VaultError::RandomSource)?;
    getrandom::getrandom(&mut nonce).map_err(|_| VaultError::RandomSource)?;
    let ciphertext = cipher(&passphrase, &salt)?
        .encrypt(
            Nonce::from_slice(&nonce),
            Payload {
                msg: bundle.as_bytes(),
                aad: VERSION.as_bytes(),
            },
        )
        .map_err(|_| VaultError::Encryption)?;
    Ok(format!(
        "{VERSION}.{}.{}.{}",
        B64.encode(salt),
        B64.encode(nonce),
        B64.encode(ciphertext)
    ))
}

fn decode_fixed<const N: usize>(field: &str) -> Result<[u8; N], VaultError> {
    let mut bytes = [0; N];
    if B64.decode_slice(field, &mut bytes) != Ok(N) {
        return Err(VaultError::InvalidEnvelope);
    }
    Ok(bytes)
}

/// Authenticate the entire file before returning any plaintext.
#[uniffi::export]
pub fn open_environment_bundle(
    sealed_text: String,
    passphrase: String,
) -> Result<String, VaultError> {
    let passphrase = Zeroizing::new(passphrase);
    if sealed_text.len() > MAX_SEALED {
        return Err(VaultError::TooLarge);
    }
    let fields = sealed_text
        .strip_prefix(VERSION)
        .and_then(|s| s.strip_prefix('.'))
        .ok_or(VaultError::InvalidEnvelope)?;
    let (salt, rest) = fields.split_once('.').ok_or(VaultError::InvalidEnvelope)?;
    let (nonce, ciphertext) = rest.split_once('.').ok_or(VaultError::InvalidEnvelope)?;
    let salt = decode_fixed::<16>(salt)?;
    let nonce = decode_fixed::<12>(nonce)?;
    let bytes = B64
        .decode(ciphertext)
        .map_err(|_| VaultError::InvalidEnvelope)?;
    if bytes.len() < TAG_BYTES {
        return Err(VaultError::InvalidEnvelope);
    }
    let plaintext = cipher(&passphrase, &salt)?
        .decrypt(
            Nonce::from_slice(&nonce),
            Payload {
                msg: &bytes,
                aad: VERSION.as_bytes(),
            },
        )
        .map_err(|_| VaultError::Authentication)?;
    let bundle = String::from_utf8(plaintext).map_err(|_| VaultError::InvalidEnvironment)?;
    check_bundle(&bundle)?;
    Ok(bundle)
}

#[derive(Serialize, uniffi::Record)]
pub struct TotpCode {
    pub code: String,
    pub remaining_seconds: u32,
}

/// RFC 6238, SHA-1, six digits. A new interval starts with 30 seconds left.
#[uniffi::export]
pub fn generate_totp(secret_base32: String, unix_seconds: u64) -> Result<TotpCode, VaultError> {
    let mut encoded = Zeroizing::new(secret_base32);
    encoded.retain(|c| !c.is_whitespace());
    encoded.make_ascii_uppercase();
    // The padded codec also accepts concatenated streams. A TOTP key has one stream.
    let raw = encoded.trim_end_matches('=');
    if raw.is_empty() || raw.contains('=') {
        return Err(VaultError::InvalidSecret);
    }
    let encoding = if encoded.ends_with('=') {
        &BASE32
    } else {
        &BASE32_NOPAD
    };
    let secret = Zeroizing::new(
        encoding
            .decode(encoded.as_bytes())
            .map_err(|_| VaultError::InvalidSecret)?,
    );
    let mut mac =
        <Hmac<Sha1> as Mac>::new_from_slice(&secret).map_err(|_| VaultError::InvalidSecret)?;
    mac.update(&(unix_seconds / 30).to_be_bytes());
    let digest = mac.finalize().into_bytes();
    let offset = usize::from(digest[19] & 0x0f);
    let mut bytes = [0; 4];
    bytes.copy_from_slice(&digest[offset..offset + 4]);
    let number = (u32::from_be_bytes(bytes) & 0x7fff_ffff) % 1_000_000;
    Ok(TotpCode {
        code: format!("{number:06}"),
        remaining_seconds: 30 - (unix_seconds % 30) as u32,
    })
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Cookie {
    domain: String,
    #[serde(alias = "includeSubdomains")]
    include_subdomains: bool,
    path: String,
    secure: bool,
    expires: u64,
    name: String,
    value: String,
    #[serde(default, alias = "httpOnly")]
    http_only: bool,
}

pub(crate) fn valid_domain(domain: &str, subdomains: bool) -> bool {
    if domain.starts_with('.') && !subdomains {
        return false;
    }
    let host = domain.strip_prefix('.').unwrap_or(domain);
    if host.len() > 253 || !host.is_ascii() {
        return false;
    }
    match url::Host::parse(host) {
        Ok(url::Host::Domain(parsed)) => {
            host.eq_ignore_ascii_case(&parsed)
                && (!subdomains || host.contains('.'))
                && host.split('.').all(|label| {
                    (1..=63).contains(&label.len())
                        && !label.starts_with('-')
                        && !label.ends_with('-')
                        && label
                            .bytes()
                            .all(|c| c.is_ascii_alphanumeric() || c == b'-')
                })
        }
        Ok(url::Host::Ipv4(ip)) => !subdomains && host == ip.to_string(),
        Ok(url::Host::Ipv6(_)) => !subdomains,
        Err(_) => false,
    }
}

impl Cookie {
    fn validate(&self) -> Result<(), VaultError> {
        if !valid_domain(&self.domain, self.include_subdomains)
            || !self.path.starts_with('/')
            || !self
                .path
                .bytes()
                .all(|c| (0x20..=0x7e).contains(&c) && c != b';')
            || self.expires > 253_402_300_799
            || !crate::cookie_engine::valid_pair(&self.name, &self.value)
            || (self.name.starts_with("__Secure-") && !self.secure)
            || (self.name.starts_with("__Host-")
                && (!self.secure || self.include_subdomains || self.path != "/"))
        {
            return Err(VaultError::InvalidCookie);
        }
        Ok(())
    }

    fn from_line(line: &str) -> Result<Self, VaultError> {
        let http_only = line.starts_with("#HttpOnly_");
        let line = line.strip_prefix("#HttpOnly_").unwrap_or(line);
        let mut fields = line.split('\t');
        let mut next = || fields.next().ok_or(VaultError::InvalidCookie);
        let boolean = |value| match value {
            "TRUE" => Ok(true),
            "FALSE" => Ok(false),
            _ => Err(VaultError::InvalidCookie),
        };
        let domain = next()?.to_owned();
        let include_subdomains = boolean(next()?)?;
        let path = next()?.to_owned();
        let secure = boolean(next()?)?;
        let expires = next()?;
        if !expires.bytes().all(|c| c.is_ascii_digit()) {
            return Err(VaultError::InvalidCookie);
        }
        let cookie = Self {
            domain,
            include_subdomains,
            path,
            secure,
            expires: expires.parse().map_err(|_| VaultError::InvalidCookie)?,
            name: next()?.to_owned(),
            value: next()?.to_owned(),
            http_only,
        };
        if fields.next().is_some() {
            return Err(VaultError::InvalidCookie);
        }
        cookie.validate()?;
        Ok(cookie)
    }
}

#[uniffi::export]
pub fn cookies_json_to_netscape(cookies_json: String) -> Result<String, VaultError> {
    if cookies_json.len() > MAX_BYTES {
        return Err(VaultError::TooLarge);
    }
    let cookies: Vec<Cookie> =
        serde_json::from_str(&cookies_json).map_err(|_| VaultError::InvalidCookie)?;
    let mut output = String::from("# Netscape HTTP Cookie File\n");
    let flag = |value| if value { "TRUE" } else { "FALSE" };
    for c in cookies {
        c.validate()?;
        if c.http_only {
            output.push_str("#HttpOnly_");
        }
        writeln!(
            output,
            "{}\t{}\t{}\t{}\t{}\t{}\t{}",
            c.domain,
            flag(c.include_subdomains),
            c.path,
            flag(c.secure),
            c.expires,
            c.name,
            c.value
        )
        .map_err(|_| VaultError::InvalidCookie)?;
    }
    Ok(output)
}

#[uniffi::export]
pub fn cookies_netscape_to_json(netscape: String) -> Result<String, VaultError> {
    if netscape.len() > MAX_BYTES {
        return Err(VaultError::TooLarge);
    }
    let mut output = String::from("[");
    for line in netscape.trim_start_matches('\u{feff}').lines() {
        if line.is_empty() || (line.starts_with('#') && !line.starts_with("#HttpOnly_")) {
            continue;
        }
        let cookie = Cookie::from_line(line)?;
        if output.len() > 1 {
            output.push(',');
        }
        output.push_str(&serde_json::to_string(&cookie).map_err(|_| VaultError::InvalidCookie)?);
        if output.len() >= MAX_BYTES {
            return Err(VaultError::TooLarge);
        }
    }
    output.push(']');
    Ok(output)
}

/// Compare only network origins. Never treat two invalid or opaque URLs as equal.
#[uniffi::export]
pub fn vault_origin_matches(saved_origin: String, current_url: String) -> bool {
    fn origin(input: &str) -> Option<url::Origin> {
        let (scheme, rest) = input.split_once("://")?;
        if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
            return None;
        }
        if rest.starts_with('/')
            || input.contains('\\')
            || input.chars().any(|c| c.is_control() || c.is_whitespace())
        {
            return None;
        }
        let url = url::Url::parse(input).ok()?;
        if !matches!(url.scheme(), "https" | "http")
            || url.host().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
        {
            return None;
        }
        Some(url.origin())
    }
    origin(&saved_origin)
        .zip(origin(&current_url))
        .is_some_and(|(a, b)| a == b)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn origins_normalize_case_and_default_ports() {
        assert!(vault_origin_matches(
            "HTTPS://Sub.EXAMPLE.com:443".into(),
            "https://sub.example.com/login?next=home".into()
        ));
        assert!(vault_origin_matches(
            "http://[::1]".into(),
            "http://[::1]:80/".into()
        ));
    }

    #[test]
    fn autofill_rejects_mismatched_schemes_ports_and_hosts() {
        for url in [
            "http://sub.example.com",
            "https://sub.example.com:8443",
            "https://child.sub.example.com",
            "https://sub.example.com.example.org",
            "https://example.org@sub.example.com",
            "https://sub.example.com@example.org",
        ] {
            assert!(!vault_origin_matches(
                "https://sub.example.com".into(),
                url.into()
            ));
        }
    }

    #[test]
    fn malformed_and_opaque_origins_never_match() {
        for url in [
            "",
            "null",
            "file:///demo",
            "https:example.com",
            "https:///example.com",
            "data:text/plain,demo",
            "https://sub.exa\nmple.com",
            "https://example.com\\demo",
        ] {
            assert!(!vault_origin_matches(url.into(), url.into()));
        }
    }

    #[test]
    fn pcenv_v2_round_trip_randomness_and_authentication() {
        let text = r#"{ "host": "sub.example.com", "name": "示例" }"#;
        let seal = || seal_environment_bundle(text.into(), "demo".into()).unwrap();
        let first = seal();
        let second = seal();
        assert!(!first.contains("sub.example.com"));
        assert!(first.starts_with("PCENV.v2."));
        let fields: Vec<_> = first.split('.').collect();
        let other: Vec<_> = second.split('.').collect();
        assert_eq!(fields.len(), 5);
        assert_ne!(fields[2], other[2]);
        assert_ne!(fields[3], other[3]);
        assert_eq!(
            open_environment_bundle(first.clone(), "demo".into()).unwrap(),
            text
        );
        assert!(matches!(
            open_environment_bundle(first.clone(), "wrong".into()),
            Err(VaultError::Authentication)
        ));
        let mut ciphertext = B64.decode(fields[4]).unwrap();
        ciphertext[0] ^= 1;
        let altered = format!("{}.{}", fields[..4].join("."), B64.encode(ciphertext));
        assert!(matches!(
            open_environment_bundle(altered, "demo".into()),
            Err(VaultError::Authentication)
        ));
        assert!(matches!(
            open_environment_bundle(first.replace("v2", "v1"), "demo".into()),
            Err(VaultError::InvalidEnvelope)
        ));
    }

    #[test]
    fn pcenv_v2_independent_node_crypto_vector() {
        // Generated with Node crypto.argon2Sync and createCipheriv on synthetic inputs.
        let fixture = concat!(
            "PCENV.v2.AAECAwQFBgcICQoLDA0ODw.EBESExQVFhcYGRob.",
            "EON0eJ9l9oKlRbgcDqWQW_mCtWAnmuDXr7Fpe0EbNoQv0wZuTqBzjZEh"
        );
        assert_eq!(
            open_environment_bundle(fixture.into(), "demo-短语".into()).unwrap(),
            r#"{"host":"sub.example.com"}"#
        );
    }

    #[test]
    fn pcenv_rejects_malformed_inputs() {
        for text in ["", "{", "[]", "null", "{}{}"] {
            assert!(matches!(
                seal_environment_bundle(text.into(), "demo".into()),
                Err(VaultError::InvalidEnvironment)
            ));
        }
        assert!(matches!(
            seal_environment_bundle("{}".into(), String::new()),
            Err(VaultError::EmptyPassphrase)
        ));
        for text in ["", "PCENV.v2", "PCENV.v2.AA.AA.AA", "PCENV.v2...."] {
            assert!(matches!(
                open_environment_bundle(text.into(), "demo".into()),
                Err(VaultError::InvalidEnvelope)
            ));
        }
    }

    #[test]
    fn rfc6238_appendix_b_all_sha1_vectors() {
        // Public RFC test sequence. Six digits use the same truncation modulo 10^6.
        let input = BASE32_NOPAD.encode(b"12345678901234567890");
        let spaced = format!("{} {}", input[..16].to_ascii_lowercase(), &input[16..]);
        for (seconds, expected) in [
            (59, "287082"),
            (1_111_111_109, "081804"),
            (1_111_111_111, "050471"),
            (1_234_567_890, "005924"),
            (2_000_000_000, "279037"),
            (20_000_000_000, "353130"),
        ] {
            let token = generate_totp(spaced.clone(), seconds).unwrap();
            assert_eq!(token.code, expected);
            assert_eq!(token.remaining_seconds, 30 - (seconds % 30) as u32);
        }
        assert_eq!(generate_totp(input, 30).unwrap().remaining_seconds, 30);
    }

    #[test]
    fn totp_accepts_canonical_padding_and_rejects_invalid_base32() {
        let secret = b"synthetic test";
        let padded = generate_totp(BASE32.encode(secret), 29).unwrap();
        let plain = generate_totp(BASE32_NOPAD.encode(secret), 0).unwrap();
        assert_eq!(plain.code, padded.code);
        assert_eq!(padded.remaining_seconds, 1);
        for input in [
            "",
            "  ",
            "1",
            "A",
            "AA=",
            "========",
            "AA======AA======",
            "%%%%",
        ] {
            assert!(matches!(
                generate_totp(input.into(), 0),
                Err(VaultError::InvalidSecret)
            ));
        }
    }

    #[test]
    fn cookies_preserve_scope_http_only_and_empty_values() {
        let tsv = concat!(
            "# Netscape HTTP Cookie File\n",
            "#HttpOnly_.example.com\tTRUE\t/demo\tTRUE\t2000000000\tid\tdemo=1\n",
            "sub.example.com\tFALSE\t/\tFALSE\t0\tempty\t\n"
        );
        let json = cookies_netscape_to_json(tsv.replace('\n', "\r\n")).unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(parsed[0]["http_only"], true);
        assert_eq!(parsed[0]["include_subdomains"], true);
        assert_eq!(parsed[1]["http_only"], false);
        assert_eq!(parsed[1]["expires"], 0);
        assert_eq!(cookies_json_to_netscape(json).unwrap(), tsv);
    }

    #[test]
    fn cookies_reject_invalid_fields_and_injection() {
        let valid = "example.com\tFALSE\t/\tTRUE\t0\tid\tdemo";
        for bad in [
            valid.replace("example.com", "a..example.com"),
            valid.replace("example.com", "example.com:123"),
            valid.replace("example.com", ".example.com"),
            valid.replace("FALSE", "1"),
            valid.replace('/', "relative"),
            valid.replace('0', "-1"),
            valid.replace("id", "a b"),
            valid.replace("demo", "bad;demo"),
            valid.replace("demo", "bad\tdemo"),
            valid.replace("id", "__Host-id").replace("TRUE", "FALSE"),
            "example.com\tFALSE".to_string(),
        ] {
            assert!(matches!(
                cookies_netscape_to_json(bad),
                Err(VaultError::InvalidCookie)
            ));
        }
        let json = cookies_netscape_to_json(valid.into()).unwrap();
        for bad in [
            json.replace("demo", "demo\\nid"),
            json.replace("demo", "demo\\tid"),
            json.replace("false", "null"),
            json.replace('{', "{\"unknown\":true,"),
            "{}".to_string(),
        ] {
            assert!(matches!(
                cookies_json_to_netscape(bad),
                Err(VaultError::InvalidCookie)
            ));
        }
    }
}
