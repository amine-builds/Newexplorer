//! SHA-256 (via `ring` since Build 75), RFC 4648 Base64, constant-time compare, and OS CSPRNG.

use std::io;

/// Streaming SHA-256 hasher.
/// Build 75 (NX075-02): backed by `ring`, which uses the CPU's SHA instructions where it has them.
/// The public API (`new`, `update`, `finalize`, `finalize_hex`) is unchanged.
#[derive(Clone)]
pub struct Sha256 {
    ctx: ring::digest::Context,
}

impl Default for Sha256 {
    fn default() -> Self {
        Self::new()
    }
}

impl Sha256 {
    pub fn new() -> Self {
        Self { ctx: ring::digest::Context::new(&ring::digest::SHA256) }
    }

    pub fn update(&mut self, data: &[u8]) {
        self.ctx.update(data);
    }

    pub fn finalize(self) -> [u8; 32] {
        let digest = self.ctx.finish();
        let mut out = [0u8; 32];
        out.copy_from_slice(digest.as_ref());
        out
    }

    pub fn finalize_hex(self) -> String {
        to_hex(&self.finalize())
    }
}

pub fn to_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push(HEX[(b >> 4) as usize] as char);
        s.push(HEX[(b & 0x0f) as usize] as char);
    }
    s
}

/// Constant-time comparison of two byte slices to avoid auth timing leaks.
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Standard RFC 4648 Base64 decoder (ignores ASCII whitespace).
pub fn base64_decode(input: &str) -> Option<Vec<u8>> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }

    let bytes: Vec<u8> = input
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if bytes.is_empty() {
        return Some(Vec::new());
    }
    if bytes.len() % 4 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity((bytes.len() / 4) * 3);
    for chunk in bytes.chunks_exact(4) {
        let a = val(chunk[0])?;
        let b = val(chunk[1])?;
        out.push((a << 2) | (b >> 4));
        if chunk[2] != b'=' {
            let c = val(chunk[2])?;
            out.push((b << 4) | (c >> 2));
            if chunk[3] != b'=' {
                let d = val(chunk[3])?;
                out.push((c << 6) | d);
            }
        } else if chunk[3] != b'=' {
            return None;
        }
    }
    Some(out)
}

