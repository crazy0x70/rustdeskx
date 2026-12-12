use bytes::{Buf, BufMut, Bytes, BytesMut};
use std::io;
use tokio_util::codec::{Decoder, Encoder};

// Bound speculative allocation from untrusted frame headers.
const MAX_PREALLOCATED_PAYLOAD_LEN: usize = 256 * 1024;
/// Largest payload representable by the four-byte RustDesk frame header.
pub const MAX_FRAME_LENGTH: usize = 0x3FFF_FFFF;

#[derive(Debug, Clone, Copy)]
pub struct BytesCodec {
    state: DecodeState,
    raw: bool,
    max_packet_length: usize,
}

#[derive(Debug, Clone, Copy)]
enum DecodeState {
    Head,
    Data(usize),
}

impl Default for BytesCodec {
    fn default() -> Self {
        Self::new()
    }
}

impl BytesCodec {
    pub fn new() -> Self {
        Self {
            state: DecodeState::Head,
            raw: false,
            max_packet_length: usize::MAX,
        }
    }

    pub fn set_raw(&mut self) {
        self.raw = true;
        self.state = DecodeState::Head;
    }

    pub fn set_max_packet_length(&mut self, n: usize) {
        self.max_packet_length = n;
    }

    fn decode_head(&mut self, src: &mut BytesMut) -> io::Result<Option<usize>> {
        if src.is_empty() {
            return Ok(None);
        }
        let head_len = ((src[0] & 0x3) + 1) as usize;
        if src.len() < head_len {
            return Ok(None);
        }
        let mut n = src[0] as usize;
        if head_len > 1 {
            n |= (src[1] as usize) << 8;
        }
        if head_len > 2 {
            n |= (src[2] as usize) << 16;
        }
        if head_len > 3 {
            n |= (src[3] as usize) << 24;
        }
        n >>= 2;
        if n > self.max_packet_length {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "Too big packet"));
        }
        src.advance(head_len);
        // Do not reserve the full header-declared length: a peer can advertise a huge
        // frame and force excessive allocation before sending the payload.
        src.reserve(
            n.saturating_sub(src.len())
                .min(MAX_PREALLOCATED_PAYLOAD_LEN),
        );
        Ok(Some(n))
    }

    fn decode_data(&self, n: usize, src: &mut BytesMut) -> io::Result<Option<BytesMut>> {
        if src.len() < n {
            return Ok(None);
        }
        Ok(Some(src.split_to(n)))
    }
}

impl Decoder for BytesCodec {
    type Item = BytesMut;
    type Error = io::Error;

    fn decode(&mut self, src: &mut BytesMut) -> Result<Option<BytesMut>, io::Error> {
        if self.raw {
            if !src.is_empty() {
                let len = src.len();
                return Ok(Some(src.split_to(len)));
            } else {
                return Ok(None);
            }
        }
        let n = match self.state {
            DecodeState::Head => match self.decode_head(src)? {
                Some(n) => {
                    self.state = DecodeState::Data(n);
                    n
                }
                None => return Ok(None),
            },
            DecodeState::Data(n) => n,
        };

        match self.decode_data(n, src)? {
            Some(data) => {
                self.state = DecodeState::Head;
                Ok(Some(data))
            }
            None => Ok(None),
        }
    }
}

impl Encoder<Bytes> for BytesCodec {
    type Error = io::Error;

