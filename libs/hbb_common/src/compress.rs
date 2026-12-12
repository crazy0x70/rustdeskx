use std::{
    cell::RefCell,
    io::{self, Read},
};
use zstd::bulk::Compressor;

const MAX_DECOMPRESSED_SIZE: usize = 256 * 1024 * 1024;

// The library supports regular compression levels from 1 up to ZSTD_maxCLevel(),
// which is currently 22. Levels >= 20
// Default level is ZSTD_CLEVEL_DEFAULT==3.
// value 0 means default, which is controlled by ZSTD_CLEVEL_DEFAULT
thread_local! {
    static COMPRESSOR: RefCell<io::Result<Compressor<'static>>> = RefCell::new(Compressor::new(crate::config::COMPRESS_LEVEL));
}

pub fn compress(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    COMPRESSOR.with(|c| {
        if let Ok(mut c) = c.try_borrow_mut() {
            match &mut *c {
                Ok(c) => match c.compress(data) {
                    Ok(res) => out = res,
                    Err(err) => {
                        crate::log::debug!("Failed to compress: {}", err);
                    }
                },
                Err(err) => {
                    crate::log::debug!("Failed to get compressor: {}", err);
                }
            }
        }
    });
    out
}

pub fn decompress(data: &[u8]) -> Vec<u8> {
    decompress_with_limit(data, MAX_DECOMPRESSED_SIZE).unwrap_or_default()
}

pub fn decompress_with_limit(data: &[u8], limit: usize) -> io::Result<Vec<u8>> {
    const CHUNK_SIZE: usize = 64 * 1024;
    let mut decoder = zstd::Decoder::new(data)?;
    let mut output = Vec::new();
    let mut scratch = [0u8; CHUNK_SIZE];
    loop {
        let remaining = limit.saturating_sub(output.len());
        let to_read = if remaining == 0 {
            1
        } else {
            remaining.min(CHUNK_SIZE)
        };
        let n = decoder.read(&mut scratch[..to_read])?;
        if n == 0 {
            break;
        }
        if remaining == 0 || n > remaining {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "decompressed data exceeds size limit",
            ));
        }
        output.try_reserve_exact(n).map_err(|_| {
            io::Error::new(
                io::ErrorKind::OutOfMemory,
                "failed to reserve decompression buffer",
            )
        })?;
        output.extend_from_slice(&scratch[..n]);
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn prop_compress_decompress_roundtrip_and_limit_enforcement(
            payload in proptest::collection::vec(any::<u8>(), 0..=4096),
            limit in 0usize..=4096,
        ) {
            let compressed = compress(&payload);
            prop_assert!(!compressed.is_empty());
            prop_assert_eq!(decompress(&compressed), payload.clone());

            let res = decompress_with_limit(&compressed, limit);
            if payload.len() <= limit {
                prop_assert_eq!(res.unwrap(), payload);
            } else {
                prop_assert!(res.is_err());
            }
        }
    }

    #[test]
    fn safety_decompression_bomb_and_max_limit_bounded() {
        let bomb = zstd::encode_all(&vec![0u8; 2 * 1024 * 1024][..], 3).unwrap();
        assert!(decompress_with_limit(&bomb, 64 * 1024).is_err());
        let small = zstd::encode_all(&b"hello"[..], 0).unwrap();
        assert_eq!(decompress_with_limit(&small, usize::MAX).unwrap(), b"hello");
    }
}