pub fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0];
        let b1 = if chunk.len() > 1 { chunk[1] } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] } else { 0 };
        out.push(TABLE[(b0 >> 2) as usize] as char);
        out.push(TABLE[(((b0 & 0x03) << 4) | (b1 >> 4)) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[(((b1 & 0x0f) << 2) | (b2 >> 6)) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(b2 & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

/// Incremental IEEE 802.3 CRC-32 (used by on-the-fly ZIP downloads).
pub struct Crc32 {
    state: u32,
}

impl Crc32 {
    pub fn new() -> Self {
        Self { state: 0xFFFF_FFFF }
    }

    pub fn update(&mut self, data: &[u8]) {
        let mut crc = self.state;
        for &byte in data {
            crc ^= byte as u32;
            for _ in 0..8 {
                let mask = (crc & 1).wrapping_neg();
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
            }
        }
        self.state = crc;
    }

    pub fn finalize(self) -> u32 {
        !self.state
    }
}

/// Fill buffer with OS cryptographic randomness.
#[cfg(unix)]
pub fn fill_random(buf: &mut [u8]) -> io::Result<()> {
    use std::fs::File;
    use std::io::Read;
    let mut f = File::open("/dev/urandom")?;
    f.read_exact(buf)
}

#[cfg(windows)]
pub fn fill_random(buf: &mut [u8]) -> io::Result<()> {
    #[link(name = "bcrypt")]
    extern "system" {
        fn BCryptGenRandom(
            h_algorithm: *mut std::ffi::c_void,
            pb_buffer: *mut u8,
            cb_buffer: u32,
            dw_flags: u32,
        ) -> i32;
    }
    const BCRYPT_USE_SYSTEM_PREFERRED_RNG: u32 = 0x0000_0002;
    let status = unsafe {
        BCryptGenRandom(
            std::ptr::null_mut(),
            buf.as_mut_ptr(),
            buf.len() as u32,
            BCRYPT_USE_SYSTEM_PREFERRED_RNG,
        )
    };
    if status == 0 {
        Ok(())
    } else {
        Err(io::Error::new(
            io::ErrorKind::Other,
            format!("BCryptGenRandom failed with NTSTATUS 0x{status:08x}"),
        ))
    }
}

/// Generate a human-friendly random pairing token (e.g. "NX-7K4P-9M2Q") from OS CSPRNG.
pub fn generate_pairing_token() -> io::Result<String> {
    // Unambiguous uppercase alphabet (no O/0, I/1, L).
    const ALPHABET: &[u8] = b"ABCDEFGHJKMNPQRSTUVWXYZ23456789";
    let mut raw = [0u8; 12];
    fill_random(&mut raw)?;
    let mut chars = Vec::with_capacity(12);
    for b in raw {
        chars.push(ALPHABET[(b as usize) % ALPHABET.len()] as char);
    }
    Ok(format!(
        "{}-{}-{}",
        chars[0..4].iter().collect::<String>(),
        chars[4..8].iter().collect::<String>(),
        chars[8..12].iter().collect::<String>()
    ))
}

/// Generate a 128-bit random hex ID for staged uploads.
pub fn generate_hex_id() -> io::Result<String> {
    let mut raw = [0u8; 16];
    fill_random(&mut raw)?;
    Ok(to_hex(&raw))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_nist_vectors() {
        assert_eq!(
            Sha256::new().finalize_hex(),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        let mut h = Sha256::new();
        h.update(b"abc");
        assert_eq!(
            h.finalize_hex(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        // Streaming multi-block > 56 bytes
        let mut h2 = Sha256::new();
        let msg = b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq";
        h2.update(&msg[..17]);
        h2.update(&msg[17..]);
        assert_eq!(
            h2.finalize_hex(),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
    }

    #[test]
    fn b75_ring_sha256_matches_long_vectors_and_chunking() {
        // NIST: one million 'a'.
        let mut h = Sha256::new();
        let block = [b'a'; 1000];
        for _ in 0..1000 { h.update(&block); }
        assert_eq!(h.finalize_hex(), "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
        // The same 3 MiB hashed in one piece and in odd pieces gives the same digest.
        let data: Vec<u8> = (0..3 * 1024 * 1024u32).map(|i| (i * 31 + 7) as u8).collect();
        let mut whole = Sha256::new();
        whole.update(&data);
        let mut parts = Sha256::new();
        for piece in data.chunks(65_537) { parts.update(piece); }
        let cloned = parts.clone();
        assert_eq!(whole.finalize(), parts.finalize());
        assert_eq!(cloned.finalize_hex().len(), 64);
    }

    #[test]
    fn base64_roundtrip_and_invalid_rejected() {
        for sample in [b"".as_slice(), b"f", b"fo", b"foo", b"user:p@ss:word", b"\x00\xff\x80"] {
            let enc = base64_encode(sample);
            assert_eq!(base64_decode(&enc).as_deref(), Some(sample));
        }
        assert!(base64_decode("abc").is_none());
        assert!(base64_decode("ab=c").is_none());
    }

    #[test]
    fn random_tokens_and_constant_time_eq() {
        let t1 = generate_pairing_token().unwrap();
        let t2 = generate_pairing_token().unwrap();
        assert_eq!(t1.len(), 14); // XXXX-XXXX-XXXX
        assert_ne!(t1, t2);
        assert!(constant_time_eq(t1.as_bytes(), t1.as_bytes()));
        assert!(!constant_time_eq(t1.as_bytes(), t2.as_bytes()));
    }
}
