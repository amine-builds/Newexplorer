//! Build 86: the door's own certificate, and how an iPhone gets a key for the door.
//!
//! The iPhone makes its key itself and keeps it. It sends the public half at home, with its own grant, over the cable or in the home
//! network. Only after "Allow" in the window this PC makes a certificate for it and saves it with the pairing (`trust.rs`), together
//! with the word `away`. Each change has a number of its own that stands in all three steps, so a repeated question gets the same
//! answer, and a repeated "done" ends only the older key of this change.
use std::time::Duration;

use rcgen::{Certificate, CertificateParams, DistinguishedName, DnType, KeyPair, PublicKeyData, SerialNumber, SignatureAlgorithm};
use serde_json::{json, Value};

use super::{lock, Away, AwayError};
use crate::phone_tunnel::PhoneTunnels;

/// A question waits this long for an answer in the window.
const WAITS: u64 = 10 * 60 * 1000;
const DAY: u64 = 24 * 3600;
/// How long the door's own certificate holds at most, and how long before its end a new one is made, always while Away is closed.
const DOOR_HOLDS: u64 = 800 * DAY;
const DOOR_NEW_BEFORE: u64 = 100 * DAY;

/// The door's own certificate and its key. Everybody who calls gets to see it. So it names neither the app nor the PC nor a person, and
/// nothing in it is the same on every PC that could be left out or be another one each time: whoever knows this code and looks through the
/// internet would find all of them by it. The iPhone compares the whole certificate and reads nothing in it.
#[derive(Clone, PartialEq)]
pub struct Own {
    pub certificate: Vec<u8>,
    pub key: Vec<u8>,
    pub until: u64,
}

/// What stood in the certificates of the door at first, on every PC.
const OLD_NAME: &[u8] = b"door.invalid";

/// Some number below `most`, another one each time.
fn some(most: u64) -> Option<u64> {
    let mut b = [0u8; 8];
    crate::crypto::fill_random(&mut b).ok()?;
    Some(u64::from_le_bytes(b) % most)
}

/// A few letters that mean nothing.
fn some_name() -> Option<DistinguishedName> {
    let mut name = String::new();
    for _ in 0..6 + some(9)? { name.push((b'a' + some(26)? as u8) as char); }
    Some(named(&name))
}

fn named(name: &str) -> DistinguishedName {
    let mut n = DistinguishedName::new();
    n.push(DnType::CommonName, name);
    n
}

/// Every certificate has a number of its own. iOS keeps only one of two that have the same.
fn serial() -> Option<SerialNumber> {
    let mut b = [0u8; 16];
    crate::crypto::fill_random(&mut b).ok()?;
    b[0] = (b[0] & 0x3f) | 0x40;
    Some(SerialNumber::from_slice(&b))
}

struct PublicKey(Vec<u8>);
impl PublicKeyData for PublicKey {
    fn der_bytes(&self) -> &[u8] { &self.0 }
    fn algorithm(&self) -> &SignatureAlgorithm { &rcgen::PKCS_ECDSA_P256_SHA256 }
}

impl Own {
    pub fn new(date: u64) -> Option<Own> {
        let key = KeyPair::generate().ok()?;
        let until = date + DOOR_HOLDS - some(100 * DAY)?;
        let mut p = CertificateParams::new(Vec::<String>::new()).ok()?;
        p.distinguished_name = some_name()?;
        p.serial_number = Some(serial()?);
        let start = rcgen::date_time_ymd(1970, 1, 1);
        p.not_before = start + Duration::from_secs(date.saturating_sub(DAY + some(20 * DAY)?));
        p.not_after = start + Duration::from_secs(until);
        let certificate = p.self_signed(&key).ok()?;
        Some(Own { certificate: certificate.der().to_vec(), key: key.serialize_der(), until })
    }

    /// What the iPhone compares: the SHA-256 of the certificate.
    pub fn pin(&self) -> String { crate::trust::certificate_hash(&self.certificate) }

    /// False: a new one is due, near its end or because it is one of the first ones, which can be recognized.
    pub fn holds(&self, date: u64) -> bool {
        self.until.saturating_sub(date) > DOOR_NEW_BEFORE && !self.certificate.windows(OLD_NAME.len()).any(|w| w == OLD_NAME)
    }

    /// A certificate for the public half of an iPhone's key. It has no end, because only the list of this PC counts.
    pub fn for_phone(&self, public: &[u8]) -> Option<Vec<u8>> {
        let key = KeyPair::try_from(self.key.as_slice()).ok()?;
        // The door signs with its key. Nobody compares the name of the one that signed.
        let mut signer = CertificateParams::new(Vec::<String>::new()).ok()?;
        signer.distinguished_name = some_name()?;
        let issuer: Certificate = signer.self_signed(&key).ok()?;
        let mut p = CertificateParams::new(Vec::<String>::new()).ok()?;
        p.distinguished_name = named("phone");
        p.serial_number = Some(serial()?);
        // 31 December 9999, 23:59:59 is the internet's sign for "no end" (RFC 5280, 4.1.2.5).
        p.not_before = rcgen::date_time_ymd(2026, 1, 1);
        p.not_after = rcgen::date_time_ymd(9999, 12, 31) + Duration::from_secs(DAY - 1);
        Some(p.signed_by(&PublicKey(public.to_vec()), &issuer, &key).ok()?.der().to_vec())
    }
}

