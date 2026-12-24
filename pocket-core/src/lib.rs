#![deny(unsafe_code)]

pub mod adblock;
pub mod cookie_engine;
pub mod fingerprint;
mod jni_bridge;
pub mod memory_store;
pub mod routing;
pub mod subscription;
pub mod transfer;
pub mod vault;

pub use adblock::*;
pub use cookie_engine::*;
pub use fingerprint::*;
pub use memory_store::*;
pub use routing::*;
pub use subscription::*;
pub use transfer::*;
pub use vault::*;

#[derive(Debug, serde::Serialize, uniffi::Record)]
pub struct CoreVersion {
    pub version: String,
    pub modules: Vec<String>,
}

#[uniffi::export]
pub fn core_version() -> CoreVersion {
    CoreVersion {
        version: env!("CARGO_PKG_VERSION").into(),
        modules: [
            "subscription",
            "fingerprint",
            "vault",
            "adblock",
            "memory_store",
            "routing",
            "transfer",
            "cookie_engine",
        ]
        .into_iter()
        .map(String::from)
        .collect(),
    }
}

uniffi::setup_scaffolding!();
