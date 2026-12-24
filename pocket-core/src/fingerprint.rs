//! Data for one browsing environment. Use the same seed for each of its frames.
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum OsPreset {
    IpadOs,
    MacOs,
    Windows11,
    Android,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "snake_case")]
pub enum WebRtcMode {
    Disabled,
    RelayOnly,
    Default,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, uniffi::Record)]
pub struct FingerprintProfile {
    pub user_agent: String,
    pub platform: String,
    pub hardware_concurrency: u32,
    pub device_memory_gb: f64,
    pub screen_width: u32,
    pub screen_height: u32,
    pub device_pixel_ratio: f64,
    pub languages: Vec<String>,
    pub timezone: String,
    pub webrtc_mode: WebRtcMode,
    pub canvas_noise: bool,
    pub webgl_noise: bool,
    pub webgl_vendor: String,
    pub webgl_renderer: String,
    pub audio_noise: bool,
    pub client_rects_noise: bool,
    pub do_not_track: bool,
    pub seed: u64,
}

#[derive(Debug, uniffi::Error, thiserror::Error)]
#[uniffi(flat_error)]
pub enum FingerprintError {
    #[error("指纹参数无效，请检查屏幕、硬件、语言和时区设置。")]
    InvalidProfile,
    #[error("网页探针数据无效，请提供 JSON 对象。")]
    InvalidObservation,
}

#[derive(Debug, Serialize, uniffi::Record)]
pub struct SelfCheckItem {
    pub field: String,
    pub status: String,
    pub message: String,
}

// A preset supplies defaults for Android; explicit environment settings take precedence.
pub(crate) fn compile_fingerprint_profile(
    raw: &str,
) -> Result<FingerprintProfile, FingerprintError> {
    let invalid = FingerprintError::InvalidProfile;
    let mut fields = serde_json::from_str::<serde_json::Map<String, Value>>(raw)
        .map_err(|_| FingerprintError::InvalidProfile)?;
    let os = match fields.remove("os").as_ref().map(Value::as_str) {
        None | Some(Some("android")) => OsPreset::Android,
        Some(Some("windows11")) => OsPreset::Windows11,
        Some(Some("ipados")) => OsPreset::IpadOs,
        Some(Some("macos")) => OsPreset::MacOs,
        _ => return Err(invalid),
    };
    let seed = match fields.remove("seed") {
        None => 0,
        Some(v) => v
            .as_u64()
            .or_else(|| v.as_i64().map(|n| n as u64))
            .ok_or(invalid)?,
    };
    let mut profile = serde_json::json!(generate_random_profile(os, seed));
    for (key, value) in fields {
        if let Some(field) = profile.get_mut(&key) {
            *field = value;
        }
    }
    serde_json::from_value(profile).map_err(|_| FingerprintError::InvalidProfile)
}