/// One iPhone asks to be let in from outside.
struct Ask {
    pairing: String,
    number: String,
    key: Vec<u8>,
    since: u64,
    refused: bool,
}

#[derive(Default)]
pub struct Asks(Vec<Ask>);

/// The public half of a P-256 key as the iPhone sends it: 130 hex digits that begin with 04.
pub fn clean_public_key(text: &str) -> Option<Vec<u8>> {
    if text.len() != 130 || !text.starts_with("04") || !text.is_ascii() { return None; }
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).ok()).collect()
}

impl Away {
    fn asks(&self) -> std::sync::MutexGuard<'_, Asks> {
        let mut a = lock(&self.asks);
        let now = self.world.running_ms();
        a.0.retain(|x| now.saturating_sub(x.since) < WAITS);
        a
    }

    /// Step 1. Sent again, it gets the same answer. A new number takes the place of this iPhone's older question.
    pub fn key_asked(&self, phones: &PhoneTunnels, pairing: &str, number: &str, key: &[u8]) -> Result<Value, AwayError> {
        if !self.built() { return Err(AwayError::NotBuilt); }
        if let Some(done) = phones.away_certificate(pairing, number) {
            // The same number with another key would change what was allowed.
            if !done.is_empty() && !done.windows(key.len()).any(|w| w == key) { return Err(AwayError::OtherKey); }
            return Ok(self.key_state(phones, pairing, number));
        }
        {
            let mut a = self.asks();
            match a.0.iter().find(|x| x.pairing == pairing && x.number == number) {
                Some(x) if x.key != key => return Err(AwayError::OtherKey),
                Some(_) => {}
                None => {
                    a.0.retain(|x| x.pairing != pairing);
                    a.0.push(Ask { pairing: pairing.into(), number: number.into(), key: key.to_vec(), since: self.world.running_ms(), refused: false });
                    crate::nxlog::event("away_key", "", json!({ "state": "asked" }));
                }
            }
        }
        Ok(self.key_state(phones, pairing, number))
    }

    /// Step 2. "yes" brings the certificate, the door's own, and what the iPhone hears about Away.
    pub fn key_state(&self, phones: &PhoneTunnels, pairing: &str, number: &str) -> Value {
        if let Some(certificate) = phones.away_certificate(pairing, number) {
            if certificate.is_empty() { return json!({ "state": "done" }); }
            return json!({ "state": "yes", "certificate": crate::crypto::base64_encode(&certificate), "away": self.for_phone(true, true) });
        }
        let a = self.asks();
        match a.0.iter().find(|x| x.pairing == pairing && x.number == number) {
            Some(x) => json!({ "state": if x.refused { "no" } else { "waiting" } }),
            None => json!({ "state": "unknown" }),
        }
    }

    /// Step 3: the iPhone has saved it, and the older key goes.
    pub fn key_done(&self, phones: &PhoneTunnels, pairing: &str, number: &str) -> Result<Value, AwayError> {
        let done = phones.away_done(pairing, number).map_err(|_| AwayError::NotSaved)?;
        Ok(json!({ "state": if done { "done" } else { "unknown" } }))
    }

    /// "Cancel" on the iPhone while it waits.
    pub fn key_cancelled(&self, phones: &PhoneTunnels, pairing: &str, number: &str) {
        self.asks().0.retain(|x| x.pairing != pairing || x.number != number);
        let _ = phones.away_cancel(pairing, number);
    }

    /// The word was taken away, or the pairing ended: a question of this iPhone that still waits goes too.
    pub fn forget_question(&self, pairing: &str) { self.asks().0.retain(|x| x.pairing != pairing); }

    #[cfg(test)]
    pub(crate) fn waits(&self, pairing: &str) -> bool { self.asks().0.iter().any(|x| x.pairing == pairing) }

    /// The question that the window shows: pairing and number.
    pub fn question(&self, phones: &PhoneTunnels) -> Option<(String, String)> {
        let waiting: Vec<(String, String)> = self.asks().0.iter().filter(|x| !x.refused).map(|x| (x.pairing.clone(), x.number.clone())).collect();
        waiting.into_iter().find(|(pairing, _)| phones.is_connected(pairing))
    }

    /// "Allow" or "Don't allow" in the window. It counts only for the question that was shown.
    pub fn answer(&self, phones: &PhoneTunnels, pairing: &str, number: &str, yes: bool) -> Result<(), AwayError> {
        if !self.built() { return Err(AwayError::NotBuilt); }
        let key = {
            let mut a = self.asks();
            let x = a.0.iter_mut().find(|x| x.pairing == pairing && x.number == number && !x.refused).ok_or(AwayError::NoQuestion)?;
            if !yes { x.refused = true; }
            x.key.clone()
        };
        if yes {
            let certificate = self.own()?.for_phone(&key).ok_or(AwayError::Failed)?;
            phones.away_allow(pairing, number, certificate, self.world.date()).map_err(|_| AwayError::NotSaved)?;
            self.forget_question(pairing);
        }
        crate::nxlog::event("away_key", "", json!({ "state": if yes { "allowed" } else { "refused" } }));
        Ok(())
    }
}
