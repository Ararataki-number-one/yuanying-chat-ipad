//! Private JNI C ABI. All handles and table accesses stay on the caller's thread.
//! Java receives only JSON and fixed errors, never a Rust reference or a raw diagnostic.
#![allow(unsafe_code)]

use crate::{
    adblock::{adblock_rule_count, should_block_url},
    fingerprint::{
        compile_fingerprint_profile,
        compile_injection_script as render_fingerprint_injection_script,
        evaluate_self_check as evaluate_fingerprint_self_check,
    },
    subscription::{
        extract_subscription_urls, normalize_subscription_url as clean_subscription_url,
        parse_subscription_payload,
    },
    vault::{generate_totp, open_environment_bundle, seal_environment_bundle},
};
use serde::Serialize;
use serde_json::{json, ser::Formatter};
use std::{
    ffi::{c_char, c_void, CStr},
    io::{self, Write},
    panic::{catch_unwind, UnwindSafe},
    ptr,
};
use zeroize::Zeroizing;

type Env = *mut *const *const c_void;
type Object = *mut c_void;
type NewStringUtf = unsafe extern "system" fn(Env, *const c_char) -> Object;
type GetStringUtfChars = unsafe extern "system" fn(Env, Object, *mut u8) -> *const c_char;
type ReleaseStringUtfChars = unsafe extern "system" fn(Env, Object, *const c_char);

struct Jni {
    env: Env,
    new: NewStringUtf,
    get: GetStringUtfChars,
    release: ReleaseStringUtfChars,
}

impl Jni {
    fn optional(&self, string: Object) -> Result<Option<String>, Failure> {
        (!string.is_null()).then(|| self.read(string)).transpose()
    }

    fn json<T: serde::de::DeserializeOwned>(&self, string: Object) -> Result<T, Failure> {
        checked(serde_json::from_str(&self.read(string)?))
    }

    // SAFETY: only called from JVM-provided static method entry points.
    unsafe fn from_env(env: Env) -> Option<Self> {
        // JNINativeInterface_ in both the JDK and Android NDK reserves slots 0..3.
        let table = *env.as_ref()?;
        if table.is_null() {
            return None;
        }
        let new = *table.add(167);
        let get = *table.add(169);
        let release = *table.add(170);
        if new.is_null() || get.is_null() || release.is_null() {
            return None;
        }
        Some(Self {
            env,
            new: std::mem::transmute::<*const c_void, NewStringUtf>(new),
            get: std::mem::transmute::<*const c_void, GetStringUtfChars>(get),
            release: std::mem::transmute::<*const c_void, ReleaseStringUtfChars>(release),
        })
    }

    fn read(&self, string: Object) -> Result<String, Failure> {
        if string.is_null() {
            return Err(Failure::Invalid);
        }
        struct Chars<'a>(&'a Jni, Object, *const c_char);
        impl Drop for Chars<'_> {
            fn drop(&mut self) {
                // SAFETY: exactly one release for each non-null pin, even on unwind.
                unsafe { (self.0.release)(self.0.env, self.1, self.2) }
            }
        }
        // SAFETY: all string arguments are local jstring references in this native call.
        let bytes = unsafe { (self.get)(self.env, string, ptr::null_mut()) };
        if bytes.is_null() {
            return Err(Failure::Pending);
        }
        let chars = Chars(self, string, bytes);
        // SAFETY: JNI guarantees a NUL-terminated buffer until ReleaseStringUTFChars.
        decode_modified_utf8(unsafe { CStr::from_ptr(chars.2) }.to_bytes())
    }
}

#[derive(Debug)]
enum Failure {
    Invalid,
    Pending,
}

fn checked<T, E>(result: Result<T, E>) -> Result<T, Failure> {
    result.map_err(|_| Failure::Invalid)
}

// JNI writes NUL as C0 80 and supplementary characters as paired UTF-16 surrogates.
// Accept ordinary four-byte UTF-8 as well. Reject isolated halves and overlong input.
fn decode_modified_utf8(mut bytes: &[u8]) -> Result<String, Failure> {
    let mut result = String::with_capacity(bytes.len());
    loop {
        match std::str::from_utf8(bytes) {
            Ok(rest) => {
                result.push_str(rest);
                return Ok(result);
            }
            Err(error) => {
                let (prefix, tail) = bytes.split_at(error.valid_up_to());
                result.push_str(std::str::from_utf8(prefix).map_err(|_| Failure::Invalid)?);
                match tail {
                    [0xc0, 0x80, rest @ ..] => {
                        result.push('\0');
                        bytes = rest;
                    }
                    [0xed, hi @ 0xa0..=0xaf, h @ 0x80..=0xbf, 0xed, lo @ 0xb0..=0xbf, l @ 0x80..=0xbf, rest @ ..] =>
                    {
                        let unit = |a: u8, b: u8| u32::from(a & 15) * 64 + u32::from(b & 63);
                        let scalar = 0x10000 + unit(*hi, *h) * 1024 + unit(*lo, *l);
                        result.push(char::from_u32(scalar).ok_or(Failure::Invalid)?);
                        bytes = rest;
                    }
                    _ => return Err(Failure::Invalid),
                }
            }
        }
    }
}