// SplitMix64 with explicit wrapping arithmetic gives identical sequences on both platforms.
struct ProfileRng(u64);
impl ProfileRng {
    fn pick<T: Copy>(&mut self, items: &[T]) -> T {
        self.0 = self.0.wrapping_add(0x9e3779b97f4a7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
        z ^= z >> 31;
        items[(z % items.len() as u64) as usize]
    }
}

#[uniffi::export]
pub fn generate_random_profile(os_preset: OsPreset, seed: u64) -> FingerprintProfile {
    let mut rng = ProfileRng(seed);
    // Keep CSS dimensions, pixel ratio, hardware and GPU in correlated groups.
    let (ua, platform, vendor, device) = match os_preset {
        OsPreset::IpadOs => (
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1",
            "MacIntel", "Apple Inc.",
            rng.pick(&[(820, 1180, 2.0, 8, 8.0, "Apple GPU"), (1024, 1366, 2.0, 8, 8.0, "Apple GPU")]),
        ),
        OsPreset::MacOs => (
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
            "MacIntel", "Apple Inc.",
            rng.pick(&[(1440, 900, 2.0, 8, 8.0, "Apple GPU"), (1512, 982, 2.0, 10, 8.0, "Apple GPU")]),
        ),
        OsPreset::Windows11 => (
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36",
            "Win32", "Google Inc. (Intel)",
            rng.pick(&[(1920, 1080, 1.0, 8, 8.0, "ANGLE (Intel, Intel(R) UHD Graphics Direct3D11 vs_5_0 ps_5_0, D3D11)"),
                      (1536, 864, 1.25, 12, 8.0, "ANGLE (Intel, Intel(R) Iris(R) Xe Graphics Direct3D11 vs_5_0 ps_5_0, D3D11)")]),
        ),
        OsPreset::Android => (
            "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36",
            "Linux armv8l", "Qualcomm",
            rng.pick(&[(360, 800, 3.0, 8, 4.0, "Adreno (TM) 642L"), (412, 915, 2.625, 8, 8.0, "Adreno (TM) 740")]),
        ),
    };
    let (language, base, timezone) = rng.pick(&[
        ("zh-CN", "zh", "Asia/Shanghai"),
        ("en-US", "en", "America/New_York"),
        ("ja-JP", "ja", "Asia/Tokyo"),
        ("en-GB", "en", "Europe/London"),
    ]);
    let (
        screen_width,
        screen_height,
        device_pixel_ratio,
        hardware_concurrency,
        device_memory_gb,
        renderer,
    ) = device;
    FingerprintProfile {
        user_agent: ua.into(),
        platform: platform.into(),
        hardware_concurrency,
        device_memory_gb,
        screen_width,
        screen_height,
        device_pixel_ratio,
        languages: vec![language.into(), base.into()],
        timezone: timezone.into(),
        webrtc_mode: WebRtcMode::Disabled,
        canvas_noise: true,
        webgl_noise: true,
        webgl_vendor: vendor.into(),
        webgl_renderer: renderer.into(),
        audio_noise: true,
        client_rects_noise: true,
        do_not_track: true,
        seed,
    }
}

impl FingerprintProfile {
    fn checked_value(&self) -> Result<Value, FingerprintError> {
        if self.screen_width == 0
            || self.screen_height == 0
            || self.hardware_concurrency == 0
            || !self.device_memory_gb.is_finite()
            || self.device_memory_gb <= 0.0
            || !self.device_pixel_ratio.is_finite()
            || self.device_pixel_ratio <= 0.0
            || self.languages.is_empty()
            || self.languages.len() > 32
            || self.languages.iter().any(|s| {
                s.len() > 128
                    || s.split('-').any(|p| {
                        p.is_empty() || p.len() > 8 || !p.bytes().all(|c| c.is_ascii_alphanumeric())
                    })
            })
            || [
                &self.user_agent,
                &self.platform,
                &self.timezone,
                &self.webgl_vendor,
                &self.webgl_renderer,
            ]
            .iter()
            .any(|s| s.trim().is_empty() || s.len() > 4096 || s.chars().any(char::is_control))
        {
            return Err(FingerprintError::InvalidProfile);
        }
        serde_json::to_value(self).map_err(|_| FingerprintError::InvalidProfile)
    }
}

/// Inject once in the page world of every frame, before loading page code.
#[uniffi::export]
pub fn compile_injection_script(profile: FingerprintProfile) -> Result<String, FingerprintError> {
    let mut data = profile.checked_value()?;
    // All 64 bits affect the mask, without passing the raw seed through a JS Number.
    let digest = Sha256::digest(profile.seed.to_le_bytes());
    data["seed"] = u32::from_le_bytes([digest[0], digest[1], digest[2], digest[3]]).into();
    let literal = data
        .to_string()
        .replace('<', "\\u003c")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029");
    Ok(include_str!("fingerprint.js").replacen("__POCKET_PROFILE__", &literal, 1))
}

fn matches(field: &str, expected: &Value, observed: &Value) -> bool {
    if field == "do_not_track" {
        match observed.as_str() {
            Some("1") => return expected.as_bool() == Some(true),
            Some("0" | "unspecified") => return expected.as_bool() == Some(false),
            _ if observed.is_null() => return expected.as_bool() == Some(false),
            _ => {}
        }
    }
    if let (Some(a), Some(b)) = (expected.as_f64(), observed.as_f64()) {
        return (a - b).abs() < 1e-6;
    }
    expected == observed
}

/// Flat snake_case, camelCase or standard navigator/screen objects are accepted.
/// The webpage need not know the seed. Missing measurements produce warnings.
#[uniffi::export]
pub fn evaluate_self_check(
    profile: FingerprintProfile,
    observed_json: String,
) -> Result<Vec<SelfCheckItem>, FingerprintError> {
    let expected = profile.checked_value()?;
    if observed_json.len() > 256 * 1024 {
        return Err(FingerprintError::InvalidObservation);
    }
    let observed = serde_json::from_str::<Value>(&observed_json)
        .ok()
        .filter(Value::is_object)
        .ok_or(FingerprintError::InvalidObservation)?;
    let fields = [
        ("user_agent", "userAgent", "/navigator/userAgent"),
        ("platform", "platform", "/navigator/platform"),
        (
            "hardware_concurrency",
            "hardwareConcurrency",
            "/navigator/hardwareConcurrency",
        ),
        (
            "device_memory_gb",
            "deviceMemory",
            "/navigator/deviceMemory",
        ),
        ("screen_width", "screenWidth", "/screen/width"),
        ("screen_height", "screenHeight", "/screen/height"),
        (
            "device_pixel_ratio",
            "devicePixelRatio",
            "/window/devicePixelRatio",
        ),
        ("languages", "languages", "/navigator/languages"),
        ("timezone", "timeZone", "/intl/timeZone"),
        ("webrtc_mode", "webrtcMode", "/webrtc/mode"),
        ("canvas_noise", "canvasNoise", "/canvas/noise"),
        ("webgl_noise", "webglNoise", "/webgl/noise"),
        ("webgl_vendor", "webglVendor", "/webgl/vendor"),
        ("webgl_renderer", "webglRenderer", "/webgl/renderer"),
        ("audio_noise", "audioNoise", "/audio/noise"),
        (
            "client_rects_noise",
            "clientRectsNoise",
            "/clientRects/noise",
        ),
        ("do_not_track", "doNotTrack", "/navigator/doNotTrack"),
    ];
    Ok(fields
        .into_iter()
        .map(|(field, alias, pointer)| {
            let measurement = observed
                .get(field)
                .or_else(|| observed.get(alias))
                .or_else(|| observed.pointer(pointer))
                .or_else(|| {
                    (field == "device_memory_gb")
                        .then(|| observed.get("deviceMemoryGb"))
                        .flatten()
                });
            let (status, message) = match measurement {
                None => ("warn", "探针未提供此项"),
                Some(actual) if matches(field, &expected[field], actual) => ("pass", "与配置一致"),
                Some(_) => ("fail", "与配置不符"),
            };
            SelfCheckItem {
                field: field.into(),
                status: status.into(),
                message: message.into(),
            }
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn deterministic_across_presets_and_high_seed_bits() {
        for os in [
            OsPreset::IpadOs,
            OsPreset::MacOs,
            OsPreset::Windows11,
            OsPreset::Android,
        ] {
            let p = generate_random_profile(os, u64::MAX);
            assert_eq!(p, generate_random_profile(os, u64::MAX));
            let js = compile_injection_script(p.clone()).unwrap();
            assert_eq!(js, compile_injection_script(p.clone()).unwrap());
            assert!(!js.contains("__POCKET_PROFILE__"));
            assert!(!js.contains(&u64::MAX.to_string()));
            let mut changed = p.clone();
            changed.seed -= 1;
            assert_ne!(js, compile_injection_script(changed).unwrap());
            let checks = evaluate_self_check(p.clone(), json!(p).to_string()).unwrap();
            assert_eq!(checks.len(), 17);
            assert!(checks.iter().all(|x| x.status == "pass"));
        }
    }

    #[test]
    fn safe_literal_and_invalid_inputs() {
        let mut p = generate_random_profile(OsPreset::Android, 0);
        p.user_agent = "Device \"</script><script>\u{2028}".into();
        let js = compile_injection_script(p.clone()).unwrap();
        assert!(!js.contains("</script>"));
        assert!(js.contains(r#"\u003c/script>"#));
        assert!(evaluate_self_check(p.clone(), "[]".into()).is_err());
        p.device_pixel_ratio = f64::NAN;
        assert!(compile_injection_script(p.clone()).is_err());
        p.device_pixel_ratio = 1.0;
        p.languages.clear();
        assert!(compile_injection_script(p).is_err());
    }

    #[test]
    fn nested_browser_probe_has_three_outcomes() {
        let p = generate_random_profile(OsPreset::Windows11, 55);
        let probe = json!({"navigator":{"platform":"Win32", "doNotTrack":"1"},
                           "screen":{"width":p.screen_width}, "deviceMemory":8, "timeZone":"UTC"});
        let report = evaluate_self_check(p, probe.to_string()).unwrap();
        let status = |name: &str| {
            report
                .iter()
                .find(|x| x.field == name)
                .unwrap()
                .status
                .as_str()
        };
        for field in [
            "platform",
            "screen_width",
            "do_not_track",
            "device_memory_gb",
        ] {
            assert_eq!(status(field), "pass");
        }
        assert_eq!(status("timezone"), "fail");
        assert_eq!(status("languages"), "warn");
    }
}
