use imara_diff::{Algorithm, Diff, InternedInput};
use std::{mem::size_of, ops::Range, panic::catch_unwind, slice};

// These limits are also checked before allocating the buffers in diff.go.
const MAX_LINES: usize = 200_000;
const MAX_TEXT_BYTES: usize = 16 << 20;
const HUNK_BYTES: usize = 4 * size_of::<u32>();

const BAD_INPUT: i32 = -1;
const SHORT_OUTPUT: i32 = -2;
const PANIC: i32 = -3;

#[unsafe(no_mangle)]
pub extern "C" fn ld_diff_abi_version() -> u32 {
    catch_unwind(|| 1).unwrap_or(0)
}

/// A line consists of the bytes between two successive offsets. The native-endian
/// u32 offsets start at zero and end at the byte length. Equal offsets represent
/// an empty line. The output consists of little-endian u32 records in the order
/// (a start, a count, b start, b count), all in lines.
/// Returns the number of records written or a negative status. Read the output
/// only on success.
///
/// # Safety
/// Nonempty inputs must point to readable, initialized buffers of the stated
/// lengths, with no concurrent mutation. The output must be writable for its
/// stated byte length and must not alias an input. Buffers are borrowed for the
/// duration of this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ld_diff_myers(
    a: *const u8,
    a_len: usize,
    a_offsets: *const u32,
    a_offsets_len: usize,
    b: *const u8,
    b_len: usize,
    b_offsets: *const u32,
    b_offsets_len: usize,
    out: *mut u8,
    out_len: usize,
) -> i32 {
    let run = catch_unwind(|| {
        if a_len > MAX_TEXT_BYTES
            || b_len > MAX_TEXT_BYTES
            || !(1..=MAX_LINES + 1).contains(&a_offsets_len)
            || !(1..=MAX_LINES + 1).contains(&b_offsets_len)
            || out_len > (MAX_LINES + 1) * HUNK_BYTES
            || !out_len.is_multiple_of(HUNK_BYTES)
        {
            return Err(BAD_INPUT);
        }

        let output = buffer_range(out, out_len)?;
        for input in [
            buffer_range(a, a_len)?,
            buffer_range(a_offsets, a_offsets_len)?,
            buffer_range(b, b_len)?,
            buffer_range(b_offsets, b_offsets_len)?,
        ] {
            if output.start < input.end && input.start < output.end {
                return Err(BAD_INPUT);
            }
        }
        // The caller supplies the memory. Lengths, alignment, arithmetic and
        // separation from the output have been checked above.
        let (a, a_offsets, b, b_offsets) = unsafe {
            (
                input_slice(a, a_len),
                input_slice(a_offsets, a_offsets_len),
                input_slice(b, b_len),
                input_slice(b_offsets, b_offsets_len),
            )
        };
        if !valid_offsets(a_offsets, a.len()) || !valid_offsets(b_offsets, b.len()) {
            return Err(BAD_INPUT);
        }

        let mut input = InternedInput::default();
        input.reserve((a_offsets.len() - 1) as u32, (b_offsets.len() - 1) as u32);
        input.update_before(lines(a, a_offsets));
        input.update_after(lines(b, b_offsets));
        let diff = Diff::compute(Algorithm::Myers, &input);

        let mut written = 0;
        for h in diff.hunks() {
            let offset = written * HUNK_BYTES;
            if offset == out_len {
                return Err(SHORT_OUTPUT);
            }
            let record = [
                h.before.start,
                h.before.end - h.before.start,
                h.after.start,
                h.after.end - h.after.start,
            ]
            .map(u32::to_le_bytes);
            // One whole record fits. The output may be uninitialized on entry.
            unsafe {
                record
                    .as_flattened()
                    .as_ptr()
                    .copy_to_nonoverlapping(out.add(offset), HUNK_BYTES)
            };
            written += 1;
        }
        Ok(written as i32)
    });
    match run {
        Ok(Ok(written)) => written,
        Ok(Err(status)) => status,
        Err(_) => PANIC,
    }
}

fn buffer_range<T>(ptr: *const T, len: usize) -> Result<Range<usize>, i32> {
    if len == 0 {
        return Ok(0..0);
    }
    let start = ptr.addr();
    if ptr.is_null() || !ptr.is_aligned() {
        return Err(BAD_INPUT);
    }
    let size = len.checked_mul(size_of::<T>()).ok_or(BAD_INPUT)?;
    let end = start.checked_add(size).ok_or(BAD_INPUT)?;
    if size > isize::MAX as usize {
        return Err(BAD_INPUT);
    }
    Ok(start..end)
}