// Escaping at serialization time avoids a second full-size copy of environment data.
struct Ascii;
impl Formatter for Ascii {
    fn write_string_fragment<W: Write + ?Sized>(
        &mut self,
        out: &mut W,
        fragment: &str,
    ) -> io::Result<()> {
        if fragment.is_ascii() {
            return out.write_all(fragment.as_bytes());
        }
        for unit in fragment.encode_utf16() {
            if unit <= 0x7f {
                out.write_all(&[unit as u8])?;
            } else {
                write!(out, "\\u{unit:04x}")?;
            }
        }
        Ok(())
    }
}

fn encode(value: impl Serialize) -> Result<Zeroizing<Vec<u8>>, Failure> {
    let mut bytes = Zeroizing::new(Vec::new());
    bytes.extend_from_slice(br#"{"ok":true,"data":"#);
    value
        .serialize(&mut serde_json::Serializer::with_formatter(
            &mut *bytes,
            Ascii,
        ))
        .map_err(|_| Failure::Invalid)?;
    bytes.extend_from_slice(b"}\0");
    Ok(bytes)
}

fn invoke<T: Serialize>(
    env: Env,
    class: Object,
    action: impl FnOnce(&Jni) -> Result<T, Failure> + UnwindSafe,
) -> Object {
    // SAFETY: the exports below are the only callers and pass the JVM's JNIEnv*.
    let Some(jni) = (unsafe { Jni::from_env(env) }) else {
        return ptr::null_mut();
    };
    let result = catch_unwind(|| {
        if class.is_null() {
            return Err(Failure::Invalid);
        }
        encode(action(&jni)?)
    });
    let response = match &result {
        Ok(Ok(bytes)) => bytes.as_ptr().cast(),
        // Do not call NewStringUTF with a pending exception (e.g. JVM allocation failure).
        Ok(Err(Failure::Pending)) => return ptr::null_mut(),
        Ok(Err(Failure::Invalid)) => c"{\"ok\":false,\"error\":\"invalid_input\"}".as_ptr(),
        Err(_) => c"{\"ok\":false,\"error\":\"core_error\"}".as_ptr(),
    };
    // SAFETY: all three buffers remain live here and are NUL-terminated ASCII.
    unsafe { (jni.new)(env, response) }
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeVersion(
    env: Env,
    class: Object,
) -> Object {
    invoke(env, class, |_| {
        let info = crate::core_version();
        Ok(json!({
            "version": info.version, "engine":"pocket-core-rust", "abi":"direct-jni",
            "modules": info.modules
        }))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeCleanSubscriptionUrl(
    env: Env,
    class: Object,
    raw: Object,
) -> Object {
    invoke(env, class, |jni| {
        clean_subscription_url(jni.read(raw)?).map_err(|_| Failure::Invalid)
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeExtractSubscriptionUrls(
    env: Env,
    class: Object,
    raw: Object,
) -> Object {
    invoke(env, class, |jni| {
        Ok(extract_subscription_urls(jni.read(raw)?))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeParseSubscriptionPayload(
    env: Env,
    class: Object,
    input: Object,
) -> Object {
    #[derive(Serialize)]
    struct Preview {
        format: &'static str,
        count: usize,
        nodes: Vec<crate::ProxyNode>,
    }
    invoke(env, class, |jni| {
        let (format, nodes) =
            parse_subscription_payload(jni.read(input)?).map_err(|_| Failure::Invalid)?;
        Ok(Preview {
            format,
            count: nodes.len(),
            nodes,
        })
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeCompileFingerprint(
    env: Env,
    class: Object,
    input: Object,
) -> Object {
    invoke(env, class, |jni| {
        let profile =
            compile_fingerprint_profile(&jni.read(input)?).map_err(|_| Failure::Invalid)?;
        let script =
            render_fingerprint_injection_script(profile.clone()).map_err(|_| Failure::Invalid)?;
        Ok(json!({"profile": profile,"script": script}))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeEvaluateFingerprintSelfCheck(
    env: Env,
    class: Object,
    input: Object,
    observed: Object,
) -> Object {
    invoke(env, class, |jni| {
        let profile =
            compile_fingerprint_profile(&jni.read(input)?).map_err(|_| Failure::Invalid)?;
        let items = evaluate_fingerprint_self_check(profile, jni.read(observed)?)
            .map_err(|_| Failure::Invalid)?;
        let pass = items.iter().filter(|item| item.status == "pass").count();
        let fail = items.iter().filter(|item| item.status == "fail").count();
        let measured = pass + fail;
        let score = (100 * pass).checked_div(measured);
        Ok(
            json!({"items":items, "pass":pass, "fail":fail, "warn":items.len()-measured, "score":score}),
        )
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeSealBundleV2(
    env: Env,
    class: Object,
    input: Object,
    password: Object,
) -> Object {
    invoke(env, class, |jni| {
        seal_environment_bundle(jni.read(input)?, jni.read(password)?).map_err(|_| Failure::Invalid)
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeOpenBundleV2(
    env: Env,
    class: Object,
    input: Object,
    password: Object,
) -> Object {
    invoke(env, class, |jni| {
        open_environment_bundle(jni.read(input)?, jni.read(password)?).map_err(|_| Failure::Invalid)
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeGenerateTotp(
    env: Env,
    class: Object,
    secret: Object,
    seconds: i64,
) -> Object {
    invoke(env, class, |jni| {
        let now = u64::try_from(seconds).map_err(|_| Failure::Invalid)?;
        generate_totp(jni.read(secret)?, now).map_err(|_| Failure::Invalid)
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeCheckAdblockUrl(
    env: Env,
    class: Object,
    url: Object,
) -> Object {
    invoke(env, class, |jni| {
        Ok(json!({
            "blocked":should_block_url(jni.read(url)?), "rule_count":adblock_rule_count()
        }))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeMemoryUpsert(
    env: Env,
    class: Object,
    db: Object,
    item: Object,
) -> Object {
    invoke(env, class, |jni| {
        checked(crate::memory_upsert_item(jni.read(db)?, jni.json(item)?))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeMemorySearch(
    env: Env,
    class: Object,
    db: Object,
    env_id: Object,
    kind: Object,
    query: Object,
    limit: i32,
) -> Object {
    invoke(env, class, |jni| {
        checked(crate::memory_search(
            jni.read(db)?,
            jni.optional(env_id)?,
            jni.optional(kind)?,
            jni.read(query)?,
            checked(limit.try_into())?,
        ))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeMemoryDelete(
    env: Env,
    class: Object,
    db: Object,
    id: Object,
) -> Object {
    invoke(env, class, |jni| {
        checked(crate::memory_delete_item(jni.read(db)?, jni.read(id)?))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeMemoryStats(
    env: Env,
    class: Object,
    db: Object,
    env_id: Object,
) -> Object {
    invoke(env, class, |jni| {
        checked(crate::memory_stats(jni.read(db)?, jni.optional(env_id)?))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeVaultOriginMatches(
    env: Env,
    class: Object,
    saved: Object,
    current: Object,
) -> Object {
    invoke(env, class, |jni| {
        Ok(crate::vault_origin_matches(
            jni.read(saved)?,
            jni.read(current)?,
        ))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeClassifyRegion(
    env: Env,
    class: Object,
    name: Object,
    host: Object,
) -> Object {
    invoke(env, class, |jni| {
        Ok(crate::classify_node_region(
            jni.read(name)?,
            jni.read(host)?,
        ))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeRankProxyCandidates(
    env: Env,
    class: Object,
    candidates: Object,
    preferred: Object,
) -> Object {
    invoke(env, class, |jni| {
        checked(crate::rank_proxy_candidates(
            jni.read(candidates)?,
            jni.optional(preferred)?,
        ))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeEvaluateDnsLeak(
    env: Env,
    class: Object,
    servers: Object,
    proxy: u8,
    doh: u8,
    exit: Object,
    resolver: Object,
) -> Object {
    invoke(env, class, |jni| {
        Ok(crate::evaluate_dns_leak_risk(
            jni.json(servers)?,
            proxy != 0,
            doh != 0,
            jni.optional(exit)?,
            jni.optional(resolver)?,
        ))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeSanitizeDiagnostic(
    env: Env,
    class: Object,
    raw: Object,
) -> Object {
    invoke(env, class, |jni| {
        Ok(crate::sanitize_diagnostic_text(jni.read(raw)?))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativePlanDownloadRanges(
    env: Env,
    class: Object,
    total: i64,
    chunk: i64,
    completed: Object,
) -> Object {
    invoke(env, class, |jni| {
        checked(crate::plan_download_ranges(
            checked(total.try_into())?,
            checked(chunk.try_into())?,
            jni.read(completed)?,
        ))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativePlanZipReuse(
    env: Env,
    class: Object,
    path: Object,
    manifest: Object,
) -> Object {
    // A null manifest asks for the file digest only. An empty array is a real manifest.
    if manifest.is_null() {
        return invoke(env, class, |jni| {
            checked(crate::sha256_file_hex(jni.read(path)?))
        });
    }
    invoke(env, class, |jni| {
        checked(crate::plan_zip_reuse(jni.read(path)?, jni.read(manifest)?))
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeFilterCookiesForUrl(
    env: Env,
    class: Object,
    input: Object,
    url: Object,
    now: i64,
) -> Object {
    #[derive(Serialize)]
    #[serde(untagged)]
    enum Cookies {
        Parsed(crate::BrowserCookie),
        Filtered(Vec<crate::BrowserCookie>),
    }
    invoke(env, class, |jni| {
        let text = jni.read(input)?;
        let url = jni.read(url)?;
        if text
            .trim_start()
            .get(..11)
            .is_some_and(|s| s.eq_ignore_ascii_case("Set-Cookie:"))
        {
            checked(crate::parse_set_cookie_header(text, url, now)).map(Cookies::Parsed)
        } else {
            checked(crate::filter_cookies_for_url(text, url, now)).map(Cookies::Filtered)
        }
    })
}

#[no_mangle]
pub extern "system" fn Java_local_pocketchat_PocketRustCore_nativeMergeCookies(
    env: Env,
    class: Object,
    existing: Object,
    incoming: Object,
    max_count: i32,
) -> Object {
    invoke(env, class, |jni| {
        checked(crate::merge_cookie_sets(
            jni.read(existing)?,
            jni.read(incoming)?,
            checked(max_count.try_into())?,
        ))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn modified_input_and_ascii_json_preserve_non_bmp_and_nul() {
        let bytes = b"abc\xc0\x80\xed\xa0\xbd\xed\xb8\x80";
        let decoded = decode_modified_utf8(bytes).unwrap();
        assert_eq!(decoded, "abc\0😀");
        assert!(decode_modified_utf8(&bytes[..8]).is_err());
        assert!(decode_modified_utf8(&[0xc0, 0x81]).is_err());
        let text = "汉字😀\0\n\"";
        let data = encode(text).unwrap();
        assert!(data.is_ascii());
        let value: serde_json::Value =
            serde_json::from_slice(CStr::from_bytes_with_nul(&data).unwrap().to_bytes()).unwrap();
        assert_eq!(value, json!({"ok":true,"data":text}));
    }

    #[test]
    fn missing_env_or_functions_do_not_dereference_null() {
        let mut table = ptr::null();
        let version = Java_local_pocketchat_PocketRustCore_nativeVersion;
        assert!(version(ptr::null_mut(), ptr::null_mut()).is_null());
        assert!(version(&mut table, ptr::null_mut()).is_null());
        let slots = [ptr::null(); 171];
        table = slots.as_ptr();
        assert!(version(&mut table, ptr::null_mut()).is_null());
    }

    #[test]
    fn unwind_and_null_inputs_use_only_fixed_errors() {
        unsafe extern "system" fn new(_: Env, data: *const c_char) -> Object {
            // The mock returns ownership of a copy to this test only.
            CStr::from_ptr(data).to_owned().into_raw().cast()
        }
        unsafe extern "system" fn get(_: Env, _: Object, _: *mut u8) -> *const c_char {
            ptr::null()
        }
        unsafe extern "system" fn release(_: Env, _: Object, _: *const c_char) {}
        let mut slots = [ptr::null(); 171];
        slots[167] = new as *const c_void;
        slots[169] = get as *const c_void;
        slots[170] = release as *const c_void;
        let mut table = slots.as_ptr();
        let class = ptr::dangling_mut();
        let panic = invoke::<()>(&mut table, class, |_| panic!("test"));
        let invalid = Java_local_pocketchat_PocketRustCore_nativeCleanSubscriptionUrl(
            &mut table,
            class,
            ptr::null_mut(),
        );
        for (response, error) in [(panic, "core_error"), (invalid, "invalid_input")] {
            assert!(!response.is_null());
            // SAFETY: these are the two CString pointers returned by the mock above.
            let data = unsafe { std::ffi::CString::from_raw(response.cast()) };
            let value: serde_json::Value = serde_json::from_slice(data.as_bytes()).unwrap();
            assert_eq!(value, json!({"ok":false,"error":error}));
        }
    }

    #[test]
    fn custom_profile_round_trips() {
        let p =
            compile_fingerprint_profile(r#"{"seed":7,"timezone":"UTC","os":"windows11"}"#).unwrap();
        assert_eq!(p.timezone, "UTC");
        assert_eq!(p.platform, "Win32");
        let json = serde_json::to_string(&p).unwrap();
        assert_eq!(compile_fingerprint_profile(&json).unwrap(), p);
    }
}
