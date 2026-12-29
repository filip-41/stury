use super::*;

#[test]
fn snappy_literals_and_overlapping_copies() {
    let mut encoded = Vec::new();
    encoded.push(20);
    encoded.push(8);
    encoded.extend_from_slice(b"abc");
    encoded.push(21);
    encoded.push(3);
    encoded.push(30);
    encoded.extend_from_slice(&1u16.to_le_bytes());

    let mut out = Vec::new();
    decompress_snappy(&encoded, &mut out, 1024).unwrap();
    assert_eq!(&out, b"abcabcabcabccccccccc");

    assert_eq!(
        decompress_snappy(&encoded, &mut out, 19),
        Err(CompressError::OutOfMemory)
    );
}

#[test]
fn lz4_raw_literals_and_overlap_rle() {
    let mut encoded = Vec::new();
    encoded.push(0x44);
    encoded.extend_from_slice(b"abcd");
    encoded.extend_from_slice(&4u16.to_le_bytes());
    encoded.push(0x1F);
    encoded.push(b'Z');
    encoded.extend_from_slice(&1u16.to_le_bytes());
    encoded.push(0);
    encoded.push(0x20);
    encoded.extend_from_slice(b"!!");

    let mut out = Vec::new();
    decompress_lz4_raw(&encoded, 34, &mut out, 1024).unwrap();
    let mut expected = Vec::new();
    expected.extend_from_slice(b"abcdabcdabcd");
    expected.extend_from_slice(&[b'Z'; 20]);
    expected.extend_from_slice(b"!!");
    assert_eq!(out, expected);

    assert_eq!(
        decompress_lz4_raw(&encoded, 34, &mut out, 33),
        Err(CompressError::OutOfMemory)
    );
}

#[test]
fn lz4_raw_validate_bounds_rejects_remaining_overshoot_without_alloc() {
    const EXPECTED: usize = 128 * 1024;
    const REMAINING: usize = 100;
    const PREFIX_OUT: usize = EXPECTED - REMAINING;

    // First sequence: 1 literal (`b'a'`) + RLE match (offset 1) emitting `PREFIX_OUT` bytes
    // (`out_pos > 0`), leaving `REMAINING` bytes of output budget.
    let mut prefix = alloc::vec![0x1F, b'a', 1, 0];
    let mut extra = PREFIX_OUT - 1 - 19;
    while extra >= 255 {
        prefix.push(0xFF);
        extra -= 255;
    }
    prefix.push(extra as u8);
    assert_eq!(prefix.len(), 518);

    // 1. Literal `0xFF` extension (`lit = 15 + 255 = 270`) fits in `src` (not truncated) and
    //    is <= `EXPECTED`, but overshoots `EXPECTED - out_pos` (`100`).
    let mut lit_overshoot = prefix.clone();
    lit_overshoot.extend_from_slice(&[0xF0, 0xFF, 0x00]);
    lit_overshoot.resize(lit_overshoot.len() + 270, b'b');
    assert!(lit_overshoot.len() < 8 * 1024);
    assert!(EXPECTED <= lit_overshoot.len() * 255);
    assert!(EXPECTED > lit_overshoot.len() * 16);

    let mut out = Vec::new();
    assert_eq!(
        decompress_lz4_raw(&lit_overshoot, EXPECTED, &mut out, EXPECTED),
        Err(CompressError::Corrupt(ERR_LZ4_LEN_EXCEEDS))
    );
    assert_eq!(out.capacity(), 0);

    // 2. Match `0xFF` extension (`mlen = 19 + 255 = 274`) is <= `EXPECTED`, but overshoots
    //    `EXPECTED - out_pos` (`99` after emitting 1 literal byte).
    let mut match_overshoot = prefix;
    match_overshoot.extend_from_slice(&[0x1F, b'b', 1, 0, 0xFF, 0x00]);
    assert!(match_overshoot.len() < 8 * 1024);
    assert!(EXPECTED <= match_overshoot.len() * 255);
    assert!(EXPECTED > match_overshoot.len() * 16);

    let mut out = Vec::new();
    assert_eq!(
        decompress_lz4_raw(&match_overshoot, EXPECTED, &mut out, EXPECTED),
        Err(CompressError::Corrupt(ERR_LZ4_LEN_EXCEEDS))
    );
    assert_eq!(out.capacity(), 0);
}

#[test]
fn corrupt_inputs_fail_safely() {
    let mut out = Vec::new();
    let bad_snappy: &[&[u8]] = &[
        b"",
        &[0x80, 0x80, 0x80, 0x80, 0x80],
        &[10, 0x01, 0x00],
        &[10, 0x00, b'a', 0x01, 0x05],
        &[4, 0xF0, 0x01],
        &[2, 0x08, b'a', b'b', b'c'],
        &[10, 0x00, b'a'],
    ];
    for &inp in bad_snappy {
        assert!(decompress_snappy(inp, &mut out, 1024).is_err());
    }

    let bad_lz4: &[&[u8]] = &[
        &[0x50, b'a', b'b'],
        &[0x10, b'a', 0x00, 0x00],
        &[0x10, b'a', 0x05, 0x00],
        &[0xF0, 0xFF],
        &[0x1F, b'a', 0x01, 0x00],
    ];
    for &inp in bad_lz4 {
        assert!(decompress_lz4_raw(inp, 16, &mut out, 1024).is_err());
    }

    assert!(decompress_gzip(b"not gzip", 10, &mut out, 1024).is_err());
    assert!(decompress_zstd(b"not zstd", 10, &mut out, 1024).is_err());
}

#[test]
fn periodic_shuffle_lut_exact_for_all_offsets_and_lens() {
    let seed_window: [u8; 16] = core::array::from_fn(|i| 0x41u8 + i as u8);
    for offset in 2..16usize {
        let lut = PERIODIC_SHUFFLE_LUT[offset];
        let step = PERIODIC_STEP_LUT[offset];
        assert!(step >= offset && step <= 16 && step.is_multiple_of(offset));
        let mut pat = [0u8; 16];
        for i in 0..16 {
            let idx = lut[i] as usize;
            assert!((16 - offset..16).contains(&idx));
            pat[i] = seed_window[idx];
        }
        for len in 1..=64usize {
            let mut buf = Vec::with_capacity(16 + len + WILD_COPY_SLACK);
            buf.extend_from_slice(&seed_window);
            buf.resize(16 + len + WILD_COPY_SLACK, 0xCC);
            let mut written = 0usize;
            while written < len {
                buf[16 + written..16 + written + 16].copy_from_slice(&pat);
                written += step;
            }
            let mut expected = seed_window.to_vec();
            for _ in 0..len {
                let b = expected[expected.len() - offset];
                expected.push(b);
            }
            assert_eq!(
                &buf[..16 + len],
                expected.as_slice(),
                "LUT mismatch for offset={offset} len={len}"
            );
        }
    }
}

#[test]
fn snappy_and_lz4_exhaustive_offsets_1_to_20_and_lens_1_to_64() {
    let mut out = Vec::new();
    let prefixes: &[usize] = if cfg!(miri) {
        &[1, 7, 16, 20]
    } else {
        &[1, 3, 7, 15, 16, 20, 24]
    };
    let miri_offsets: &[usize] = &[1, 2, 3, 4, 7, 15, 16, 20];
    let miri_lens: &[usize] = &[1, 4, 7, 15, 16, 17, 32, 64];
    for &prefix_len in prefixes {
        let prefix: Vec<u8> = (0..prefix_len).map(|i| b'a' + (i as u8 % 26)).collect();
        for offset in 1..=20usize {
            if offset > prefix_len || (cfg!(miri) && !miri_offsets.contains(&offset)) {
                continue;
            }
            for len in 1..=64usize {
                if cfg!(miri) && !miri_lens.contains(&len) {
                    continue;
                }
                let mut expected = prefix.clone();
                for _ in 0..len {
                    let b = expected[expected.len() - offset];
                    expected.push(b);
                }
                // Snappy: varint(total_len) + literal(prefix) + copy-2(len, offset)
                let total = expected.len();
                let mut sn = Vec::new();
                let mut v = total;
                loop {
                    let mut b = (v & 0x7F) as u8;
                    v >>= 7;
                    if v != 0 {
                        b |= 0x80;
                    }
                    sn.push(b);
                    if v == 0 {
                        break;
                    }
                }
                sn.push(((prefix_len - 1) as u8) << 2);
                sn.extend_from_slice(&prefix);
                sn.push((((len - 1) as u8) << 2) | 0x02);
                sn.extend_from_slice(&(offset as u16).to_le_bytes());

                decompress_snappy(&sn, &mut out, total).unwrap();
                assert_eq!(
                    out, expected,
                    "Snappy mismatch prefix={prefix_len} offset={offset} len={len}"
                );
                assert_eq!(
                    decompress_snappy(&sn, &mut out, total - 1),
                    Err(CompressError::OutOfMemory)
                );

                // LZ4_RAW supports match_len >= 4.
                if len >= 4 {
                    let mut lz = Vec::new();
                    let lit_tok = prefix_len.min(15) as u8;
                    let m_base = len - 4;
                    let m_tok = m_base.min(15) as u8;
                    lz.push((lit_tok << 4) | m_tok);
                    if prefix_len >= 15 {
                        lz.push((prefix_len - 15) as u8);
                    }
                    lz.extend_from_slice(&prefix);
                    lz.extend_from_slice(&(offset as u16).to_le_bytes());
                    if m_base >= 15 {
                        lz.push((m_base - 15) as u8);
                    }
                    decompress_lz4_raw(&lz, total, &mut out, total).unwrap();
                    assert_eq!(
                        out, expected,
                        "LZ4_RAW mismatch prefix={prefix_len} offset={offset} len={len}"
                    );
                    // Truncated/overshoot malformed variants must fail safely without OOB.
                    assert!(decompress_lz4_raw(&lz, total - 1, &mut out, total).is_err());
                    assert!(decompress_lz4_raw(&lz, total + 1, &mut out, total + 1).is_err());
                    assert!(
                        decompress_lz4_raw(&lz[..lz.len() - 1], total, &mut out, total).is_err()
                    );
                }
            }
        }
    }
}

