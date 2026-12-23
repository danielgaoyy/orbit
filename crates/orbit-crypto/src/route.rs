//! Sealed hints for rediscovering a Quick Tunnel. The writer proves possession
//! of a per-slot capability. The service never receives the AEAD key or the
//! original random credential. These hints cannot authorize a host session.
use crate::{decode_key_32, sha256_hex_bytes};
use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

pub const HINT_LIFETIME_MS: i64 = 7 * 86_400_000;
const CLOCK_SKEW_MS: i64 = 300_000;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SealedRoute {
    pub issued_at_ms: i64,
    pub ciphertext: String,
}

pub struct RouteKey {
    key: Zeroizing<[u8; 32]>,
    write: Zeroizing<String>,
}

impl RouteKey {
    /// Only Orbit's random 32-byte credentials are eligible. Do not publish
    /// password-derived or short legacy tokens as public lookup handles.
    pub fn new(secret: &str, context: &[u8]) -> Option<Self> {
        let raw = Zeroizing::new(decode_key_32(secret).ok()?);
        if secret.len() != 43 || raw.iter().all(|b| *b == raw[0]) {
            return None;
        }
        let derive = |label: &[u8]| {
            let mut h = Sha256::new();
            h.update(label);
            h.update(raw.as_slice());
            h.update(context);
            Zeroizing::new(<[u8; 32]>::from(h.finalize()))
        };
        Some(Self {
            key: derive(b"orbit-route-aead/v1\0"),
            write: Zeroizing::new(
                URL_SAFE_NO_PAD.encode(derive(b"orbit-route-write/v1\0").as_slice()),
            ),
        })
    }

    pub fn slot(&self) -> String {
        sha256_hex_bytes(self.write.as_bytes())
    }

    pub fn write_capability(&self) -> &str {
        &self.write
    }

    pub fn seal(&self, host: &str, now: i64) -> Option<SealedRoute> {
        if !(1..=96).contains(&host.len()) {
            return None;
        }
        let mut nonce = [0u8; 12];
        rand::rng().fill_bytes(&mut nonce);
        let encoded = Aes256Gcm::new_from_slice(self.key.as_ref())
            .ok()?
            .encrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: host.as_bytes(),
                    aad: &now.to_be_bytes(),
                },
            )
            .ok()?;
        let mut bytes = nonce.to_vec();
        bytes.extend_from_slice(&encoded);
        Some(SealedRoute {
            issued_at_ms: now,
            ciphertext: URL_SAFE_NO_PAD.encode(bytes),
        })
    }

    pub fn open(&self, sealed: &SealedRoute, now: i64) -> Option<String> {
        if sealed.issued_at_ms < now.saturating_sub(HINT_LIFETIME_MS)
            || sealed.issued_at_ms > now.saturating_add(CLOCK_SKEW_MS)
            || sealed.ciphertext.len() > 168
        {
            return None;
        }
        let bytes = URL_SAFE_NO_PAD.decode(&sealed.ciphertext).ok()?;
        let (nonce, body) = bytes.split_at_checked(12)?;
        let plain = Aes256Gcm::new_from_slice(self.key.as_ref())
            .ok()?
            .decrypt(
                Nonce::from_slice(nonce),
                Payload {
                    msg: body,
                    aad: &sealed.issued_at_ms.to_be_bytes(),
                },
            )
            .ok()?;
        String::from_utf8(plain).ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn route_hints_bind_time_secret_scope_and_never_include_credentials() {
        let token = crate::generate_pairing_secret();
        let key = RouteKey::new(&token, b"old").expect("valid key");
        let host = "new.trycloudflare.com";
        let mut record = key.seal(host, 1_000).expect("encrypted hint");
        let json = serde_json::to_string(&record).expect("json");
        assert!(
            !json.contains(host)
                && !json.contains(&token)
                && !json.contains(key.write_capability())
        );
        assert_eq!(key.open(&record, 2_000).as_deref(), Some(host));
        assert_ne!(
            record.ciphertext,
            key.seal(host, 1_000).expect("second nonce").ciphertext
        );
        assert!(RouteKey::new("human-password", b"old").is_none());
        for other in [
            RouteKey::new(&token, b"other"),
            RouteKey::new(&crate::generate_pairing_secret(), b"old"),
        ] {
            let different = other.expect("key");
            assert_ne!(key.slot(), different.slot());
            assert!(different.open(&record, 1_000).is_none());
        }
        assert!(key.open(&record, HINT_LIFETIME_MS + 1_001).is_none());
        assert!(key.open(&record, -CLOCK_SKEW_MS).is_none());
        record.issued_at_ms += 1;
        assert!(key.open(&record, 1_001).is_none());
        record.ciphertext = "AA".into();
        assert!(key.open(&record, 1_001).is_none());
    }
}
