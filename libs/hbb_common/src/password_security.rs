use crate::config::Config;
use sodiumoxide::{base64, crypto::secretbox};
use std::sync::{Arc, RwLock};

lazy_static::lazy_static! {
    pub static ref TEMPORARY_PASSWORD:Arc<RwLock<String>> = Arc::new(RwLock::new(get_auto_password()));
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum VerificationMethod {
    OnlyUseTemporaryPassword,
    OnlyUsePermanentPassword,
    UseBothPasswords,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApproveMode {
    Both,
    Password,
    Click,
}

fn get_auto_password() -> String {
    let len = temporary_password_length();
    if Config::get_bool_option(crate::config::keys::OPTION_ALLOW_NUMERNIC_ONE_TIME_PASSWORD) {
        Config::get_auto_numeric_password(len)
    } else {
        Config::get_auto_password(len)
    }
}

// Should only be called in server
pub fn update_temporary_password() {
    *TEMPORARY_PASSWORD.write().unwrap() = get_auto_password();
}

// Should only be called in server
pub fn temporary_password() -> String {
    TEMPORARY_PASSWORD.read().unwrap().clone()
}

fn verification_method() -> VerificationMethod {
    let method = Config::get_option("verification-method");
    if method == "use-temporary-password" {
        VerificationMethod::OnlyUseTemporaryPassword
    } else if method == "use-permanent-password" {
        VerificationMethod::OnlyUsePermanentPassword
    } else {
        VerificationMethod::UseBothPasswords // default
    }
}

pub fn temporary_password_length() -> usize {
    let length = Config::get_option("temporary-password-length");
    if length == "8" {
        8
    } else if length == "10" {
        10
    } else {
        6 // default
    }
}

pub fn temporary_enabled() -> bool {
    verification_method() != VerificationMethod::OnlyUsePermanentPassword
}

pub fn permanent_enabled() -> bool {
    verification_method() != VerificationMethod::OnlyUseTemporaryPassword
}

pub fn has_valid_password() -> bool {
    temporary_enabled() && !temporary_password().is_empty()
        || permanent_enabled() && Config::has_permanent_password()
}

pub fn approve_mode() -> ApproveMode {
    let mode = Config::get_option("approve-mode");
    if mode == "password" {
        ApproveMode::Password
    } else if mode == "click" {
        ApproveMode::Click
    } else {
        ApproveMode::Both
    }
}

pub fn hide_cm() -> bool {
    approve_mode() == ApproveMode::Password
        && verification_method() == VerificationMethod::OnlyUsePermanentPassword
        && crate::config::option2bool("allow-hide-cm", &Config::get_option("allow-hide-cm"))
}

const VERSION_LEN: usize = 2;
const FORMAT_V1: u8 = 1;

// Check if data is already encrypted by verifying:
// 1) version prefix "00"
// 2) valid base64 payload
// 3) decoded payload length >= secretbox::MACBYTES
//
// We intentionally avoid trying to decrypt here because key mismatch would cause
// false negatives.
// The decoded payload may be either legacy ciphertext or FORMAT_V1 || nonce || ciphertext.
// Reference: secretbox::seal returns ciphertext length = plaintext length + MACBYTES
// https://github.com/sodiumoxide/sodiumoxide/blob/3057acb1a030ad86ed8892a223d64036ab5e8523/src/crypto/secretbox/xsalsa20poly1305.rs#L67
fn is_encrypted(v: &[u8]) -> bool {
    if v.len() <= VERSION_LEN || !v.starts_with(b"00") {
        return false;
    }
    match base64::decode(&v[VERSION_LEN..], base64::Variant::Original) {
        Ok(decoded) => decoded.len() >= sodiumoxide::crypto::secretbox::MACBYTES,
        Err(_) => false,
    }
}

fn is_decryptable_ciphertext(v: &[u8]) -> bool {
    v.len() > VERSION_LEN && v.starts_with(b"00") && decrypt(&v[VERSION_LEN..]).is_ok()
}

pub fn encrypt_str_or_original(s: &str, version: &str, max_len: usize) -> String {
    if is_decryptable_ciphertext(s.as_bytes()) {
        log::error!("Duplicate encryption!");
        return s.to_owned();
    }
    if s.chars().count() > max_len {
        return s.to_owned();
    }
    if version == "00" {
        if let Ok(s) = encrypt(s.as_bytes()) {
            return version.to_owned() + &s;
        }
    }
    s.to_owned()
}

// String: password
// bool: whether decryption is successful
// bool: whether should store to re-encrypt when load
// note: s.len() return length in bytes, s.chars().count() return char count
//       &[..2] return the left 2 bytes, s.chars().take(2) return the left 2 chars
pub fn decrypt_str_or_original(s: &str, current_version: &str) -> (String, bool, bool) {
    if s.len() > VERSION_LEN {
        if s.starts_with("00") {
            if let Ok(v) = decrypt(s[VERSION_LEN..].as_bytes()) {
                return (
                    String::from_utf8_lossy(&v).to_string(),
                    true,
                    "00" != current_version,
                );
            }
        }
    }

    // For values that already look encrypted (version prefix + base64), avoid
    // repeated store on each load when decryption fails.
    (
        s.to_owned(),
        false,
        !s.is_empty() && !is_encrypted(s.as_bytes()),
    )
}

pub fn encrypt_vec_or_original(v: &[u8], version: &str, max_len: usize) -> Vec<u8> {
    if is_decryptable_ciphertext(v) {
        log::error!("Duplicate encryption!");
        return v.to_owned();
    }
    if v.len() > max_len {
        return v.to_owned();
    }
    if version == "00" {
        if let Ok(s) = encrypt(v) {
            let mut version = version.to_owned().into_bytes();
            version.append(&mut s.into_bytes());
            return version;
        }
    }
    v.to_owned()
}

// Vec<u8>: password
// bool: whether decryption is successful
// bool: whether should store to re-encrypt when load
pub fn decrypt_vec_or_original(v: &[u8], current_version: &str) -> (Vec<u8>, bool, bool) {
    if v.len() > VERSION_LEN {
        let version = String::from_utf8_lossy(&v[..VERSION_LEN]);
        if version == "00" {
            if let Ok(v) = decrypt(&v[VERSION_LEN..]) {
                return (v, true, version != current_version);
            }
        }
    }

    // For values that already look encrypted (version prefix + base64), avoid
    // repeated store on each load when decryption fails.
    (v.to_owned(), false, !v.is_empty() && !is_encrypted(v))
}

fn encrypt(v: &[u8]) -> Result<String, ()> {
    if !v.is_empty() {
        symmetric_crypt(v, true).map(|v| base64::encode(v, base64::Variant::Original))
    } else {
        Err(())
    }
}

fn decrypt(v: &[u8]) -> Result<Vec<u8>, ()> {
    if !v.is_empty() {
        base64::decode(v, base64::Variant::Original).and_then(|v| symmetric_crypt(&v, false))
    } else {
        Err(())
    }
}

pub fn symmetric_crypt(data: &[u8], encrypt: bool) -> Result<Vec<u8>, ()> {
    use sodiumoxide::crypto::secretbox;
    use std::convert::TryInto;

    let uuid = crate::get_uuid();
    let mut keybuf = uuid.clone();
    keybuf.resize(secretbox::KEYBYTES, 0);
    let key = secretbox::Key(keybuf.try_into().map_err(|_| ())?);

    if encrypt {
        let nonce = secretbox::gen_nonce();
        let encrypted = secretbox::seal(data, &nonce, &key);
        let mut output = Vec::with_capacity(1 + nonce.0.len() + encrypted.len());
        output.push(FORMAT_V1);
        output.extend(nonce.0);
        output.extend(encrypted);
        Ok(output)
    } else {
        let res = open_secretbox_payload(data, &key);
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if res.is_err() {
            // Fallback: try pk if uuid decryption failed (in case encryption used pk due to machine_uid failure)
            if let Some(key_pair) = Config::get_existing_key_pair() {
                let pk = key_pair.1;
                if pk != uuid {
                    let mut keybuf = pk;
                    keybuf.resize(secretbox::KEYBYTES, 0);
                    let pk_key = secretbox::Key(keybuf.try_into().map_err(|_| ())?);
                    return open_secretbox_payload(data, &pk_key);
                }
            }
        }
        res
    }
}

fn open_secretbox_payload(data: &[u8], key: &secretbox::Key) -> Result<Vec<u8>, ()> {
    if data.first() == Some(&FORMAT_V1)
        && data.len() >= 1 + secretbox::NONCEBYTES + secretbox::MACBYTES
    {
        let mut nonce = [0u8; secretbox::NONCEBYTES];
        nonce.copy_from_slice(&data[1..1 + secretbox::NONCEBYTES]);
        let nonce = secretbox::Nonce(nonce);
        if let Ok(decrypted) = secretbox::open(&data[1 + secretbox::NONCEBYTES..], &nonce, key) {
            return Ok(decrypted);
        }
    }

    let legacy_nonce = secretbox::Nonce([0; secretbox::NONCEBYTES]);
    secretbox::open(data, &legacy_nonce, key)
}

#[cfg(test)]
mod test {
    use super::*;
    use proptest::prelude::*;
    use sodiumoxide::base64::{encode, Variant};
    use std::convert::TryInto;

    proptest! {
        #[test]
        fn prop_encrypt_decrypt_str_roundtrip_idempotent_and_non_erasing(
            plain in prop_oneof![
                "\\PC{1,64}",
                // CE-04a: "00"-prefixed >=26-char valid base64 plaintext must STILL be encrypted!
                "[A-Za-z0-9+/]{24,48}".prop_map(|tail| format!("00{tail}")),
                // CE-04b: secret exceeding max_len must NEVER be erased to empty!
                "[a-zA-Z0-9]{130,160}",
            ],
        ) {
            let max_len = 128;
            let encrypted = encrypt_str_or_original(&plain, "00", max_len);
            if plain.chars().count() <= max_len {
                prop_assert!(encrypted.starts_with("00"));
                prop_assert_ne!(&encrypted, &plain);
                // Re-encrypting already-encrypted output is strictly idempotent.
                prop_assert_eq!(encrypt_str_or_original(&encrypted, "00", max_len), encrypted.clone());
                let (dec, ok, should_store) = decrypt_str_or_original(&encrypted, "00");
                prop_assert_eq!(dec, plain);
                prop_assert!(ok);
                prop_assert!(!should_store);
                prop_assert!(decrypt_str_or_original(&encrypted, "99").2);
            } else {
                // Exceeding max_len returns original non-empty secret instead of erasing it.
                prop_assert_eq!(encrypted, plain);
            }
        }

        #[test]
        fn prop_encrypt_decrypt_vec_roundtrip_and_non_erasing(
            data in proptest::collection::vec(any::<u8>(), 1..=160),
        ) {
            let max_len = 128;
            let encrypted = encrypt_vec_or_original(&data, "00", max_len);
            if data.len() <= max_len {
                prop_assert!(encrypted.starts_with(b"00"));
                prop_assert_eq!(encrypt_vec_or_original(&encrypted, "00", max_len), encrypted.clone());
                let (dec, ok, should_store) = decrypt_vec_or_original(&encrypted, "00");
                prop_assert_eq!(dec, data);
                prop_assert!(ok);
                prop_assert!(!should_store);
            } else {
                prop_assert_eq!(encrypted, data);
            }
        }
    }

    #[test]
    fn safety_random_nonce_legacy_zero_nonce_and_pk_fallback() {
        let data = b"test password 123";
        let c1 = symmetric_crypt(data, true).unwrap();
        let c2 = symmetric_crypt(data, true).unwrap();
        assert_eq!(c1.first(), Some(&FORMAT_V1));
        assert_ne!(c1, c2);
        assert_eq!(symmetric_crypt(&c1, false).unwrap(), data);
        assert!(symmetric_crypt(&[FORMAT_V1], false).is_err());

        // Legacy zero-nonce ciphertext remains decryptable without forcing re-store.
        let mut keybuf = crate::get_uuid();
        keybuf.resize(secretbox::KEYBYTES, 0);
        let key = secretbox::Key(keybuf.try_into().unwrap());
        let nonce = secretbox::Nonce([0; secretbox::NONCEBYTES]);
        let legacy_ct = secretbox::seal(data, &nonce, &key);
        assert_eq!(symmetric_crypt(&legacy_ct, false).unwrap(), data);
        let legacy_str = format!("00{}", encode(&legacy_ct, Variant::Original));
        let (dec, ok, store) = decrypt_str_or_original(&legacy_str, "00");
        assert_eq!(dec.as_bytes(), data);
        assert!(ok && !store);

        // Foreign-key undecryptable "00" payload >= MACBYTES does not request repeated store.
        let foreign = format!("00{}", encode(vec![0u8; secretbox::MACBYTES], Variant::Original));
        let (_, ok, store) = decrypt_str_or_original(&foreign, "00");
        assert!(!ok && !store);

        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            let uuid = crate::get_uuid();
            let pk = crate::config::Config::get_key_pair().1;
            if uuid != pk {
                let mut pk_keybuf = pk;
                pk_keybuf.resize(secretbox::KEYBYTES, 0);
                let pk_key = secretbox::Key(pk_keybuf.try_into().unwrap());
                let pk_nonce = secretbox::gen_nonce();
                let ct = secretbox::seal(data, &pk_nonce, &pk_key);
                let mut v1 = Vec::with_capacity(1 + secretbox::NONCEBYTES + ct.len());
                v1.push(FORMAT_V1);
                v1.extend(pk_nonce.0);
                v1.extend(ct);
                assert_eq!(symmetric_crypt(&v1, false).unwrap(), data);
            }
        }
    }
}