#[cfg(feature = "io-gzip")]
#[test]
fn gzip_wrapper_parses_optional_headers_and_verifies_trailer() {
    use alloc::vec;
    let mut gz = vec![0x1F, 0x8B, 8, 0x1E, 0, 0, 0, 0, 0, 255];
    gz.extend_from_slice(&[2, 0, b'x', b'y']);
    gz.extend_from_slice(b"file.bin\0");
    gz.extend_from_slice(b"comment\0");
    let hcrc = (crate::io::checksum::crc32_ieee(&gz) & 0xFFFF) as u16;
    gz.extend_from_slice(&hcrc.to_le_bytes());
    gz.extend_from_slice(b"DEFLATE");
    gz.extend_from_slice(&[0u8; 8]);
    let body_start = parse_gzip_member_header(&gz).unwrap();
    assert_eq!(&gz[body_start..gz.len() - 8], b"DEFLATE");

    let mut bad_hcrc = gz.clone();
    let hcrc_idx = bad_hcrc.len() - 16;
    bad_hcrc[hcrc_idx] ^= 0x01;
    assert!(matches!(
        parse_gzip_member_header(&bad_hcrc),
        Err(Corrupt("Gzip FHCRC mismatch"))
    ));

    let payload = b"hello";
    let crc = crate::io::checksum::crc32_ieee(payload);
    let mut valid_gz = vec![0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255];
    valid_gz.push(0x01);
    valid_gz.extend_from_slice(&(payload.len() as u16).to_le_bytes());
    valid_gz.extend_from_slice(&(!(payload.len() as u16)).to_le_bytes());
    valid_gz.extend_from_slice(payload);
    valid_gz.extend_from_slice(&crc.to_le_bytes());
    valid_gz.extend_from_slice(&(payload.len() as u32).to_le_bytes());

    let mut out = Vec::new();
    decompress_gzip(&valid_gz, payload.len(), &mut out, 1024).unwrap();
    assert_eq!(&out, payload);
    decompress_gzip_portable(&valid_gz, &mut out, payload.len(), true).unwrap();
    assert_eq!(&out, payload);

    // Multi-member gzip and trailing garbage on both native and portable paths.
    let mut multi = valid_gz.clone();
    multi.extend_from_slice(&valid_gz);
    decompress_gzip(&multi, payload.len() * 2, &mut out, 1024).unwrap();
    assert_eq!(&out, b"hellohello");
    decompress_gzip_portable(&multi, &mut out, payload.len() * 2, true).unwrap();
    assert_eq!(&out, b"hellohello");

    let mut trailing = valid_gz.clone();
    trailing.extend_from_slice(&[0xDE, 0xAD]);
    assert!(decompress_gzip(&trailing, payload.len(), &mut out, 1024).is_err());
    assert!(decompress_gzip_portable(&trailing, &mut out, payload.len(), true).is_err());

    // Valid FHCRC member roundtrips; corrupted FHCRC is rejected on both paths.
    let mut fhcrc_gz = vec![0x1F, 0x8B, 8, 0x02, 0, 0, 0, 0, 0, 255];
    let mh = (crate::io::checksum::crc32_ieee(&fhcrc_gz) & 0xFFFF) as u16;
    fhcrc_gz.extend_from_slice(&mh.to_le_bytes());
    fhcrc_gz.extend_from_slice(&valid_gz[10..]);
    decompress_gzip(&fhcrc_gz, payload.len(), &mut out, 1024).unwrap();
    assert_eq!(&out, payload);
    decompress_with(Compression::Gzip, &fhcrc_gz, &mut out, 1024).unwrap();
    assert_eq!(&out, payload);
    decompress_gzip_portable(&fhcrc_gz, &mut out, payload.len(), true).unwrap();
    assert_eq!(&out, payload);
    fhcrc_gz[10] ^= 0xFF;
    assert!(decompress_gzip(&fhcrc_gz, payload.len(), &mut out, 1024).is_err());
    assert!(decompress_with(Compression::Gzip, &fhcrc_gz, &mut out, 1024).is_err());
    assert!(decompress_gzip_portable(&fhcrc_gz, &mut out, payload.len(), true).is_err());

    let mut bad_crc = valid_gz.clone();
    let n = bad_crc.len();
    bad_crc[n - 8] ^= 0xFF;
    assert!(decompress_gzip(&bad_crc, payload.len(), &mut out, 1024).is_err());
    assert!(decompress_gzip_portable(&bad_crc, &mut out, payload.len(), true).is_err());

    let mut bad_isize = valid_gz.clone();
    bad_isize[n - 4] ^= 0x01;
    assert!(decompress_gzip(&bad_isize, payload.len(), &mut out, 1024).is_err());
    assert!(decompress_gzip_portable(&bad_isize, &mut out, payload.len(), true).is_err());

    // Output length stays bounded by `limit` on budget overflow and corrupt second member.
    let cap = payload.len() - 1;
    assert_eq!(
        decompress_gzip_portable(&valid_gz, &mut out, cap, false),
        Err(OutOfMemory)
    );
    assert!(out.len() <= cap);

    let mut bad_second = valid_gz.clone();
    bad_second.extend_from_slice(&valid_gz);
    let second_len = bad_second.len();
    bad_second[second_len - 8] ^= 0xFF;
    let multi_cap = payload.len() * 2;
    assert!(matches!(
        decompress_gzip_portable(&bad_second, &mut out, multi_cap, false),
        Err(Corrupt(_))
    ));
    assert!(out.len() <= multi_cap);

    let tight_cap = payload.len() + 2;
    assert_eq!(
        decompress_gzip_portable(&multi, &mut out, tight_cap, false),
        Err(OutOfMemory)
    );
    assert!(out.len() <= tight_cap);
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_window_bomb_exceeding_32_mib_is_rejected() {
    // Construct a valid RFC 8878 Zstd frame containing raw literal "hello" whose
    // Window_Descriptor demands a 64 MiB window (exponent = 16 -> window_log = 26).
    let mut frame = Vec::new();
    frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes()); // Zstd magic
    frame.push(0x00); // FHD: single_segment = 0, no dict, no FCS, no checksum
    frame.push(16u8 << 3); // Window_Descriptor: exponent=16, mantissa=0 => 1 << 26 (64 MiB)
    // Block_Header (24-bit LE): Last_Block=1, Block_Type=0 (Raw), Block_Size=5 -> (5 << 3) | 1 = 41
    let blk_hdr: u32 = (5 << 3) | 1;
    frame.push((blk_hdr & 0xFF) as u8);
    frame.push(((blk_hdr >> 8) & 0xFF) as u8);
    frame.push(((blk_hdr >> 16) & 0xFF) as u8);
    frame.extend_from_slice(b"hello");

    let mut out = Vec::new();
    // Default `window_log_max(25)` (32 MiB) MUST reject the 64 MiB window frame.
    assert_eq!(
        decompress_zstd(&frame, 5, &mut out, 1024),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );
    // Under native C `zstd` (non-Miri), verify the exact frame decompresses cleanly when
    // window_log_max is raised to 26 (skip under Miri/ruzstd to avoid allocating a 64 MiB
    // ring buffer in Miri).
    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
    {
        decompress_zstd_with_window_log_max(&frame, 5, &mut out, 1024, 26).unwrap();
        assert_eq!(&out, b"hello");
    }
    // A valid frame within the 32 MiB window cap (window_log = 10 -> 1 KiB) always succeeds.
    let mut small_frame = frame.clone();
    small_frame[5] = 0; // exponent = 0 => 1 << 10 = 1 KiB
    decompress_zstd(&small_frame, 5, &mut out, 1024).unwrap();
    assert_eq!(&out, b"hello");

    // Multi-frame stream: benign 1 KiB Frame 1 followed by 64 MiB Frame 2 must be rejected.
    let mut multi_frame = small_frame;
    multi_frame.extend_from_slice(&frame);
    assert_eq!(
        decompress_zstd(&multi_frame, 10, &mut out, 1024),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_out_of_range_window_log_max_rejected_and_clears_out() {
    // Valid single-segment Zstd frame (5-byte FCS = 5 <= 1 << 9) so only the RFC 8878
    // `10..=31` `window_log_max` guard rejects `9` and `32` across both native C `zstd`
    // and pure-Rust `ruzstd`.
    let mut frame = Vec::new();
    frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    frame.push(0x20); // fcs_flag = 0, single_segment = 1 => 1-byte FCS
    frame.push(5);
    let blk_hdr: u32 = (5 << 3) | 1; // raw last block, 5 bytes
    frame.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
    frame.extend_from_slice(b"hello");

    let mut out = Vec::new();
    for bad_log in [9u32, 32] {
        assert_eq!(
            validate_zstd_frames(&frame, bad_log, 5),
            Err(CompressError::Corrupt("Zstd window_log_max rejected"))
        );
        out.clear();
        out.extend_from_slice(b"stale-output-bytes");
        assert_eq!(
            decompress_zstd_with_window_log_max(&frame, 5, &mut out, 1024, bad_log),
            Err(CompressError::Corrupt("Zstd window_log_max rejected"))
        );
        assert!(out.is_empty());
    }
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_single_segment_window_exceeding_32_mib_is_rejected() {
    // RFC 8878 Single_Segment=1, FCS_Flag=2 (4-byte FCS) claiming 64 MiB uncompressed size.
    let mut frame_4b = Vec::new();
    frame_4b.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    frame_4b.push(0x80 | 0x20); // fcs_flag = 2 (4 bytes), single_segment = 1
    frame_4b.extend_from_slice(&(64u32 * 1024 * 1024).to_le_bytes());
    let blk_hdr: u32 = (5 << 3) | 1;
    frame_4b.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
    frame_4b.extend_from_slice(b"hello");

    let mut out = Vec::new();
    assert_eq!(
        decompress_zstd(&frame_4b, 5, &mut out, 1024),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );

    // RFC 8878 Single_Segment=1, FCS_Flag=3 (8-byte FCS) claiming 64 MiB uncompressed size.
    let mut frame_8b = Vec::new();
    frame_8b.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    frame_8b.push(0xC0 | 0x20); // fcs_flag = 3 (8 bytes), single_segment = 1
    frame_8b.extend_from_slice(&(64u64 * 1024 * 1024).to_le_bytes());
    frame_8b.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
    frame_8b.extend_from_slice(b"hello");
    assert_eq!(
        decompress_zstd(&frame_8b, 5, &mut out, 1024),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );

    // RFC 8878 2-byte FCS adds 256: raw 769 + 256 = 1025 > 1024 (window_log_max = 10).
    let mut frame_2b = Vec::new();
    frame_2b.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    frame_2b.push(0x40 | 0x20); // fcs_flag = 1 (2 bytes, +256), single_segment = 1
    frame_2b.extend_from_slice(&769u16.to_le_bytes());
    frame_2b.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
    frame_2b.extend_from_slice(b"hello");
    assert_eq!(
        decompress_zstd_with_window_log_max(&frame_2b, 5, &mut out, 2048, 10),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );

    // Valid Single_Segment=1 frame with 1-byte FCS = 5 succeeds under default window cap.
    let mut valid_ss = Vec::new();
    valid_ss.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    valid_ss.push(0x20); // fcs_flag = 0, single_segment = 1 => 1-byte FCS
    valid_ss.push(5);
    valid_ss.extend_from_slice(&blk_hdr.to_le_bytes()[..3]);
    valid_ss.extend_from_slice(b"hello");
    decompress_zstd(&valid_ss, 5, &mut out, 1024).unwrap();
    assert_eq!(&out, b"hello");

    // Small single_segment window (fcs = 16) rejects a block header with 16 < bsz <= 128 KiB.
    let mut small_win_bad_blk = Vec::new();
    small_win_bad_blk.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    small_win_bad_blk.push(0x20); // fcs_flag = 0, single_segment = 1 => 1-byte FCS
    small_win_bad_blk.push(16);
    let bad_blk_hdr: u32 = (17u32 << 3) | 1; // raw block, bsz = 17 > 16, last = 1
    small_win_bad_blk.extend_from_slice(&bad_blk_hdr.to_le_bytes()[..3]);
    small_win_bad_blk.extend_from_slice(&[0u8; 17]);
    assert_eq!(
        validate_zstd_frames_inner(
            &small_win_bad_blk,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(usize::MAX)
        ),
        Err(CompressError::Corrupt("invalid Zstd block header"))
    );
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_per_frame_fcs_mismatch_returns_corrupt_before_max_bytes() {
    // FCS = 5 while a single last RLE block emits 100 bytes;
    // with max_bytes = 50 this must report Corrupt (length mismatch), not OutOfMemory.
    let mut frame = Vec::new();
    frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes()); // Zstd magic
    frame.push(0x80); // FHD: fcs_flag = 2 (4-byte FCS), single_segment = 0
    frame.push(0x00); // WD: 1 KiB window
    frame.extend_from_slice(&5u32.to_le_bytes()); // FCS = 5
    let rle_hdr: u32 = (100u32 << 3) | (1u32 << 1) | 1; // bt = 1 (RLE), bsz = 100, last = 1
    frame.extend_from_slice(&rle_hdr.to_le_bytes()[..3]);
    frame.push(b'A');

    assert_eq!(
        validate_zstd_frames_inner(&frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, ZstdOutBound::Max(50)),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );
    let mut out = Vec::new();
    assert!(matches!(
        decompress_with(Compression::Zstd, &frame, &mut out, 50),
        Err(CompressError::Corrupt(_))
    ));

    // Complementary mismatch: FCS = 100 (> max_bytes = 50) but non-compressed RLE block
    // produces only 5 bytes -> still Corrupt, not OutOfMemory.
    let mut under_frame = Vec::new();
    under_frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    under_frame.push(0x80);
    under_frame.push(0x00);
    under_frame.extend_from_slice(&100u32.to_le_bytes());
    let short_rle: u32 = (5u32 << 3) | (1u32 << 1) | 1;
    under_frame.extend_from_slice(&short_rle.to_le_bytes()[..3]);
    under_frame.push(b'A');
    assert_eq!(
        validate_zstd_frames_inner(
            &under_frame,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(50)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );

    // Mixed compressed + RLE frame whose raw/RLE bytes alone already exceed FCS -> Corrupt.
    let mut mixed_frame = Vec::new();
    mixed_frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    mixed_frame.push(0x80);
    mixed_frame.push(0x00);
    mixed_frame.extend_from_slice(&5u32.to_le_bytes());
    let comp_hdr: u32 = (1u32 << 3) | (2u32 << 1); // bt = 2 (compressed), bsz = 1, last = 0
    mixed_frame.extend_from_slice(&comp_hdr.to_le_bytes()[..3]);
    mixed_frame.push(0x00);
    mixed_frame.extend_from_slice(&rle_hdr.to_le_bytes()[..3]);
    mixed_frame.push(b'A');
    assert_eq!(
        validate_zstd_frames_inner(
            &mixed_frame,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(50)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );

    // FCS = 2000 exceeds single compressed block upper bound (wd = 0x00 => blk_max = 1024);
    // with max_bytes = 1500 this must return Corrupt (not OutOfMemory).
    let comp_last: u32 = (1u32 << 3) | (2u32 << 1) | 1; // bt = 2 (compressed), bsz = 1, last = 1
    let mut over_blk_max = Vec::new();
    over_blk_max.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    over_blk_max.push(0x80); // 4-byte FCS, single_segment = 0
    over_blk_max.push(0x00); // 1 KiB window => blk_max = 1024
    over_blk_max.extend_from_slice(&2000u32.to_le_bytes());
    over_blk_max.extend_from_slice(&comp_last.to_le_bytes()[..3]);
    over_blk_max.push(0x00);
    assert_eq!(
        validate_zstd_frames_inner(
            &over_blk_max,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(1500)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );
    assert!(matches!(
        decompress_with(Compression::Zstd, &over_blk_max, &mut out, 1500),
        Err(CompressError::Corrupt(_))
    ));

    // FCS = u64::MAX with a single compressed block exceeds frame_max -> Corrupt (never OOM).
    let mut max_fcs = Vec::new();
    max_fcs.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    max_fcs.push(0xC0); // 8-byte FCS, single_segment = 0
    max_fcs.push(0x00); // 1 KiB window => blk_max = 1024
    max_fcs.extend_from_slice(&u64::MAX.to_le_bytes());
    max_fcs.extend_from_slice(&comp_last.to_le_bytes()[..3]);
    max_fcs.push(0x00);
    assert_eq!(
        validate_zstd_frames_inner(
            &max_fcs,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(1500)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );
    assert_eq!(
        validate_zstd_frames_inner(
            &max_fcs,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(usize::MAX)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );

    // Single-segment frame with FCS > 128 KiB and only 1 compressed block -> Corrupt.
    let mut ss_over_128k = Vec::new();
    ss_over_128k.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    ss_over_128k.push(0xA0); // 4-byte FCS, single_segment = 1
    ss_over_128k.extend_from_slice(&200_000u32.to_le_bytes());
    ss_over_128k.extend_from_slice(&comp_last.to_le_bytes()[..3]);
    ss_over_128k.push(0x00);
    assert_eq!(
        validate_zstd_frames_inner(
            &ss_over_128k,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(150_000)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );

    // Empty single-segment frame (fcs = 0, single 0-byte raw last block) validates with exact 0 bounds.
    let mut empty_frame = Vec::new();
    empty_frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    empty_frame.push(0x20); // 1-byte FCS, single_segment = 1
    empty_frame.push(0); // FCS = 0
    empty_frame.extend_from_slice(&1u32.to_le_bytes()[..3]); // bt = 0 (raw), bsz = 0, last = 1
    assert_eq!(
        validate_zstd_frames_inner(
            &empty_frame,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Exact(0)
        ),
        Ok(())
    );
    assert_eq!(
        validate_zstd_frames_inner(
            &empty_frame,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Max(0)
        ),
        Ok(())
    );
    assert_eq!(
        validate_zstd_frames_inner(
            &empty_frame,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Exact(1)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );

    // Mixed multi-frame: Frame 1 (FCS = 100 + compressed block) + Frame 2 (no FCS + 100-byte RLE).
    // Exact interval is [200, 200], so max_bytes = 150 -> OutOfMemory and expected_len = 150 -> Corrupt.
    let mut multi = Vec::new();
    // Frame 1: FCS = 100, 1 compressed block
    multi.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    multi.push(0x80); // 4-byte FCS, single_segment = 0
    multi.push(0x00); // 1 KiB window
    multi.extend_from_slice(&100u32.to_le_bytes());
    multi.extend_from_slice(&comp_last.to_le_bytes()[..3]);
    multi.push(0x00);
    // Frame 2: no FCS, 100-byte RLE last block
    multi.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    multi.push(0x00); // no FCS, single_segment = 0
    multi.push(0x00); // 1 KiB window
    multi.extend_from_slice(&rle_hdr.to_le_bytes()[..3]);
    multi.push(b'A');

    assert_eq!(
        validate_zstd_frames_inner(&multi, DEFAULT_ZSTD_WINDOW_LOG_MAX, ZstdOutBound::Max(150)),
        Err(CompressError::OutOfMemory)
    );
    assert_eq!(
        decompress_with(Compression::Zstd, &multi, &mut out, 150),
        Err(CompressError::OutOfMemory)
    );
    assert_eq!(
        validate_zstd_frames_inner(
            &multi,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Exact(150)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );
    assert_eq!(
        validate_zstd_frames_inner(
            &multi,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Exact(250)
        ),
        Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
    );
    assert_eq!(
        validate_zstd_frames_inner(
            &multi,
            DEFAULT_ZSTD_WINDOW_LOG_MAX,
            ZstdOutBound::Exact(200)
        ),
        Ok(())
    );
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_skippable_only_and_empty_streams() {
    let mut skippable = Vec::new();
    skippable.extend_from_slice(&0x184D_2A50u32.to_le_bytes());
    skippable.extend_from_slice(&4u32.to_le_bytes());
    skippable.extend_from_slice(b"SKIP");

    let mut skippable_empty = Vec::new();
    skippable_empty.extend_from_slice(&0x184D_2A5Fu32.to_le_bytes());
    skippable_empty.extend_from_slice(&0u32.to_le_bytes());

    let mut skippable_multi = skippable.clone();
    skippable_multi.extend_from_slice(&skippable_empty);
    skippable_multi.extend_from_slice(&skippable);

    for stream in [&skippable, &skippable_empty, &skippable_multi] {
        assert_eq!(
            validate_zstd_frames(stream, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
            Ok(())
        );
        assert_eq!(
            validate_zstd_frames(stream, DEFAULT_ZSTD_WINDOW_LOG_MAX, 1),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );

        let mut out = alloc::vec![0xAA; 8];
        decompress_with(Compression::Zstd, stream, &mut out, 1024).unwrap();
        assert!(out.is_empty());

        out = alloc::vec![0xAA; 8];
        decompress_with(Compression::Zstd, stream, &mut out, 0).unwrap();
        assert!(out.is_empty());

        out = alloc::vec![0xAA; 8];
        decompress_zstd(stream, 0, &mut out, 1024).unwrap();
        assert!(out.is_empty());
        assert_eq!(
            decompress_zstd(stream, 1, &mut out, 1024),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );

        out = alloc::vec![0xAA; 8];
        decompress_zstd_ruzstd_incremental(stream, &mut out, 1024, false).unwrap();
        assert!(out.is_empty());

        out = alloc::vec![0xAA; 8];
        decompress_zstd_ruzstd_incremental(stream, &mut out, 0, true).unwrap();
        assert!(out.is_empty());

        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            out = alloc::vec![0xAA; 8];
            decompress_zstd_c_incremental(
                stream,
                &mut out,
                1024,
                false,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
            )
            .unwrap();
            assert!(out.is_empty());

            out = alloc::vec![0xAA; 8];
            decompress_zstd_c_incremental(stream, &mut out, 0, true, DEFAULT_ZSTD_WINDOW_LOG_MAX)
                .unwrap();
            assert!(out.is_empty());
        }
    }

    // Empty input must still be rejected as truncated.
    assert_eq!(
        validate_zstd_frames(b"", DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
        Err(CompressError::Corrupt("truncated Zstd frame"))
    );
    let mut out = Vec::new();
    assert_eq!(
        decompress_with(Compression::Zstd, b"", &mut out, 1024),
        Err(CompressError::Corrupt("truncated Zstd frame"))
    );
    assert_eq!(
        decompress_zstd(b"", 0, &mut out, 1024),
        Err(CompressError::Corrupt("truncated Zstd frame"))
    );
    for exact_len in [false, true] {
        out = alloc::vec![0xAA; 8];
        assert_eq!(
            decompress_zstd_ruzstd_incremental(b"", &mut out, 0, exact_len),
            Err(CompressError::Corrupt("truncated Zstd frame"))
        );
        assert!(out.is_empty());
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            out = alloc::vec![0xAA; 8];
            assert_eq!(
                decompress_zstd_c_incremental(
                    b"",
                    &mut out,
                    0,
                    exact_len,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ),
                Err(CompressError::Corrupt("truncated Zstd frame"))
            );
            assert!(out.is_empty());
        }
    }

    // Truncated skippable frame (header claims 4 bytes, only 2 present).
    let mut trunc_skip = Vec::new();
    trunc_skip.extend_from_slice(&0x184D_2A50u32.to_le_bytes());
    trunc_skip.extend_from_slice(&4u32.to_le_bytes());
    trunc_skip.extend_from_slice(b"SK");
    assert_eq!(
        validate_zstd_frames(&trunc_skip, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
        Err(CompressError::Corrupt("truncated Zstd skippable frame"))
    );
    assert_eq!(
        decompress_with(Compression::Zstd, &trunc_skip, &mut out, 1024),
        Err(CompressError::Corrupt("truncated Zstd skippable frame"))
    );
    assert_eq!(
        decompress_zstd(&trunc_skip, 0, &mut out, 1024),
        Err(CompressError::Corrupt("truncated Zstd skippable frame"))
    );
    assert_eq!(
        decompress_zstd_ruzstd_incremental(&trunc_skip, &mut out, 1024, false),
        Err(CompressError::Corrupt("ruzstd skip frame failed"))
    );
    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
    assert!(matches!(
        decompress_zstd_c_incremental(
            &trunc_skip,
            &mut out,
            1024,
            false,
            DEFAULT_ZSTD_WINDOW_LOG_MAX
        ),
        Err(CompressError::Corrupt(_))
    ));

    // Valid skippable frame followed by invalid trailing garbage bytes (4-byte bad magic and
    // 2-byte truncated trailer).
    let mut trailing_bad_magic = skippable.clone();
    trailing_bad_magic.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);
    let mut trailing_short = skippable.clone();
    trailing_short.extend_from_slice(&[0xDE, 0xAD]);
    for (bad_stream, expected_validate_err) in [
        (
            &trailing_bad_magic,
            CompressError::Corrupt("invalid Zstd frame magic"),
        ),
        (
            &trailing_short,
            CompressError::Corrupt("truncated Zstd frame"),
        ),
    ] {
        assert_eq!(
            validate_zstd_frames(bad_stream, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
            Err(expected_validate_err)
        );
        assert_eq!(
            decompress_with(Compression::Zstd, bad_stream, &mut out, 1024),
            Err(expected_validate_err)
        );
        assert_eq!(
            decompress_zstd(bad_stream, 0, &mut out, 1024),
            Err(expected_validate_err)
        );
        assert_eq!(
            decompress_zstd_ruzstd_incremental(bad_stream, &mut out, 1024, false),
            Err(CompressError::Corrupt("ruzstd decompression failed"))
        );
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        assert!(matches!(
            decompress_zstd_c_incremental(
                bad_stream,
                &mut out,
                1024,
                false,
                DEFAULT_ZSTD_WINDOW_LOG_MAX
            ),
            Err(CompressError::Corrupt(_))
        ));
    }
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_corrupt_high_expansion_streams_without_eager_allocation() {
    let fake_blocks: usize = if cfg!(miri) { 12 } else { 2048 };
    let claimed: usize = fake_blocks * (128 << 10);
    // Corrupt Zstd frame: valid 128 KiB window header + fake 1-byte compressed blocks whose
    // static upper bound reaches `claimed` (> 1 MiB and > 16x expansion).
    let build_corrupt = |with_fcs: bool| {
        let mut frame = Vec::new();
        frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        frame.push(if with_fcs { 0xC0 } else { 0x00 }); // 8-byte FCS or none; single_segment=0
        frame.push(7u8 << 3); // window = 1 << 17 = 128 KiB
        if with_fcs {
            frame.extend_from_slice(&(claimed as u64).to_le_bytes());
        }
        for i in 0..fake_blocks {
            let last = u32::from(i + 1 == fake_blocks);
            let hdr: u32 = (1u32 << 3) | (2u32 << 1) | last; // compressed block, 1 byte
            frame.extend_from_slice(&hdr.to_le_bytes()[..3]);
            frame.push(0xFF); // invalid compressed block byte
        }
        frame
    };

    for with_fcs in [false, true] {
        let corrupt = build_corrupt(with_fcs);
        let mut out = Vec::new();
        assert!(matches!(
            decompress_zstd(&corrupt, claimed, &mut out, claimed),
            Err(CompressError::Corrupt(_))
        ));
        assert!(
            out.capacity() <= 128 * 1024,
            "corrupt Zstd frame eagerly allocated {} bytes",
            out.capacity()
        );

        let mut out_rust = Vec::new();
        assert!(matches!(
            decompress_zstd_ruzstd_incremental(&corrupt, &mut out_rust, claimed, true),
            Err(CompressError::Corrupt(_))
        ));
        assert!(
            out_rust.capacity() <= 128 * 1024,
            "ruzstd incremental path eagerly allocated {} bytes",
            out_rust.capacity()
        );
    }

    // Valid multi-frame Zstd stream via RLE blocks succeeds identically through both native
    // and pure-Rust incremental paths (sized > 1 MiB on native to exercise streaming trigger).
    let (blk_sz, n_a, n_b): (usize, usize, usize) = if cfg!(miri) {
        (8 << 10, 2, 1)
    } else {
        (128 << 10, 8, 4)
    };
    let mut valid = Vec::new();
    for (byte, blocks) in [(b'A', n_a), (b'B', n_b)] {
        valid.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        valid.push(0x00); // no FCS, single_segment = 0
        valid.push(7u8 << 3); // 128 KiB window
        for i in 0..blocks {
            let last = u32::from(i + 1 == blocks);
            let hdr: u32 = ((blk_sz as u32) << 3) | (1u32 << 1) | last; // RLE block
            valid.extend_from_slice(&hdr.to_le_bytes()[..3]);
            valid.push(byte);
        }
    }
    let expected_len = (n_a + n_b) * blk_sz;
    let mut out_native = Vec::new();
    decompress_zstd(&valid, expected_len, &mut out_native, expected_len).unwrap();
    assert_eq!(out_native.len(), expected_len);
    assert!(out_native[..n_a * blk_sz].iter().all(|&b| b == b'A'));
    assert!(out_native[n_a * blk_sz..].iter().all(|&b| b == b'B'));

    let mut out_rust = Vec::new();
    decompress_zstd_ruzstd_incremental(&valid, &mut out_rust, expected_len, true).unwrap();
    assert_eq!(out_rust, out_native);

    // Small (<= 1 MiB) multi-frame + skippable frame through pure-Rust ruzstd incremental.
    let mut small_multi = Vec::new();
    small_multi.extend_from_slice(&0x184D_2A50u32.to_le_bytes());
    small_multi.extend_from_slice(&4u32.to_le_bytes());
    small_multi.extend_from_slice(b"SKIP");
    for msg in [&b"hello "[..], &b"zstd!"[..]] {
        small_multi.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        small_multi.push(0x20); // single_segment=1, 1-byte FCS
        small_multi.push(msg.len() as u8);
        let bh: u32 = ((msg.len() as u32) << 3) | 1; // raw last block
        small_multi.extend_from_slice(&bh.to_le_bytes()[..3]);
        small_multi.extend_from_slice(msg);
    }
    let mut small_out = Vec::new();
    decompress_zstd_ruzstd_incremental(&small_multi, &mut small_out, 11, true).unwrap();
    assert_eq!(&small_out, b"hello zstd!");
}

#[cfg(all(feature = "io-gzip", not(target_family = "wasm"), not(miri)))]
#[test]
fn gzip_multi_member_incremental_handles_valid_and_corrupt_trailing_without_eager_alloc() {
    let make_gzip_member = |payload: &[u8]| {
        let deflated = miniz_oxide::deflate::compress_to_vec(payload, 6);
        let mut gz = alloc::vec![0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255];
        gz.extend_from_slice(&deflated);
        gz.extend_from_slice(&crate::io::checksum::crc32_ieee(payload).to_le_bytes());
        gz.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        gz
    };

    // 1. Valid member followed by corrupt trailing bytes claiming 256 MiB must fail
    //    incrementally without eagerly allocating 256 MiB.
    const CLAIMED: usize = 256 * 1024 * 1024;
    let part_a = alloc::vec![b'A'; 100 * 1024];
    let mut corrupt_big = make_gzip_member(&part_a);
    // 260 KiB of corrupt trailing bytes passes RFC 1951's 1032x expansion cap for 256 MiB.
    corrupt_big.extend(core::iter::repeat_n(0xDEu8, 260 * 1024));
    let mut out = Vec::new();
    assert!(matches!(
        decompress_gzip(&corrupt_big, CLAIMED, &mut out, CLAIMED),
        Err(CompressError::Corrupt(_))
    ));
    assert!(
        out.capacity() <= 512 * 1024,
        "corrupt trailing gzip eagerly allocated {} bytes",
        out.capacity()
    );
    // Also verify small trailing-garbage payload fails cleanly.
    let mut corrupt_trailing = make_gzip_member(&part_a);
    corrupt_trailing.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22, 0x33]);
    let mut out_small = Vec::new();
    assert!(matches!(
        decompress_gzip(&corrupt_trailing, 150 * 1024, &mut out_small, 1024 * 1024),
        Err(CompressError::Corrupt(_))
    ));

    // 2. Valid two-member gzip stream (> 64 KiB and > 16x expansion) decodes both members.
    let part_b = alloc::vec![b'B'; 100 * 1024];
    let mut two_member = make_gzip_member(&part_a);
    two_member.extend_from_slice(&make_gzip_member(&part_b));
    let mut out_multi = Vec::new();
    decompress_gzip(
        &two_member,
        part_a.len() + part_b.len(),
        &mut out_multi,
        1024 * 1024,
    )
    .unwrap();
    assert_eq!(out_multi.len(), part_a.len() + part_b.len());
    assert!(out_multi[..part_a.len()].iter().all(|&b| b == b'A'));
    assert!(out_multi[part_a.len()..].iter().all(|&b| b == b'B'));
}

#[test]
fn compress_block_roundtrips_all_enabled_codecs() {
    let mut big = Vec::with_capacity(if cfg!(miri) { 2048 } else { 80 * 1024 });
    let n_recs = if cfg!(miri) { 32u32 } else { 2048u32 };
    for i in 0..n_recs {
        big.extend_from_slice(b"{\"key\":\"stury-columnar-page\",\"n\":");
        big.extend_from_slice(&i.to_le_bytes());
        big.extend_from_slice(b",\"pad\":\"aaaaaaaaaaaaaaaa\"}\n");
    }
    let samples: &[&[u8]] = &[
        b"",
        b"a",
        b"hello world",
        b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        b"abcabcabcabcabcabcxyz1234567890abcabcabcabc",
        &big,
    ];

    let mut comp = Vec::new();
    let mut decomp = Vec::new();
    for &codec in &[
        Codec::Uncompressed,
        Codec::Snappy,
        Codec::Lz4Raw,
        Codec::Gzip,
        Codec::Zstd,
    ] {
        for &sample in samples {
            let res = compress_block(codec, sample, &mut comp);
            match codec {
                Codec::Gzip if !cfg!(feature = "io-gzip") => {
                    assert!(matches!(res, Err(CompressError::Unsupported(_))));
                    continue;
                }
                Codec::Zstd
                    if !cfg!(all(
                        feature = "io-zstd-c",
                        not(target_family = "wasm"),
                        not(miri)
                    )) =>
                {
                    assert!(matches!(res, Err(CompressError::Unsupported(_))));
                    continue;
                }
                _ => res.unwrap(),
            }
            if sample.len() > 1024 && codec != Codec::Uncompressed {
                assert!(
                    comp.len() < sample.len(),
                    "{codec:?} failed to shrink repetitive block ({} vs {})",
                    comp.len(),
                    sample.len()
                );
            }
            decompress_block(codec, &comp, sample.len(), &mut decomp, 1 << 20).unwrap();
            assert_eq!(
                decomp.as_slice(),
                sample,
                "round-trip mismatch for {codec:?} len={}",
                sample.len()
            );
        }
    }
}

#[test]
fn lz4_frame_dependent_blocks_checksums_and_streaming_reader() {
    let mut payload = Vec::new();
    let reps = if cfg!(miri) { 16u32 } else { 4096u32 };
    for i in 0..reps {
        payload.extend_from_slice(b"{\"id\":");
        payload.extend_from_slice(&i.to_le_bytes());
        payload.extend_from_slice(b",\"msg\":\"stury-lz4-stream-test-payload\"}\n");
    }
    let mut frame = Vec::new();
    compress_lz4_frame(&payload, &mut frame).unwrap();
    assert!(frame.len() < payload.len());

    let mut oneshot = Vec::new();
    decompress_lz4_frame(&frame, Some(payload.len()), &mut oneshot, payload.len()).unwrap();
    assert_eq!(oneshot, payload);

    let mut multi = Vec::new();
    multi.extend_from_slice(&0x184D_2A53u32.to_le_bytes());
    multi.extend_from_slice(&3u32.to_le_bytes());
    multi.extend_from_slice(b"XYZ");
    multi.extend_from_slice(&frame);
    multi.extend_from_slice(&frame);

    let mut reader = Lz4FrameReader::new(multi.as_slice());
    let mut streamed = Vec::new();
    let mut chunk = [0u8; 7];
    loop {
        let n = reader.read(&mut chunk).unwrap();
        if n == 0 {
            break;
        }
        streamed.extend_from_slice(&chunk[..n]);
    }
    assert_eq!(streamed.len(), payload.len() * 2);
    assert_eq!(&streamed[..payload.len()], payload.as_slice());
    assert_eq!(&streamed[payload.len()..], payload.as_slice());

    // Dependent multi-block frame with block checksum + content size + content checksum.
    let mut dep = Vec::new();
    dep.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
    let mut hdr = [0u8; 10];
    hdr[0] = 0x5C;
    hdr[1] = 0x40;
    hdr[2..10].copy_from_slice(&16u64.to_le_bytes());
    dep.extend_from_slice(&hdr);
    dep.push((xxh32_seed0(&hdr) >> 8) as u8);
    let b1 = b"abcdefgh";
    dep.extend_from_slice(&(8u32 | 0x8000_0000).to_le_bytes());
    dep.extend_from_slice(b1);
    dep.extend_from_slice(&xxh32_seed0(b1).to_le_bytes());
    let b2: [u8; 3] = [0x04, 8, 0];
    dep.extend_from_slice(&(b2.len() as u32).to_le_bytes());
    dep.extend_from_slice(&b2);
    dep.extend_from_slice(&xxh32_seed0(&b2).to_le_bytes());
    dep.extend_from_slice(&0u32.to_le_bytes());
    dep.extend_from_slice(&xxh32_seed0(b"abcdefghabcdefgh").to_le_bytes());

    let mut dep_out = Vec::new();
    decompress_lz4_frame(&dep, Some(16), &mut dep_out, 64).unwrap();
    assert_eq!(&dep_out, b"abcdefghabcdefgh");

    let mut dep_reader = Lz4FrameReader::new(dep.as_slice());
    let mut dep_stream = [0u8; 32];
    let mut total = 0;
    loop {
        let n = dep_reader.read(&mut dep_stream[total..]).unwrap();
        if n == 0 {
            break;
        }
        total += n;
    }
    assert_eq!(&dep_stream[..total], b"abcdefghabcdefgh");

    // Corrupt content checksum rejected by both one-shot and streaming readers.
    let mut bad_cchk = dep.clone();
    *bad_cchk.last_mut().unwrap() ^= 0xFF;
    assert!(decompress_lz4_frame(&bad_cchk, Some(16), &mut dep_out, 64).is_err());
    let mut bad_reader = Lz4FrameReader::new(bad_cchk.as_slice());
    let mut sink = [0u8; 32];
    let mut saw_err = false;
    loop {
        match bad_reader.read(&mut sink) {
            Ok(0) => break,
            Ok(_) => continue,
            Err(e) => {
                assert_eq!(e, IoError::Corrupt);
                saw_err = true;
                break;
            }
        }
    }
    assert!(saw_err);

    // Max output limit enforcement in streaming reader (compressed block).
    let mut capped = Lz4FrameReader::new(dep.as_slice()).with_max_output_bytes(8);
    assert_eq!(capped.read(&mut sink), Err(IoError::OutOfMemory));
    assert_eq!(capped.read(&mut sink), Err(IoError::OutOfMemory));
    assert_eq!(capped.read(&mut []), Err(IoError::OutOfMemory));

    // Pre-budget check rejects oversized uncompressed block before allocating/reading.
    let mut big_uncomp = Vec::new();
    big_uncomp.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
    let hdr_u = [0x60u8, 0x40u8];
    big_uncomp.extend_from_slice(&hdr_u);
    big_uncomp.push((xxh32_seed0(&hdr_u) >> 8) as u8);
    big_uncomp.extend_from_slice(&(65_536u32 | 0x8000_0000).to_le_bytes());
    big_uncomp.resize(big_uncomp.len() + 65_536 + 4, 0);
    let mut capped_u = Lz4FrameReader::new(big_uncomp.as_slice()).with_max_output_bytes(64);
    assert_eq!(capped_u.read(&mut sink), Err(IoError::OutOfMemory));
    assert!(capped_u.out_buf.capacity() == 0);
    assert_eq!(capped_u.read(&mut sink), Err(IoError::OutOfMemory));
    assert_eq!(capped_u.read(&mut []), Err(IoError::OutOfMemory));

    // Sticky fault after corrupt content checksum.
    let mut sticky = Lz4FrameReader::new(bad_cchk.as_slice());
    let mut saw_sticky = false;
    loop {
        match sticky.read(&mut sink) {
            Ok(0) => break,
            Ok(_) => continue,
            Err(e) => {
                assert_eq!(e, IoError::Corrupt);
                assert_eq!(sticky.read(&mut sink), Err(IoError::Corrupt));
                assert_eq!(sticky.read(&mut []), Err(IoError::Corrupt));
                saw_sticky = true;
                break;
            }
        }
    }
    assert!(saw_sticky);
}

#[test]
fn output_codec_parse_and_extension() {
    use alloc::string::ToString;
    let cases: &[(&str, OutputCodec)] = &[
        ("none", OutputCodec::None),
        ("RAW", OutputCodec::None),
        ("uncompressed", OutputCodec::None),
        ("identity", OutputCodec::None),
        ("gzip", OutputCodec::Gzip),
        ("GZ", OutputCodec::Gzip),
        (" zstd ", OutputCodec::Zstd),
        ("zst", OutputCodec::Zstd),
        ("lz4", OutputCodec::Lz4),
        ("lz4-frame", OutputCodec::Lz4),
        ("LZ4_FRAME", OutputCodec::Lz4),
    ];
    for &(name, expected) in cases {
        assert_eq!(OutputCodec::parse(name), Some(expected), "name={name:?}");
        assert_eq!(
            OutputCodec::parse(expected.canonical_name()),
            Some(expected)
        );
        assert_eq!(expected.to_string(), expected.canonical_name());
    }
    assert_eq!(OutputCodec::parse(""), None);
    assert_eq!(OutputCodec::parse("brotli"), None);
    assert_eq!(OutputCodec::from_extension(".gz"), Some(OutputCodec::Gzip));
    assert_eq!(
        OutputCodec::from_extension(" .gz "),
        Some(OutputCodec::Gzip)
    );
    assert_eq!(OutputCodec::from_extension("zst"), Some(OutputCodec::Zstd));
    assert_eq!(OutputCodec::from_extension(".LZ4"), Some(OutputCodec::Lz4));
    assert_eq!(OutputCodec::from_extension("json"), None);
}

fn make_multiblock_payload(target_bytes: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(target_bytes + 64);
    let mut i = 0u32;
    while out.len() < target_bytes {
        out.extend_from_slice(b"{\"idx\":");
        out.extend_from_slice(&i.to_le_bytes());
        out.extend_from_slice(b",\"msg\":\"stury-streaming-compression-roundtrip-payload\"}\n");
        i += 1;
    }
    out.truncate(target_bytes);
    out
}

#[test]
fn compress_bytes_and_decompress_stream_roundtrip_all_codecs() {
    let big = make_multiblock_payload(if cfg!(miri) { 4096 } else { 256 * 1024 });
    let payloads: &[&[u8]] = &[b"", b"a", b"hello compressed world!", &big];

    let configs: &[(OutputCodec, &[Option<i32>])] = &[
        (OutputCodec::None, &[None]),
        (OutputCodec::Lz4, &[None, Some(1)]),
        (
            OutputCodec::Gzip,
            &[None, Some(0), Some(1), Some(6), Some(9)],
        ),
        (OutputCodec::Zstd, &[None, Some(1), Some(3), Some(9)]),
    ];

    let mut comp = Vec::new();
    let mut decomp = Vec::new();
    for &(codec, levels) in configs {
        for &level in levels {
            for &sample in payloads {
                let res = compress_bytes(codec, level, sample, &mut comp);
                match codec {
                    OutputCodec::Gzip if !cfg!(feature = "io-gzip") => {
                        assert!(matches!(res, Err(CompressError::Unsupported(_))));
                        continue;
                    }
                    OutputCodec::Zstd
                        if !cfg!(all(
                            feature = "io-zstd-c",
                            not(target_family = "wasm"),
                            not(miri)
                        )) =>
                    {
                        assert!(matches!(res, Err(CompressError::Unsupported(_))));
                        continue;
                    }
                    _ => res.unwrap(),
                }

                if codec == OutputCodec::Gzip {
                    assert!(comp.len() >= 18 && comp[0] == 0x1F && comp[1] == 0x8B);
                    #[cfg(feature = "io-gzip")]
                    {
                        let mut portable = Vec::new();
                        decompress_gzip_portable(&comp, &mut portable, sample.len(), true).unwrap();
                        assert_eq!(portable.as_slice(), sample);
                    }
                } else if codec == OutputCodec::Lz4 {
                    assert!(comp.len() >= 15);
                    assert_eq!(
                        u32::from_le_bytes(comp[..4].try_into().unwrap()),
                        LZ4_FRAME_MAGIC
                    );
                } else if codec == OutputCodec::Zstd {
                    assert!(comp.len() >= 9);
                    assert_eq!(
                        u32::from_le_bytes(comp[..4].try_into().unwrap()),
                        0xFD2F_B528
                    );
                }

                decompress_stream(codec, &comp, &mut decomp, 1 << 20).unwrap();
                assert_eq!(
                    decomp.as_slice(),
                    sample,
                    "compress_bytes roundtrip failed codec={codec:?} level={level:?} len={}",
                    sample.len()
                );

                // `max_bytes` cap must reject streams larger than the budget.
                if sample.len() > 16 {
                    assert_eq!(
                        decompress_stream(codec, &comp, &mut decomp, sample.len() - 1),
                        Err(CompressError::OutOfMemory),
                        "max_bytes cap failed codec={codec:?}"
                    );
                }
            }
        }
    }
}

#[cfg(feature = "std")]
#[test]
fn compress_writer_streaming_roundtrip_all_codecs() {
    use std::io::Write;

    let big = make_multiblock_payload(if cfg!(miri) { 4096 } else { 256 * 1024 });
    let payloads: &[&[u8]] = &[b"", b"short payload", &big];
    let configs: &[(OutputCodec, Option<i32>)] = &[
        (OutputCodec::None, None),
        (OutputCodec::Lz4, None),
        (OutputCodec::Gzip, None),
        (OutputCodec::Gzip, Some(1)),
        (OutputCodec::Gzip, Some(9)),
        (OutputCodec::Zstd, None),
        (OutputCodec::Zstd, Some(1)),
        (OutputCodec::Zstd, Some(7)),
    ];

    let mut decomp = Vec::new();
    for &(codec, level) in configs {
        for &sample in payloads {
            let res = CompressWriter::new(Vec::<u8>::new(), codec, level);
            let mut writer = match codec {
                OutputCodec::Gzip if !cfg!(feature = "io-gzip") => {
                    assert!(res.is_err());
                    continue;
                }
                OutputCodec::Zstd
                    if !cfg!(all(
                        feature = "io-zstd-c",
                        not(target_family = "wasm"),
                        not(miri)
                    )) =>
                {
                    assert!(res.is_err());
                    continue;
                }
                _ => res.unwrap(),
            };
            assert_eq!(writer.codec(), codec);

            // Write in uneven chunk sizes with intermediate flushes to stress streaming state.
            let mut pos = 0usize;
            let step_sizes: &[usize] = &[13, 777, 16_384, 70_000];
            let mut step_idx = 0usize;
            while pos < sample.len() {
                let take = step_sizes[step_idx % step_sizes.len()].min(sample.len() - pos);
                writer.write_all(&sample[pos..pos + take]).unwrap();
                pos += take;
                step_idx += 1;
                if step_idx.is_multiple_of(3) {
                    writer.flush().unwrap();
                }
            }
            let compressed = writer.finish().unwrap();

            if sample.len() >= 64 * 1024 && codec != OutputCodec::None {
                assert!(
                    compressed.len() < sample.len(),
                    "{codec:?} failed to compress 256 KiB payload ({} vs {})",
                    compressed.len(),
                    sample.len()
                );
            }

            // Verify roundtrip through `decompress_stream`.
            decompress_stream(codec, &compressed, &mut decomp, 1 << 20).unwrap();
            assert_eq!(
                decomp.as_slice(),
                sample,
                "CompressWriter roundtrip mismatch codec={codec:?} level={level:?} len={}",
                sample.len()
            );

            // Also independently verify Gzip with portable `miniz_oxide` + IEEE CRC32/ISIZE
            // and LZ4 with streaming `Lz4FrameReader` (7-byte reads).
            #[cfg(feature = "io-gzip")]
            if codec == OutputCodec::Gzip {
                let mut portable = Vec::new();
                decompress_gzip_portable(&compressed, &mut portable, sample.len(), true).unwrap();
                assert_eq!(portable.as_slice(), sample);
            }
            if codec == OutputCodec::Lz4 {
                let mut lr = Lz4FrameReader::new(compressed.as_slice());
                let mut got = Vec::new();
                let mut tmp = [0u8; 7];
                loop {
                    let n = lr.read(&mut tmp).unwrap();
                    if n == 0 {
                        break;
                    }
                    got.extend_from_slice(&tmp[..n]);
                }
                assert_eq!(got.as_slice(), sample);
            }
        }
    }
}

#[cfg(all(feature = "std", feature = "io-gzip"))]
#[test]
fn gzip_portable_writer_roundtrip_and_io_errors() {
    use std::io::{Error as StdIoError, ErrorKind, Result as StdIoResult, Write};

    #[derive(Debug)]
    struct FailWriter {
        remaining: usize,
        fail_flush: bool,
    }

    impl Write for FailWriter {
        fn write(&mut self, buf: &[u8]) -> StdIoResult<usize> {
            if self.remaining == 0 {
                return Err(StdIoError::new(ErrorKind::BrokenPipe, "sink failed"));
            }
            let n = buf.len().min(self.remaining);
            self.remaining -= n;
            Ok(n)
        }

        fn flush(&mut self) -> StdIoResult<()> {
            if self.fail_flush {
                Err(StdIoError::new(ErrorKind::BrokenPipe, "flush failed"))
            } else {
                Ok(())
            }
        }
    }

    let big = make_multiblock_payload(if cfg!(miri) { 4096 } else { 64 * 1024 });
    let samples: &[&[u8]] = &[b"", b"hello portable gzip!", &big];
    let mut out = Vec::new();
    for &level in &[0, 1, 6, 9] {
        for &sample in samples {
            let mut w = writer::GzipPortableWriter::new(Vec::<u8>::new(), level);
            assert_eq!(w.write_bytes(&[]).unwrap(), 0);
            let mut pos = 0usize;
            let chunks: &[usize] = &[7, 257, 17_000];
            let mut idx = 0usize;
            while pos < sample.len() {
                let take = chunks[idx % chunks.len()].min(sample.len() - pos);
                assert_eq!(w.write_bytes(&sample[pos..pos + take]).unwrap(), take);
                pos += take;
                idx += 1;
                if idx.is_multiple_of(2) {
                    w.flush().unwrap();
                }
            }
            let gz = w.finish().unwrap();
            decompress_with(Compression::Gzip, &gz, &mut out, 1 << 20).unwrap();
            assert_eq!(out.as_slice(), sample);
            decompress_gzip_portable(&gz, &mut out, sample.len(), true).unwrap();
            assert_eq!(out.as_slice(), sample);
        }
    }

    // Propagates write error on header emission in write_bytes.
    let mut hdr_fail = writer::GzipPortableWriter::new(
        FailWriter {
            remaining: 0,
            fail_flush: false,
        },
        6,
    );
    let err = hdr_fail.write_bytes(b"hello").unwrap_err();
    assert_eq!(err.kind(), ErrorKind::BrokenPipe);

    // Propagates flush error from underlying writer.
    let mut flush_fail = writer::GzipPortableWriter::new(
        FailWriter {
            remaining: usize::MAX,
            fail_flush: true,
        },
        6,
    );
    flush_fail.write_bytes(b"hello").unwrap();
    let err = flush_fail.flush().unwrap_err();
    assert_eq!(err.kind(), ErrorKind::BrokenPipe);

    // Propagates trailer write error in finish().
    let mut ref_w = writer::GzipPortableWriter::new(Vec::<u8>::new(), 6);
    ref_w.write_bytes(b"hello").unwrap();
    let full_len = ref_w.finish().unwrap().len();
    assert!(full_len > 18);
    let mut trailer_fail = writer::GzipPortableWriter::new(
        FailWriter {
            remaining: full_len - 4,
            fail_flush: false,
        },
        6,
    );
    trailer_fail.write_bytes(b"hello").unwrap();
    let err = trailer_fail.finish().unwrap_err();
    assert_eq!(err.kind(), ErrorKind::BrokenPipe);
}

#[cfg(feature = "std")]
#[test]
fn compress_writer_drop_finalizes_trailer() {
    use std::io::Write;
    let payload = b"drop-finalized streaming frame payload";
    let mut sink = Vec::new();
    {
        let mut w = CompressWriter::new(&mut sink, OutputCodec::Lz4, None).unwrap();
        w.write_all(payload).unwrap();
        // Intentionally drop without calling `finish()`.
    }
    let mut out = Vec::new();
    decompress_stream(OutputCodec::Lz4, &sink, &mut out, 1024).unwrap();
    assert_eq!(out.as_slice(), payload);

    #[cfg(feature = "io-gzip")]
    {
        let mut gz_sink = Vec::new();
        {
            let mut w = CompressWriter::new(&mut gz_sink, OutputCodec::Gzip, Some(6)).unwrap();
            w.write_all(payload).unwrap();
        }
        decompress_stream(OutputCodec::Gzip, &gz_sink, &mut out, 1024).unwrap();
        assert_eq!(out.as_slice(), payload);
    }

    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
    {
        let mut zst_sink = Vec::new();
        {
            let mut w = CompressWriter::new(&mut zst_sink, OutputCodec::Zstd, Some(3)).unwrap();
            w.write_all(payload).unwrap();
        }
        decompress_stream(OutputCodec::Zstd, &zst_sink, &mut out, 1024).unwrap();
        assert_eq!(out.as_slice(), payload);
    }
}

#[cfg(all(
    test,
    feature = "std",
    feature = "io-gzip",
    not(target_family = "wasm"),
    not(miri)
))]
#[test]
fn compress_writer_gzip_interop_with_system_gzip() {
    use std::io::Write;
    use std::process::{Command, Stdio};

    let payload = make_multiblock_payload(128 * 1024);
    let mut w = CompressWriter::new(Vec::new(), OutputCodec::Gzip, Some(6)).unwrap();
    for ch in payload.chunks(4093) {
        w.write_all(ch).unwrap();
    }
    let gz = w.finish().unwrap();

    let Ok(mut child) = Command::new("gzip")
        .arg("-dc")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
    else {
        return;
    };
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(&gz).unwrap();
    }
    let out = child.wait_with_output().unwrap();
    assert!(
        out.status.success(),
        "system gzip -dc failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(out.stdout, payload);
}

#[test]
fn detect_compression_and_decompress_auto_bz2_xz_lz4_raw() {
    let bz2_hello: &[u8] = &[
        66, 90, 104, 49, 49, 65, 89, 38, 83, 89, 206, 74, 182, 235, 0, 0, 4, 217, 128, 0, 16, 96,
        4, 16, 0, 22, 100, 208, 144, 32, 0, 34, 19, 70, 70, 105, 30, 161, 76, 0, 19, 70, 206, 160,
        94, 236, 73, 247, 93, 9, 169, 63, 23, 114, 69, 56, 80, 144, 206, 74, 182, 235,
    ];
    let xz_hello: &[u8] = &[
        253, 55, 122, 88, 90, 0, 0, 4, 230, 214, 180, 70, 4, 192, 21, 17, 33, 1, 22, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 178, 24, 220, 95, 1, 0, 16, 104, 101, 108, 108, 111, 44, 32, 120, 122, 32, 119,
        111, 114, 108, 100, 33, 10, 0, 0, 0, 0, 131, 147, 95, 90, 157, 165, 172, 246, 0, 1, 49, 17,
        107, 146, 107, 140, 31, 182, 243, 125, 1, 0, 0, 0, 0, 4, 89, 90,
    ];
    assert_eq!(detect_compression(bz2_hello), Compression::Bzip2);
    assert_eq!(detect_compression(b"BZh9"), Compression::Bzip2);
    assert_eq!(detect_compression(b"BZh1notablock!"), Compression::None);
    assert_eq!(detect_compression(xz_hello), Compression::Xz);
    assert_eq!(detect_compression(b"{\"plain\":1}"), Compression::None);
    assert_eq!(Compression::parse("bz2"), Some(Compression::Bzip2));
    assert_eq!(Compression::parse("xz"), Some(Compression::Xz));
    assert_eq!(
        Compression::from_extension(".bz2"),
        Some(Compression::Bzip2)
    );
    assert_eq!(Compression::from_extension("xz"), Some(Compression::Xz));

    let mut out = Vec::new();
    assert_eq!(
        decompress_auto(bz2_hello, &mut out, 1024).unwrap(),
        Compression::Bzip2
    );
    assert_eq!(out, b"hello, bzip2 world!\n");

    assert_eq!(
        decompress_auto(xz_hello, &mut out, 1024).unwrap(),
        Compression::Xz
    );
    assert_eq!(out, b"hello, xz world!\n");

    let mut lz4 = Vec::new();
    compress_bytes(OutputCodec::Lz4, None, b"lz4 auto", &mut lz4).unwrap();
    assert_eq!(detect_compression(&lz4), Compression::Lz4);
    assert_eq!(
        decompress_auto(&lz4, &mut out, 1024).unwrap(),
        Compression::Lz4
    );
    assert_eq!(out, b"lz4 auto");

    assert_eq!(
        decompress_auto(b"plain", &mut out, 1024).unwrap(),
        Compression::None
    );
    assert_eq!(out, b"plain");
}

#[cfg(feature = "io-gzip")]
#[test]
fn deflate_raw_portable_roundtrip_window_limits_and_trailing_bytes() {
    let payload = b"raw rfc 1951 deflate payload repeated repeated repeated!";
    let mut comp = Vec::new();
    compress_deflate_raw(payload, 6, &mut comp).unwrap();
    let mut out = Vec::new();
    decompress_deflate_raw(&comp, &mut out, 1024).unwrap();
    assert_eq!(out, payload);
    decompress_deflate_raw_portable(&comp, &mut out, 1024).unwrap();
    assert_eq!(out, payload);
    assert_eq!(
        decompress_deflate_raw_portable(&comp, &mut out, payload.len() - 1),
        Err(OutOfMemory)
    );
    assert!(out.len() < payload.len());
    assert_eq!(
        decompress_deflate_raw_portable_exact(&comp, &mut out, payload.len() - 1),
        Err(Corrupt("DEFLATE exceeded declared size"))
    );
    assert!(out.len() < payload.len());
    // Truncated stream returns Corrupt (not OutOfMemory) even with exact max_bytes.
    let trunc = &comp[..comp.len().saturating_sub(2)];
    let mut trunc_out = Vec::new();
    assert!(matches!(
        decompress_deflate_raw(trunc, &mut trunc_out, payload.len()),
        Err(Corrupt(_))
    ));
    assert!(matches!(
        decompress_deflate_raw_portable(trunc, &mut trunc_out, payload.len()),
        Err(Corrupt(_))
    ));
    assert!(trunc_out.len() <= payload.len());
    // Empty input is rejected.
    assert!(matches!(
        decompress_deflate_raw(b"", &mut out, 1024),
        Err(Corrupt(_))
    ));
    assert!(matches!(
        decompress_deflate_raw_portable(b"", &mut out, 1024),
        Err(Corrupt(_))
    ));
    // Trailing garbage bytes are rejected.
    comp.push(0xAA);
    assert!(matches!(
        decompress_deflate_raw(&comp, &mut out, 1024),
        Err(Corrupt(_))
    ));
    assert!(matches!(
        decompress_deflate_raw_portable(&comp, &mut out, 1024),
        Err(Corrupt(_))
    ));

    // Exercise portable LZ77 window retention across multiple 4 KiB chunks.
    let long = alloc::vec![b'a'; 16_384];
    compress_deflate_raw(&long, 6, &mut comp).unwrap();
    decompress_deflate_raw(&comp, &mut out, 32_768).unwrap();
    assert_eq!(out, long);
    decompress_deflate_raw_portable(&comp, &mut out, 32_768).unwrap();
    assert_eq!(out, long);
    assert_eq!(
        decompress_deflate_raw_portable(&comp, &mut out, 16_383),
        Err(OutOfMemory)
    );
    assert!(out.len() <= 16_383);
}

#[test]
fn lz4_frame_streaming_block_max_and_content_size_boundaries() {
    let make_rle_block = |len: usize| -> Vec<u8> {
        assert!(len >= 20);
        let mut b = alloc::vec![0x1F, b'a', 1, 0];
        let mut extra = len - 20;
        while extra >= 255 {
            b.push(255);
            extra -= 255;
        }
        b.push(extra as u8);
        b
    };
    let make_frame = |bd: u8, content_size: Option<u64>, block: &[u8]| -> Vec<u8> {
        let mut f = Vec::new();
        f.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
        let mut hdr = Vec::new();
        hdr.push(if content_size.is_some() { 0x68 } else { 0x60 });
        hdr.push(bd);
        if let Some(cs) = content_size {
            hdr.extend_from_slice(&cs.to_le_bytes());
        }
        f.extend_from_slice(&hdr);
        f.push((xxh32_seed0(&hdr) >> 8) as u8);
        f.extend_from_slice(&(block.len() as u32).to_le_bytes());
        f.extend_from_slice(block);
        f.extend_from_slice(&0u32.to_le_bytes());
        f
    };
    let read_all = |frame: &[u8], cap: u64| -> Result<Vec<u8>, IoError> {
        let mut r = Lz4FrameReader::new(frame).with_max_output_bytes(cap);
        let mut out = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            let n = r.read(&mut buf)?;
            if n == 0 {
                return Ok(out);
            }
            out.extend_from_slice(&buf[..n]);
        }
    };

    // r == block_max_size - 1: a valid block of block_max_size hits OutOfMemory,
    // while a block exceeding block_max_size returns Corrupt (not OutOfMemory).
    let bms = 65_536usize;
    let blk_eq = make_rle_block(bms);
    let blk_over = make_rle_block(bms + 1);
    assert_eq!(
        read_all(&make_frame(0x40, None, &blk_eq), (bms - 1) as u64),
        Err(IoError::OutOfMemory)
    );
    assert_eq!(
        read_all(&make_frame(0x40, None, &blk_over), (bms - 1) as u64),
        Err(IoError::Corrupt)
    );
    assert_eq!(
        read_all(&make_frame(0x40, None, &blk_eq), (bms - 2) as u64),
        Err(IoError::OutOfMemory)
    );

    // content_size < max_output_bytes (with 4 MiB block_max_size): compressed block
    // exceeding content_size returns Corrupt instead of OutOfMemory.
    let blk_20 = make_rle_block(20);
    assert_eq!(
        read_all(&make_frame(0x70, Some(16), &blk_20), 1024),
        Err(IoError::Corrupt)
    );
    // Exact boundary content_size == max_output_bytes also reports Corrupt on overflow.
    assert_eq!(
        read_all(&make_frame(0x70, Some(16), &blk_20), 16),
        Err(IoError::Corrupt)
    );
    // Uncompressed block exceeding content_size reports Corrupt even when remaining < bsz.
    let mut uncomp_frame = Vec::new();
    uncomp_frame.extend_from_slice(&LZ4_FRAME_MAGIC.to_le_bytes());
    let mut hdr = alloc::vec![0x68, 0x70];
    hdr.extend_from_slice(&16u64.to_le_bytes());
    uncomp_frame.extend_from_slice(&hdr);
    uncomp_frame.push((xxh32_seed0(&hdr) >> 8) as u8);
    let uncomp_payload = [b'a'; 20];
    uncomp_frame.extend_from_slice(&(0x8000_0000u32 | uncomp_payload.len() as u32).to_le_bytes());
    uncomp_frame.extend_from_slice(&uncomp_payload);
    uncomp_frame.extend_from_slice(&0u32.to_le_bytes());
    assert_eq!(read_all(&uncomp_frame, 18), Err(IoError::Corrupt));
    // When content_size > max_output_bytes, start_next_frame rejects with OutOfMemory.
    assert_eq!(
        read_all(&make_frame(0x70, Some(32), &make_rle_block(32)), 31),
        Err(IoError::OutOfMemory)
    );

    // Truncated literal lengths/bodies and zero/OOB match offset + oversized match length
    // report Corrupt (never OutOfMemory) even under a tight output cap.
    let mut trunc_multi_ff_lits = alloc::vec![0xF0, 0xFF, 0xFF, 0x00];
    trunc_multi_ff_lits.resize(4 + 270, b'a');
    let mut unterminated_ff_lits = alloc::vec![0xF0, 0xFF];
    unterminated_ff_lits.resize(2 + 271, 0xFF);
    let corrupt_blocks: &[&[u8]] = &[
        &[0xE0],
        &[0xF0, 0x00],
        &[0xF0, 0xFF],
        &[0x1F, b'a', 0x01, 0x00, 0xFF],
        &[0x1F, b'a', 0x01, 0x00, 0xFF, 0xFF],
        &[0x1F, b'a', 0x00, 0x00, 0xFF, 0x00],
        &trunc_multi_ff_lits,
        &unterminated_ff_lits,
    ];
    for block in corrupt_blocks {
        assert_eq!(
            read_all(&make_frame(0x40, None, block), 10),
            Err(IoError::Corrupt),
            "expected Corrupt for block {block:02X?}"
        );
    }
}

#[cfg(any(feature = "io-gzip", feature = "io-zstd"))]
#[test]
fn grow_inc_out_reused_capacity_and_error_truncation() {
    // Fresh empty Vec grows incrementally (8 KiB), never eagerly to `limit`.
    let mut fresh = Vec::new();
    grow_inc_out(&mut fresh, 1, 4096, 1 << 20).unwrap();
    assert_eq!(fresh.len(), 8192);

    // Large pre-sized Vec reuses its existing allocation without reallocating AND only
    // zeroes incrementally (8 KiB on the first step, never O(capacity)) while strictly
    // clamping to `limit` when `limit < 8 KiB`.
    let large_cap = if cfg!(miri) { 64 * 1024 } else { 1 << 20 };
    let mut reused = Vec::with_capacity(large_cap);
    let orig_ptr = reused.as_ptr();
    grow_inc_out(&mut reused, 1, 4096, large_cap).unwrap();
    assert_eq!(reused.len(), 8192);
    assert_eq!(reused.capacity(), large_cap);
    assert_eq!(reused.as_ptr(), orig_ptr);

    grow_inc_out(&mut reused, 8193, 4096, large_cap).unwrap();
    assert_eq!(reused.len(), 16_384);
    assert_eq!(reused.capacity(), large_cap);
    assert_eq!(reused.as_ptr(), orig_ptr);

    reused.clear();
    grow_inc_out(&mut reused, 1, 4096, 5000).unwrap();
    assert_eq!(reused.len(), 5000);
    assert_eq!(reused.capacity(), large_cap);
    assert_eq!(reused.as_ptr(), orig_ptr);

    #[cfg(feature = "io-gzip")]
    {
        let (payload_len, cap, tight, level) = if cfg!(miri) {
            (10 * 1024, 16 * 1024, 6 * 1024, 1)
        } else {
            (48 * 1024, 64 * 1024, 24 * 1024, 6)
        };
        let payload: Vec<u8> = (0..payload_len).map(|i| (i % 251) as u8).collect();
        let mut raw_comp = Vec::new();
        compress_deflate_raw(&payload, level, &mut raw_comp).unwrap();
        let mut gz_comp = Vec::new();
        compress_bytes(OutputCodec::Gzip, Some(level), &payload, &mut gz_comp).unwrap();

        let mut out = Vec::with_capacity(cap);
        let out_ptr = out.as_ptr();
        decompress_deflate_raw(&raw_comp, &mut out, 1 << 20).unwrap();
        assert_eq!(out, payload);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        decompress_deflate_raw_portable(&raw_comp, &mut out, 1 << 20).unwrap();
        assert_eq!(out, payload);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        decompress_with(Compression::Gzip, &gz_comp, &mut out, 1 << 20).unwrap();
        assert_eq!(out, payload);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        decompress_gzip_portable(&gz_comp, &mut out, payload.len(), true).unwrap();
        assert_eq!(out, payload);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        // Enforce max_bytes < out.capacity() without exceeding max_bytes or reallocating.
        assert_eq!(
            decompress_deflate_raw(&raw_comp, &mut out, tight),
            Err(OutOfMemory)
        );
        assert!(out.len() <= tight);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        assert_eq!(
            decompress_deflate_raw_portable(&raw_comp, &mut out, tight),
            Err(OutOfMemory)
        );
        assert!(out.len() <= tight);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        assert_eq!(
            decompress_deflate_raw_portable_exact(&raw_comp, &mut out, tight),
            Err(Corrupt("DEFLATE exceeded declared size"))
        );
        assert!(out.len() <= tight);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        assert_eq!(
            decompress_with(Compression::Gzip, &gz_comp, &mut out, tight),
            Err(OutOfMemory)
        );
        assert!(out.len() <= tight);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        assert_eq!(
            decompress_gzip_portable(&gz_comp, &mut out, tight, false),
            Err(OutOfMemory)
        );
        assert!(out.len() <= tight);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        assert_eq!(
            decompress_gzip_portable(&gz_comp, &mut out, tight, true),
            Err(Corrupt("Gzip decompressed length mismatch"))
        );
        assert!(out.len() <= tight);
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        // max_bytes == 0 boundary: valid empty streams succeed and 1-byte streams fail cleanly.
        let mut empty_raw = Vec::new();
        compress_deflate_raw(b"", level, &mut empty_raw).unwrap();
        let mut one_raw = Vec::new();
        compress_deflate_raw(b"a", level, &mut one_raw).unwrap();
        let mut empty_gz = Vec::new();
        compress_bytes(OutputCodec::Gzip, Some(level), b"", &mut empty_gz).unwrap();
        let mut one_gz = Vec::new();
        compress_bytes(OutputCodec::Gzip, Some(level), b"a", &mut one_gz).unwrap();

        decompress_deflate_raw(&empty_raw, &mut out, 0).unwrap();
        assert!(out.is_empty());
        assert_eq!(
            decompress_deflate_raw(&one_raw, &mut out, 0),
            Err(OutOfMemory)
        );
        assert!(out.is_empty());

        decompress_with(Compression::Gzip, &empty_gz, &mut out, 0).unwrap();
        assert!(out.is_empty());
        assert_eq!(
            decompress_with(Compression::Gzip, &one_gz, &mut out, 0),
            Err(OutOfMemory)
        );
        assert!(out.is_empty());

        decompress_gzip(&empty_gz, 0, &mut out, 0).unwrap();
        assert!(out.is_empty());
        assert_eq!(
            decompress_gzip(&one_gz, 0, &mut out, 0),
            Err(Corrupt("Gzip decompressed length mismatch"))
        );
        assert!(out.is_empty());

        decompress_deflate_raw_portable(&empty_raw, &mut out, 0).unwrap();
        assert!(out.is_empty());
        assert_eq!(
            decompress_deflate_raw_portable(&one_raw, &mut out, 0),
            Err(OutOfMemory)
        );
        assert!(out.is_empty());

        decompress_deflate_raw_portable_exact(&empty_raw, &mut out, 0).unwrap();
        assert!(out.is_empty());
        assert_eq!(
            decompress_deflate_raw_portable_exact(&one_raw, &mut out, 0),
            Err(Corrupt("DEFLATE exceeded declared size"))
        );
        assert!(out.is_empty());

        decompress_gzip_portable(&empty_gz, &mut out, 0, false).unwrap();
        assert!(out.is_empty());
        decompress_gzip_portable(&empty_gz, &mut out, 0, true).unwrap();
        assert!(out.is_empty());
        assert_eq!(
            decompress_gzip_portable(&one_gz, &mut out, 0, false),
            Err(OutOfMemory)
        );
        assert!(out.is_empty());
        assert_eq!(
            decompress_gzip_portable(&one_gz, &mut out, 0, true),
            Err(Corrupt("Gzip decompressed length mismatch"))
        );
        assert!(out.is_empty());
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        // Empty input must clear any pre-populated `out` on both native and portable paths.
        out.extend_from_slice(b"stale");
        assert_eq!(
            decompress_with(Compression::Gzip, b"", &mut out, 1 << 20),
            Err(Corrupt("empty Gzip stream"))
        );
        assert!(out.is_empty());

        out.extend_from_slice(b"stale");
        assert_eq!(
            decompress_deflate_raw(b"", &mut out, 1 << 20),
            Err(Corrupt("empty deflate stream"))
        );
        assert!(out.is_empty());

        // Error exit paths must truncate `out` to decoded bytes (not padded capacity).
        let mut prefix_gz = Vec::new();
        compress_bytes(OutputCodec::Gzip, Some(level), &[b'p'; 100], &mut prefix_gz).unwrap();
        prefix_gz.extend_from_slice(&[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255, 0xFF, 0xFF]);
        assert!(matches!(
            decompress_with(Compression::Gzip, &prefix_gz, &mut out, 1 << 20),
            Err(Corrupt(_))
        ));
        assert_eq!(out.len(), 100);
        assert!(out.iter().all(|&b| b == b'p'));

        assert!(matches!(
            decompress_deflate_raw(&[0xFF, 0xFF], &mut out, 1 << 20),
            Err(Corrupt(_))
        ));
        assert!(out.is_empty());
    }

    #[cfg(feature = "io-zstd")]
    {
        let (zstd_len, cap, tight) = if cfg!(miri) {
            (10 * 1024, 16 * 1024, 6 * 1024)
        } else {
            (48 * 1024, 64 * 1024, 24 * 1024)
        };
        let mut zstd_rle = Vec::new();
        zstd_rle.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        zstd_rle.push(0x00); // no FCS, single_segment = 0
        zstd_rle.push(7u8 << 3); // 128 KiB window
        let hdr: u32 = ((zstd_len as u32) << 3) | (1u32 << 1) | 1; // RLE last block
        zstd_rle.extend_from_slice(&hdr.to_le_bytes()[..3]);
        zstd_rle.push(b'Z');

        let mut out = Vec::with_capacity(cap);
        let out_ptr = out.as_ptr();
        decompress_with(Compression::Zstd, &zstd_rle, &mut out, 1 << 20).unwrap();
        assert_eq!(out.len(), zstd_len);
        assert!(out.iter().all(|&b| b == b'Z'));
        assert_eq!(out.capacity(), cap);
        assert_eq!(out.as_ptr(), out_ptr);

        // ruzstd uses min_step = 4096 (8 KiB initial base) and sizes larger blocks in one
        // shot via `need = next_total`, completing within `cap` without reallocating.
        let mut out_ruzstd = Vec::with_capacity(cap);
        let ruzstd_ptr = out_ruzstd.as_ptr();
        decompress_zstd_ruzstd_incremental(&zstd_rle, &mut out_ruzstd, 1 << 20, false).unwrap();
        assert_eq!(out_ruzstd.len(), zstd_len);
        assert!(out_ruzstd.iter().all(|&b| b == b'Z'));
        assert_eq!(out_ruzstd.capacity(), cap);
        assert_eq!(out_ruzstd.as_ptr(), ruzstd_ptr);

        // Enforce max_bytes < out.capacity() without exceeding max_bytes or reallocating.
        let mut out_tight = Vec::with_capacity(cap);
        let tight_ptr = out_tight.as_ptr();
        assert_eq!(
            decompress_zstd_ruzstd_incremental(&zstd_rle, &mut out_tight, tight, false),
            Err(OutOfMemory)
        );
        assert!(out_tight.len() <= tight);
        assert_eq!(out_tight.capacity(), cap);
        assert_eq!(out_tight.as_ptr(), tight_ptr);

        // max_bytes == 0 boundary for ruzstd: valid empty frame succeeds, 1-byte frame fails.
        let mut empty_zstd = Vec::new();
        empty_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        empty_zstd.extend_from_slice(&[0x20, 0x00, 0x01, 0x00, 0x00]); // single-seg, FCS=0, empty raw last block
        let mut one_zstd = Vec::new();
        one_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        one_zstd.extend_from_slice(&[0x20, 0x01, 0x09, 0x00, 0x00, b'a']); // single-seg, FCS=1, 1-byte raw last block

        decompress_zstd_ruzstd_incremental(&empty_zstd, &mut out_ruzstd, 0, false).unwrap();
        assert!(out_ruzstd.is_empty());
        decompress_zstd_ruzstd_incremental(&empty_zstd, &mut out_ruzstd, 0, true).unwrap();
        assert!(out_ruzstd.is_empty());
        assert_eq!(
            decompress_zstd_ruzstd_incremental(&one_zstd, &mut out_ruzstd, 0, false),
            Err(OutOfMemory)
        );
        assert!(out_ruzstd.is_empty());
        assert_eq!(
            decompress_zstd_ruzstd_incremental(&one_zstd, &mut out_ruzstd, 0, true),
            Err(Corrupt("ruzstd decompressed length mismatch"))
        );
        assert!(out_ruzstd.is_empty());

        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            assert_eq!(
                decompress_zstd_c_incremental(
                    &zstd_rle,
                    &mut out_tight,
                    tight,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ),
                Err(OutOfMemory)
            );
            assert!(out_tight.len() <= tight);
            assert_eq!(out_tight.capacity(), cap);
            assert_eq!(out_tight.as_ptr(), tight_ptr);

            decompress_zstd_c_incremental(
                &empty_zstd,
                &mut out_tight,
                0,
                false,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
            )
            .unwrap();
            assert!(out_tight.is_empty());
            decompress_zstd_c_incremental(
                &empty_zstd,
                &mut out_tight,
                0,
                true,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
            )
            .unwrap();
            assert!(out_tight.is_empty());
            assert_eq!(
                decompress_zstd_c_incremental(
                    &one_zstd,
                    &mut out_tight,
                    0,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ),
                Err(OutOfMemory)
            );
            assert!(out_tight.is_empty());
            assert_eq!(
                decompress_zstd_c_incremental(
                    &one_zstd,
                    &mut out_tight,
                    0,
                    true,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ),
                Err(Corrupt("Zstd decompressed length mismatch"))
            );
            assert!(out_tight.is_empty());
            assert_eq!(out_tight.capacity(), cap);
            assert_eq!(out_tight.as_ptr(), tight_ptr);

            let mut bd = BlockDecompressor::new();
            assert_eq!(
                bd.decompress_zstd(&one_zstd, 2, &mut out_tight, 1),
                Err(OutOfMemory)
            );
            assert!(bd.zstd_ctx.is_none());

            // Invalid frame rejected by `validate_zstd_frames` before allocating ZSTD_DCtx.
            assert_eq!(
                bd.decompress_zstd(b"not zstd", 10, &mut out_tight, 1024),
                Err(Corrupt("invalid Zstd frame magic"))
            );
            assert!(bd.zstd_ctx.is_none());

            // Streaming-threshold call (`expected_len > 1 MiB`) dispatches to incremental
            // decoder without allocating the bulk `ZSTD_DCtx`.
            let stream_blocks = 9usize;
            let stream_expected = stream_blocks * (128 * 1024);
            let mut stream_rle = Vec::with_capacity(6 + stream_blocks * 4);
            stream_rle.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            stream_rle.push(0x00); // no FCS, single_segment = 0
            stream_rle.push(7u8 << 3); // 128 KiB window
            for i in 0..stream_blocks {
                let last = u32::from(i + 1 == stream_blocks);
                let bh = ((128 * 1024u32) << 3) | (1u32 << 1) | last;
                stream_rle.extend_from_slice(&bh.to_le_bytes()[..3]);
                stream_rle.push(b'S');
            }
            let mut stream_out = Vec::new();
            bd.decompress_zstd(
                &stream_rle,
                stream_expected,
                &mut stream_out,
                stream_expected,
            )
            .unwrap();
            assert_eq!(stream_out.len(), stream_expected);
            assert!(stream_out.iter().all(|&b| b == b'S'));
            assert!(bd.zstd_ctx.is_none());

            // Bulk path lazily populates and caches `zstd_ctx`.
            bd.decompress_zstd(&one_zstd, 1, &mut out_tight, 1024)
                .unwrap();
            assert_eq!(out_tight, b"a");
            assert!(bd.zstd_ctx.is_some());
        }

        // Empty and early-error Zstd stream inputs must clear pre-populated `out`.
        out.extend_from_slice(b"stale");
        assert_eq!(
            decompress_with(Compression::Zstd, b"", &mut out, 1 << 20),
            Err(Corrupt("truncated Zstd frame"))
        );
        assert!(out.is_empty());

        out.extend_from_slice(b"stale");
        assert_eq!(
            decompress_with(Compression::Zstd, b"not zstd", &mut out, 1 << 20),
            Err(Corrupt("invalid Zstd frame magic"))
        );
        assert!(out.is_empty());

        // Mid-stream corruption after a 100-byte frame truncates `out` to 100 bytes
        // (not the pre-sized growth target).
        let mut partial_zstd = Vec::new();
        partial_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
        partial_zstd.push(0x20); // single_segment = 1, 1-byte FCS
        partial_zstd.push(100);
        let bh: u32 = (100u32 << 3) | (1u32 << 1) | 1; // RLE last block
        partial_zstd.extend_from_slice(&bh.to_le_bytes()[..3]);
        partial_zstd.push(b'X');
        partial_zstd.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);

        assert_eq!(
            decompress_zstd_ruzstd_incremental(&partial_zstd, &mut out_ruzstd, 1 << 20, false),
            Err(Corrupt("ruzstd decompression failed"))
        );
        assert_eq!(out_ruzstd.len(), 100);
        assert!(out_ruzstd.iter().all(|&b| b == b'X'));

        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            assert!(matches!(
                decompress_zstd_c_incremental(
                    &partial_zstd,
                    &mut out,
                    1 << 20,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                ),
                Err(Corrupt(_))
            ));
            assert_eq!(out.len(), 100);
            assert!(out.iter().all(|&b| b == b'X'));

            // Bulk path (`decompress_zstd` -> `decompress_zstd_c_with`): corrupt frame
            // passing `validate_zstd_frames` (bad content checksum) clears `out` on error.
            let mut bad_checksum_zstd = Vec::new();
            bad_checksum_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            bad_checksum_zstd.push(0x24); // single_segment = 1, 1-byte FCS, checksum = 1
            bad_checksum_zstd.push(100);
            bad_checksum_zstd.extend_from_slice(&bh.to_le_bytes()[..3]);
            bad_checksum_zstd.push(b'X');
            bad_checksum_zstd.extend_from_slice(&[0xDE, 0xAD, 0xBE, 0xEF]);
            assert_eq!(
                decompress_zstd(&bad_checksum_zstd, 100, &mut out, 1 << 20),
                Err(Corrupt("Zstd decompression failed"))
            );
            assert!(out.is_empty());

            // Bulk path: decoded length mismatch truncates `out` to `written` (not padded
            // `expected_len`). Compressed last block with 10 raw literals and 0 sequences.
            let mut short_zstd = Vec::new();
            short_zstd.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
            short_zstd.push(0x00); // no FCS, single_segment = 0
            short_zstd.push(0x00); // 1 KiB window
            let cbh: u32 = (12u32 << 3) | (2u32 << 1) | 1; // compressed last block, 12 B
            short_zstd.extend_from_slice(&cbh.to_le_bytes()[..3]);
            short_zstd.push(10u8 << 3); // Raw_Literals_Block, 1-byte header, len = 10
            short_zstd.extend_from_slice(b"0123456789");
            short_zstd.push(0x00); // 0 sequences
            assert_eq!(
                decompress_zstd(&short_zstd, 64, &mut out, 1 << 20),
                Err(Corrupt("Zstd decompressed length mismatch"))
            );
            assert_eq!(out, b"0123456789");
        }
    }
}

#[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
#[test]
fn zstd_c_bulk_bounds_no_fcs_frame_to_expected_len_not_vec_capacity() {
    use std::io::Write;

    let payload = vec![b'Z'; 65_536];
    let mut enc = zstd::stream::write::Encoder::new(Vec::new(), 1).unwrap();
    enc.write_all(&payload).unwrap();
    let no_fcs_frame = enc.finish().unwrap();
    // Streaming encode without pledged src size emits no FCS (fcs_flag=0, single_segment=0).
    assert_eq!(no_fcs_frame[4] & 0xE0, 0);
    // Frame passes header validation for both expected_len=64 and expected_len=0.
    validate_zstd_frames(&no_fcs_frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, 64).unwrap();
    validate_zstd_frames(&no_fcs_frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0).unwrap();

    let mut out = Vec::with_capacity(128 * 1024);
    let orig_ptr = out.as_ptr();

    // Confirm the frame itself is valid and expands to 65_536 bytes.
    decompress_zstd(&no_fcs_frame, payload.len(), &mut out, payload.len()).unwrap();
    assert_eq!(out, payload);
    assert_eq!(out.capacity(), 128 * 1024);
    assert_eq!(out.as_ptr(), orig_ptr);

    // Reused buffer with spare capacity > 65_536 must NOT inflate past expected_len/max_bytes.
    for (expected_len, max_bytes) in [(64, 64), (0, 0)] {
        assert_eq!(
            decompress_zstd(&no_fcs_frame, expected_len, &mut out, max_bytes),
            Err(Corrupt("Zstd decompression failed"))
        );
        assert!(out.is_empty());
        assert_eq!(out.capacity(), 128 * 1024);
        assert_eq!(out.as_ptr(), orig_ptr);
    }
}
