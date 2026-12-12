use std::{
    alloc::{alloc, dealloc, handle_alloc_error, Layout},
    ops::Deref,
    ptr::NonNull,
};

/// An owned byte buffer with a caller-specified allocation alignment.
pub struct AlignedU8Vec {
    ptr: NonNull<u8>,
    len: usize,
    capacity: usize,
    layout: Layout,
}

// SAFETY: AlignedU8Vec uniquely owns its allocation and exposes mutation only
// through exclusive access, so moving or sharing it is as safe as Vec<u8>.
unsafe impl Send for AlignedU8Vec {}
unsafe impl Sync for AlignedU8Vec {}

impl AlignedU8Vec {
    /// Appends bytes without exceeding the capacity requested at allocation.
    pub fn extend_from_slice(&mut self, data: &[u8]) {
        assert!(
            data.len() <= self.capacity - self.len,
            "extend beyond fixed capacity"
        );
        unsafe {
            self.ptr
                .as_ptr()
                .add(self.len)
                .copy_from_nonoverlapping(data.as_ptr(), data.len());
        }
        self.len += data.len();
    }
}

impl Deref for AlignedU8Vec {
    type Target = [u8];

    fn deref(&self) -> &Self::Target {
        unsafe { std::slice::from_raw_parts(self.ptr.as_ptr(), self.len) }
    }
}

impl Drop for AlignedU8Vec {
    fn drop(&mut self) {
        unsafe {
            dealloc(self.ptr.as_ptr(), self.layout);
        }
    }
}

/// Allocates an empty byte buffer with the requested capacity and alignment.
pub fn aligned_u8_vec(cap: usize, align: usize) -> AlignedU8Vec {
    let layout = Layout::from_size_align(cap.max(1), align)
        .expect("invalid aligned value, must be power of 2");
    unsafe {
        let ptr = NonNull::new(alloc(layout)).unwrap_or_else(|| handle_alloc_error(layout));
        AlignedU8Vec {
            ptr,
            len: 0,
            capacity: cap,
            layout,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn assert_send_sync<T: Send + Sync>() {}

    proptest! {
        #[test]
        fn prop_aligned_u8_vec_preserves_alignment_and_concatenation(
            align_shift in 0u32..=12u32,
            chunks in proptest::collection::vec(proptest::collection::vec(any::<u8>(), 0..=64), 0..=8),
            extra_cap in 0usize..=64,
        ) {
            assert_send_sync::<AlignedU8Vec>();
            let align = 1usize << align_shift;
            let total: usize = chunks.iter().map(Vec::len).sum();
            let mut data = aligned_u8_vec(total + extra_cap, align);
            if total + extra_cap > 0 {
                prop_assert_eq!(data.as_ptr() as usize % align, 0);
            }
            let mut expected = Vec::with_capacity(total);
            for c in &chunks {
                data.extend_from_slice(c);
                expected.extend_from_slice(c);
            }
            prop_assert_eq!(&*data, expected.as_slice());
        }
    }

    #[test]
    #[should_panic(expected = "extend beyond fixed capacity")]
    fn safety_rejects_extension_beyond_fixed_capacity() {
        let mut data = aligned_u8_vec(4, 4);
        data.extend_from_slice(&[1, 2, 3]);
        data.extend_from_slice(&[4, 5]);
    }
}