unsafe fn input_slice<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if len == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(ptr, len) }
    }
}

fn valid_offsets(offsets: &[u32], len: usize) -> bool {
    offsets[0] == 0
        && offsets[offsets.len() - 1] as usize == len
        && offsets.windows(2).all(|pair| pair[0] <= pair[1])
}

fn lines<'a>(text: &'a [u8], offsets: &'a [u32]) -> impl Iterator<Item = &'a [u8]> {
    offsets
        .windows(2)
        .map(move |pair| &text[pair[0] as usize..pair[1] as usize])
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ptr::{null, null_mut};

    fn run(a: &[u8], ao: &[u32], b: &[u8], bo: &[u32], out: &mut [u8]) -> i32 {
        unsafe {
            ld_diff_myers(
                a.as_ptr(),
                a.len(),
                ao.as_ptr(),
                ao.len(),
                b.as_ptr(),
                b.len(),
                bo.as_ptr(),
                bo.len(),
                out.as_mut_ptr(),
                out.len(),
            )
        }
    }

    #[test]
    fn records_use_line_offsets_and_little_endian_counts() {
        let mut out = [0; HUNK_BYTES * 2];
        let n = run(
            b"abc\r\nd",
            &[0, 1, 5, 5, 6],
            b"ab\0\nd",
            &[0, 1, 4, 4, 5, 5],
            &mut out,
        );
        assert_eq!(ld_diff_abi_version(), 1);
        assert_eq!(n, 2);
        let fields: Vec<u32> = out
            .as_chunks::<4>()
            .0
            .iter()
            .map(|&bytes| u32::from_le_bytes(bytes))
            .collect();
        assert_eq!(fields, [1, 1, 1, 1, 4, 0, 4, 1]);
    }

    #[test]
    fn rejects_invalid_offset_sequences() {
        for offsets in [&[][..], &[1, 3], &[0, 2], &[0, 3, 2, 3], &[0, u32::MAX, 3]] {
            assert_eq!(run(b"abc", offsets, b"", &[0], &mut []), BAD_INPUT);
        }
    }

    #[test]
    fn rejects_invalid_buffer_descriptors() {
        let starts = [0u32; 2];
        let misaligned = starts.as_ptr().cast::<u8>().wrapping_add(1).cast();
        assert_eq!(
            unsafe {
                ld_diff_myers(
                    null(),
                    0,
                    starts.as_ptr(),
                    1,
                    null(),
                    0,
                    starts.as_ptr(),
                    1,
                    null_mut(),
                    0,
                )
            },
            0
        );
        for (text, len, offsets, count) in [
            (null(), 1, starts.as_ptr(), 1),
            (null(), usize::MAX, starts.as_ptr(), 1),
            (null(), 0, null(), 1),
            (null(), 0, misaligned, 1),
            (null(), 0, starts.as_ptr(), usize::MAX),
        ] {
            assert_eq!(
                unsafe {
                    ld_diff_myers(
                        text,
                        len,
                        offsets,
                        count,
                        null(),
                        0,
                        starts.as_ptr(),
                        1,
                        null_mut(),
                        0,
                    )
                },
                BAD_INPUT
            );
        }
        assert_eq!(
            unsafe {
                ld_diff_myers(
                    null(),
                    0,
                    starts.as_ptr(),
                    1,
                    null(),
                    0,
                    starts.as_ptr(),
                    1,
                    null_mut(),
                    HUNK_BYTES,
                )
            },
            BAD_INPUT
        );
    }

    #[test]
    fn output_is_bounded() {
        let mut out = [255; 2 * HUNK_BYTES];
        assert_eq!(
            run(
                b"abc",
                &[0, 1, 2, 3],
                b"xby",
                &[0, 1, 2, 3],
                &mut out[..HUNK_BYTES]
            ),
            SHORT_OUTPUT
        );
        assert_eq!(out[HUNK_BYTES..], [255; HUNK_BYTES]);
        assert_eq!(
            run(b"a", &[0, 1], b"", &[0], &mut out[..HUNK_BYTES - 1]),
            BAD_INPUT
        );
        let input = out.as_mut_ptr();
        assert_eq!(
            unsafe {
                ld_diff_myers(
                    input,
                    out.len(),
                    [0, out.len() as u32].as_ptr(),
                    2,
                    null(),
                    0,
                    [0].as_ptr(),
                    1,
                    input,
                    HUNK_BYTES,
                )
            },
            BAD_INPUT
        );
    }
}