    fn encode(&mut self, data: Bytes, buf: &mut BytesMut) -> Result<(), io::Error> {
        if self.raw {
            buf.reserve(data.len());
            buf.put(data);
            return Ok(());
        }
        if data.len() > self.max_packet_length || data.len() > MAX_FRAME_LENGTH {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "Overflow"));
        }
        if data.len() <= 0x3F {
            buf.put_u8((data.len() << 2) as u8);
        } else if data.len() <= 0x3FFF {
            buf.put_u16_le((data.len() << 2) as u16 | 0x1);
        } else if data.len() <= 0x3FFFFF {
            let h = (data.len() << 2) as u32 | 0x2;
            buf.put_u16_le((h & 0xFFFF) as u16);
            buf.put_u8((h >> 16) as u8);
        } else {
            buf.put_u32_le((data.len() << 2) as u32 | 0x3);
        }
        buf.extend(data);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn prop_multi_frame_roundtrip_under_arbitrary_chunk_splits(
            frames in proptest::collection::vec(
                prop_oneof![
                    proptest::collection::vec(any::<u8>(), 0..=80),
                    Just(vec![0xAAu8; 0x3F]),
                    Just(vec![0xBBu8; 0x40]),
                    Just(vec![0xCCu8; 0x3FFF]),
                    Just(vec![0xDDu8; 0x4000]),
                ],
                1..=8,
            ),
            split_sizes in proptest::collection::vec(1usize..=64, 1..=32),
        ) {
            let mut enc = BytesCodec::new();
            let mut wire = BytesMut::new();
            for frame in &frames {
                enc.encode(Bytes::copy_from_slice(frame), &mut wire).unwrap();
            }

            let mut dec = BytesCodec::new();
            let mut rx = BytesMut::new();
            let mut decoded = Vec::new();
            let mut pos = 0usize;
            let mut split_idx = 0usize;
            while pos < wire.len() {
                let step = split_sizes[split_idx % split_sizes.len()];
                split_idx += 1;
                let end = (pos + step).min(wire.len());
                rx.extend_from_slice(&wire[pos..end]);
                pos = end;
                while let Some(item) = dec.decode(&mut rx).unwrap() {
                    decoded.push(item.to_vec());
                }
            }
            prop_assert!(rx.is_empty());
            prop_assert_eq!(decoded, frames);
        }

        #[test]
        fn prop_max_packet_length_symmetric_on_encode_and_decode(
            cap in 0usize..=4096,
            len in 0usize..=8192,
        ) {
            let mut enc = BytesCodec::new();
            enc.set_max_packet_length(cap);
            let mut buf = BytesMut::new();
            let enc_res = enc.encode(Bytes::from(vec![0x5Au8; len]), &mut buf);
            if len <= cap {
                prop_assert!(enc_res.is_ok());
                let mut dec = BytesCodec::new();
                dec.set_max_packet_length(cap);
                let out = dec.decode(&mut buf).unwrap().unwrap();
                prop_assert_eq!(out.len(), len);
            } else {
                prop_assert!(enc_res.is_err());
                let mut dec = BytesCodec::new();
                dec.set_max_packet_length(cap);
                let mut hdr = BytesMut::new();
                hdr.put_u32_le(((len << 2) as u32) | 0x3);
                prop_assert!(dec.decode(&mut hdr).is_err());
            }
        }
    }

    #[test]
    fn safety_header_preallocation_capped_and_set_raw_resets_state() {
        let mut codec = BytesCodec::new();
        let mut buf = BytesMut::new();
        let n = MAX_FRAME_LENGTH;
        const MAX_REASONABLE_CAPACITY: usize = MAX_PREALLOCATED_PAYLOAD_LEN * 4;
        buf.put_u32_le(((n << 2) as u32) | 0x3);
        assert!(matches!(codec.decode(&mut buf), Ok(None)));
        assert!(buf.capacity() <= MAX_REASONABLE_CAPACITY);

        // Switching to raw mid-frame resets DecodeState::Data to Head and passes raw bytes through.
        codec.set_raw();
        buf.extend_from_slice(b"raw-tail");
        let raw_out = codec.decode(&mut buf).unwrap().unwrap();
        assert_eq!(&raw_out[..], b"raw-tail");
    }
}

#[allow(unknown_lints, unexpected_cfgs)]
#[cfg(kani)]
mod kani_proofs {
    use super::*;

    #[kani::proof]
    fn prove_bytes_codec_header_roundtrip_and_bounds() {
        let len: usize = kani::any();
        kani::assume(len <= MAX_FRAME_LENGTH);
        let max_pkt: usize = kani::any();
        let mut buf = BytesMut::new();
        let head_len = if len <= 0x3F {
            buf.put_u8((len << 2) as u8);
            1usize
        } else if len <= 0x3FFF {
            buf.put_u16_le((len << 2) as u16 | 0x1);
            2usize
        } else if len <= 0x3F_FFFF {
            let h = (len << 2) as u32 | 0x2;
            buf.put_u16_le((h & 0xFFFF) as u16);
            buf.put_u8((h >> 16) as u8);
            3usize
        } else {
            buf.put_u32_le((len << 2) as u32 | 0x3);
            4usize
        };
        assert_eq!(buf.len(), head_len);
        let mut codec = BytesCodec::new();
        codec.set_max_packet_length(max_pkt);
        match codec.decode_head(&mut buf) {
            Ok(Some(decoded)) => {
                assert_eq!(decoded, len);
                assert!(len <= max_pkt);
            }
            Ok(None) => unreachable!("complete header must decode"),
            Err(_) => assert!(len > max_pkt),
        }
    }
}
