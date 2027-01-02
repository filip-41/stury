use super::*;

fn read_all_lz4(frame: &[u8], chunk_sz: usize, cap: Option<u64>) -> Result<Vec<u8>, IoError> {
    let mut r = Lz4FrameReader::new(frame);
    if let Some(c) = cap {
        r = r.with_max_output_bytes(c);
    }
    let (mut out, mut buf) = (Vec::new(), alloc::vec![0u8; chunk_sz]);
    loop {
        let n = r.read(&mut buf)?;
        if n == 0 {
            return Ok(out);
        }
        out.extend_from_slice(&buf[..n]);
    }
}

fn make_lz4_rle_block(len: usize) -> Vec<u8> {
    assert!(len >= 20);
    let mut b = alloc::vec![0x1F, b'a', 1, 0];
    let mut extra = len - 20;
    while extra >= 255 {
        b.push(255);
        extra -= 255;
    }
    b.push(extra as u8);
    b
}

fn make_lz4_test_frame(bd: u8, content_size: Option<u64>, uncomp: bool, block: &[u8]) -> Vec<u8> {
    let mut f = Vec::from(LZ4_FRAME_MAGIC.to_le_bytes());
    let mut hdr = alloc::vec![if content_size.is_some() { 0x68 } else { 0x60 }, bd];
    if let Some(cs) = content_size {
        hdr.extend_from_slice(&cs.to_le_bytes());
    }
    f.extend_from_slice(&hdr);
    f.push((xxh32(&hdr, 0) >> 8) as u8);
    let sz = (block.len() as u32) | if uncomp { 0x8000_0000 } else { 0 };
    f.extend_from_slice(&sz.to_le_bytes());
    f.extend_from_slice(block);
    f.extend_from_slice(&0u32.to_le_bytes());
    f
}

#[test]
fn snappy_literals_and_overlapping_copies() {
    let encoded: Vec<u8> = [20, 8, b'a', b'b', b'c', 21, 3, 30, 1, 0].into();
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
    let encoded: Vec<u8> = [
        0x44, b'a', b'b', b'c', b'd', 4, 0, 0x1F, b'Z', 1, 0, 0, 0x20, b'!', b'!',
    ]
    .into();
    let mut out = Vec::new();
    decompress_lz4_raw(&encoded, 34, &mut out, 1024).unwrap();
    let mut expected = b"abcdabcdabcd".to_vec();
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
    let prefix = make_lz4_rle_block(EXPECTED - 100);
    assert_eq!(prefix.len(), 518);

    let mut lit_overshoot = prefix.clone();
    lit_overshoot.extend_from_slice(&[0xF0, 0xFF, 0x00]);
    lit_overshoot.resize(lit_overshoot.len() + 270, b'b');

    let mut match_overshoot = prefix;
    match_overshoot.extend_from_slice(&[0x1F, b'b', 1, 0, 0xFF, 0x00]);

    for inp in [&lit_overshoot, &match_overshoot] {
        assert!(inp.len() < 8 * 1024 && EXPECTED <= inp.len() * 255 && EXPECTED > inp.len() * 16);
        let mut out = Vec::new();
        assert_eq!(
            decompress_lz4_raw(inp, EXPECTED, &mut out, EXPECTED),
            Err(CompressError::Corrupt(ERR_LZ4_LEN_EXCEEDS))
        );
        assert_eq!(out.capacity(), 0);
    }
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
    assert!(decompress_zstd(b"not zstd", 10, &mut out, 1024, None).is_err());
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
    let frame = make_zstd_frame(0x00, Some(16u8 << 3), &[], &[(0, 5, true, b"hello")], &[]);
    let mut out = Vec::new();
    assert_eq!(
        decompress_zstd(&frame, 5, &mut out, 1024, None),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );
    #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
    {
        decompress_zstd(&frame, 5, &mut out, 1024, Some(26)).unwrap();
        assert_eq!(&out, b"hello");
    }
    let small_frame = make_zstd_frame(0x00, Some(0), &[], &[(0, 5, true, b"hello")], &[]);
    decompress_zstd(&small_frame, 5, &mut out, 1024, None).unwrap();
    assert_eq!(&out, b"hello");

    let mut multi_frame = small_frame;
    multi_frame.extend_from_slice(&frame);
    assert_eq!(
        decompress_zstd(&multi_frame, 10, &mut out, 1024, None),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_out_of_range_window_log_max_rejected_and_clears_out() {
    let frame = make_zstd_frame(0x20, None, &[5], &[(0, 5, true, b"hello")], &[]);
    let mut out = Vec::new();
    for bad_log in [9u32, 32] {
        assert_eq!(
            validate_zstd_frames(&frame, bad_log, 5),
            Err(CompressError::Corrupt("Zstd window_log_max rejected"))
        );
        out.clear();
        out.extend_from_slice(b"stale-output-bytes");
        assert_eq!(
            decompress_zstd(&frame, 5, &mut out, 1024, Some(bad_log)),
            Err(CompressError::Corrupt("Zstd window_log_max rejected"))
        );
        assert!(out.is_empty());
    }
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_single_segment_window_exceeding_32_mib_is_rejected() {
    let mut out = Vec::new();
    let frame_4b = make_zstd_frame(
        0xA0,
        None,
        &(64u32 * 1024 * 1024).to_le_bytes(),
        &[(0, 5, true, b"hello")],
        &[],
    );
    let frame_8b = make_zstd_frame(
        0xE0,
        None,
        &(64u64 * 1024 * 1024).to_le_bytes(),
        &[(0, 5, true, b"hello")],
        &[],
    );
    for frame in [&frame_4b, &frame_8b] {
        assert_eq!(
            decompress_zstd(frame, 5, &mut out, 1024, None),
            Err(CompressError::Corrupt("Zstd window size exceeds limit"))
        );
    }

    let frame_2b = make_zstd_frame(
        0x60,
        None,
        &769u16.to_le_bytes(),
        &[(0, 5, true, b"hello")],
        &[],
    );
    assert_eq!(
        decompress_zstd(&frame_2b, 5, &mut out, 2048, Some(10)),
        Err(CompressError::Corrupt("Zstd window size exceeds limit"))
    );

    let valid_ss = make_zstd_frame(0x20, None, &[5], &[(0, 5, true, b"hello")], &[]);
    decompress_zstd(&valid_ss, 5, &mut out, 1024, None).unwrap();
    assert_eq!(&out, b"hello");

    let small_win_bad_blk = make_zstd_frame(0x20, None, &[16], &[(0, 17, true, &[0u8; 17])], &[]);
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
fn make_zstd_frame(
    fhd: u8,
    wd: Option<u8>,
    fcs: &[u8],
    blocks: &[(u8, u32, bool, &[u8])],
    trailer: &[u8],
) -> Vec<u8> {
    let mut frame = Vec::new();
    frame.extend_from_slice(&0xFD2F_B528u32.to_le_bytes());
    frame.push(fhd);
    if let Some(w) = wd {
        frame.push(w);
    }
    frame.extend_from_slice(fcs);
    for &(bt, bsz, last, data) in blocks {
        let hdr: u32 = (bsz << 3) | (u32::from(bt) << 1) | u32::from(last);
        frame.extend_from_slice(&hdr.to_le_bytes()[..3]);
        frame.extend_from_slice(data);
    }
    frame.extend_from_slice(trailer);
    frame
}

#[cfg(feature = "io-zstd")]
fn make_skippable_frame(magic: u32, claimed_len: u32, payload: &[u8]) -> Vec<u8> {
    let mut f = Vec::with_capacity(8 + payload.len());
    f.extend_from_slice(&magic.to_le_bytes());
    f.extend_from_slice(&claimed_len.to_le_bytes());
    f.extend_from_slice(payload);
    f
}

#[cfg(feature = "io-zstd")]
fn assert_all_zstd_backends_err(
    stream: &[u8],
    validate_err: CompressError,
    ruzstd_err: CompressError,
    exact_modes: &[bool],
) {
    assert_eq!(
        validate_zstd_frames(stream, DEFAULT_ZSTD_WINDOW_LOG_MAX, 0),
        Err(validate_err)
    );
    let mut out = Vec::new();
    assert_eq!(
        decompress_with(Compression::Zstd, stream, &mut out, 1024),
        Err(validate_err)
    );
    assert_eq!(
        decompress_zstd(stream, 0, &mut out, 1024, None),
        Err(validate_err)
    );
    for &exact_len in exact_modes {
        let limit = if exact_len { 0 } else { 1024 };
        out = alloc::vec![0xAA; 8];
        assert_eq!(
            decompress_zstd_ruzstd_incremental(stream, &mut out, limit, exact_len),
            Err(ruzstd_err)
        );
        if stream.is_empty() {
            assert!(out.is_empty());
        }
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            out = alloc::vec![0xAA; 8];
            let res = decompress_zstd_c_incremental(
                stream,
                &mut out,
                limit,
                exact_len,
                DEFAULT_ZSTD_WINDOW_LOG_MAX,
            );
            if stream.is_empty() {
                assert_eq!(res, Err(validate_err));
                assert!(out.is_empty());
            } else {
                assert!(matches!(res, Err(CompressError::Corrupt(_))));
            }
        }
    }
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_per_frame_fcs_mismatch_returns_corrupt_before_max_bytes() {
    const MISMATCH: CompressError = CompressError::Corrupt("Zstd decompressed length mismatch");
    let mut out = Vec::new();

    // Over/under/mixed/over-blk-max/u64::MAX/ss>128k FCS mismatches must all report Corrupt.
    let fcs5_rle100 = make_zstd_frame(
        0x80,
        Some(0),
        &5u32.to_le_bytes(),
        &[(1, 100, true, b"A")],
        &[],
    );
    let fcs100_rle5 = make_zstd_frame(
        0x80,
        Some(0),
        &100u32.to_le_bytes(),
        &[(1, 5, true, b"A")],
        &[],
    );
    let mixed = make_zstd_frame(
        0x80,
        Some(0),
        &5u32.to_le_bytes(),
        &[(2, 1, false, &[0]), (1, 100, true, b"A")],
        &[],
    );
    let over_blk_max = make_zstd_frame(
        0x80,
        Some(0),
        &2000u32.to_le_bytes(),
        &[(2, 1, true, &[0])],
        &[],
    );
    let max_fcs = make_zstd_frame(
        0xC0,
        Some(0),
        &u64::MAX.to_le_bytes(),
        &[(2, 1, true, &[0])],
        &[],
    );
    let ss_over_128k = make_zstd_frame(
        0xA0,
        None,
        &200_000u32.to_le_bytes(),
        &[(2, 1, true, &[0])],
        &[],
    );

    for (frame, cap, check_decomp) in [
        (&fcs5_rle100, 50, true),
        (&fcs100_rle5, 50, false),
        (&mixed, 50, false),
        (&over_blk_max, 1500, true),
        (&max_fcs, 1500, false),
        (&max_fcs, usize::MAX, false),
        (&ss_over_128k, 150_000, false),
    ] {
        assert_eq!(
            validate_zstd_frames_inner(frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, ZstdOutBound::Max(cap)),
            Err(MISMATCH)
        );
        if check_decomp {
            assert!(matches!(
                decompress_with(Compression::Zstd, frame, &mut out, cap),
                Err(CompressError::Corrupt(_))
            ));
        }
    }

    // Empty single-segment frame (fcs = 0, single 0-byte raw last block) validates with exact 0 bounds.
    let empty_frame = make_zstd_frame(0x20, None, &[0], &[(0, 0, true, &[])], &[]);
    for (bound, expected) in [
        (ZstdOutBound::Exact(0), Ok(())),
        (ZstdOutBound::Max(0), Ok(())),
        (ZstdOutBound::Exact(1), Err(MISMATCH)),
    ] {
        assert_eq!(
            validate_zstd_frames_inner(&empty_frame, DEFAULT_ZSTD_WINDOW_LOG_MAX, bound),
            expected
        );
    }

    // Mixed multi-frame: Frame 1 (FCS = 100 + compressed block) + Frame 2 (no FCS + 100-byte RLE).
    // Exact interval is [200, 200], so max_bytes = 150 -> OutOfMemory and expected_len = 150 -> Corrupt.
    let mut multi = make_zstd_frame(
        0x80,
        Some(0),
        &100u32.to_le_bytes(),
        &[(2, 1, true, &[0])],
        &[],
    );
    multi.extend_from_slice(&make_zstd_frame(
        0x00,
        Some(0),
        &[],
        &[(1, 100, true, b"A")],
        &[],
    ));

    assert_eq!(
        decompress_with(Compression::Zstd, &multi, &mut out, 150),
        Err(CompressError::OutOfMemory)
    );
    for (bound, expected) in [
        (ZstdOutBound::Max(150), Err(CompressError::OutOfMemory)),
        (ZstdOutBound::Exact(150), Err(MISMATCH)),
        (ZstdOutBound::Exact(250), Err(MISMATCH)),
        (ZstdOutBound::Exact(200), Ok(())),
    ] {
        assert_eq!(
            validate_zstd_frames_inner(&multi, DEFAULT_ZSTD_WINDOW_LOG_MAX, bound),
            expected
        );
    }
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_skippable_only_and_empty_streams() {
    let skippable = make_skippable_frame(0x184D_2A50, 4, b"SKIP");
    let skippable_empty = make_skippable_frame(0x184D_2A5F, 0, b"");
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
        let check_empty = |f: fn(&[u8], &mut Vec<u8>) -> Result<(), CompressError>| {
            let mut out = alloc::vec![0xAA; 8];
            f(stream, &mut out).unwrap();
            assert!(out.is_empty());
        };
        check_empty(|s, o| decompress_with(Compression::Zstd, s, o, 1024));
        check_empty(|s, o| decompress_with(Compression::Zstd, s, o, 0));
        check_empty(|s, o| decompress_zstd(s, 0, o, 1024, None));
        check_empty(|s, o| decompress_zstd_ruzstd_incremental(s, o, 1024, false));
        check_empty(|s, o| decompress_zstd_ruzstd_incremental(s, o, 0, true));
        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            check_empty(|s, o| {
                decompress_zstd_c_incremental(s, o, 1024, false, DEFAULT_ZSTD_WINDOW_LOG_MAX)
            });
            check_empty(|s, o| {
                decompress_zstd_c_incremental(s, o, 0, true, DEFAULT_ZSTD_WINDOW_LOG_MAX)
            });
        }
        assert_eq!(
            decompress_zstd(stream, 1, &mut Vec::new(), 1024, None),
            Err(CompressError::Corrupt("Zstd decompressed length mismatch"))
        );
    }

    // Empty input, truncated skippable frame, and skippable + trailing garbage.
    assert_all_zstd_backends_err(
        b"",
        CompressError::Corrupt("truncated Zstd frame"),
        CompressError::Corrupt("truncated Zstd frame"),
        &[false, true],
    );
    let trunc_skip = make_skippable_frame(0x184D_2A50, 4, b"SK");
    assert_all_zstd_backends_err(
        &trunc_skip,
        CompressError::Corrupt("truncated Zstd skippable frame"),
        CompressError::Corrupt("ruzstd skip frame failed"),
        &[false],
    );
    for (trailer, expected_validate_err) in [
        (
            &[0xDE, 0xAD, 0xBE, 0xEF][..],
            CompressError::Corrupt("invalid Zstd frame magic"),
        ),
        (
            &[0xDE, 0xAD][..],
            CompressError::Corrupt("truncated Zstd frame"),
        ),
    ] {
        let mut bad_stream = skippable.clone();
        bad_stream.extend_from_slice(trailer);
        assert_all_zstd_backends_err(
            &bad_stream,
            expected_validate_err,
            CompressError::Corrupt("ruzstd decompression failed"),
            &[false],
        );
    }
}

#[cfg(feature = "io-zstd")]
#[test]
fn zstd_corrupt_high_expansion_streams_without_eager_allocation() {
    let fake_blocks: usize = if cfg!(miri) { 12 } else { 2048 };
    let claimed: usize = fake_blocks * (128 << 10);
    let corrupt_blocks: Vec<_> = (0..fake_blocks)
        .map(|i| (2u8, 1u32, i + 1 == fake_blocks, [0xFFu8].as_slice()))
        .collect();
    for with_fcs in [false, true] {
        let fcs = (claimed as u64).to_le_bytes();
        let corrupt = make_zstd_frame(
            if with_fcs { 0xC0 } else { 0x00 },
            Some(7u8 << 3),
            if with_fcs { &fcs } else { &[] },
            &corrupt_blocks,
            &[],
        );
        type ZstdCheck = fn(&[u8], usize, &mut Vec<u8>) -> Result<(), CompressError>;
        for check in [
            (|c, n, o| decompress_zstd(c, n, o, n, None)) as ZstdCheck,
            |c, n, o| decompress_zstd_ruzstd_incremental(c, o, n, true),
        ] {
            let mut out = Vec::new();
            assert!(matches!(
                check(&corrupt, claimed, &mut out),
                Err(CompressError::Corrupt(_))
            ));
            assert!(
                out.capacity() <= 128 * 1024,
                "corrupt Zstd frame eagerly allocated {} bytes",
                out.capacity()
            );
        }
    }

    let (blk_sz, n_a, n_b): (usize, usize, usize) = if cfg!(miri) {
        (8 << 10, 2, 1)
    } else {
        (128 << 10, 8, 4)
    };
    let mut valid = Vec::new();
    for (byte, blocks) in [(b"A".as_slice(), n_a), (b"B".as_slice(), n_b)] {
        let specs: Vec<_> = (0..blocks)
            .map(|i| (1u8, blk_sz as u32, i + 1 == blocks, byte))
            .collect();
        valid.extend_from_slice(&make_zstd_frame(0x00, Some(7u8 << 3), &[], &specs, &[]));
    }
    let expected_len = (n_a + n_b) * blk_sz;
    let mut out_native = Vec::new();
    decompress_zstd(&valid, expected_len, &mut out_native, expected_len, None).unwrap();
    assert_eq!(out_native.len(), expected_len);
    assert!(out_native[..n_a * blk_sz].iter().all(|&b| b == b'A'));
    assert!(out_native[n_a * blk_sz..].iter().all(|&b| b == b'B'));

    let mut out_rust = Vec::new();
    decompress_zstd_ruzstd_incremental(&valid, &mut out_rust, expected_len, true).unwrap();
    assert_eq!(out_rust, out_native);

    let mut small_multi = make_skippable_frame(0x184D_2A50, 4, b"SKIP");
    for msg in [&b"hello "[..], &b"zstd!"[..]] {
        small_multi.extend_from_slice(&make_zstd_frame(
            0x20,
            None,
            &[msg.len() as u8],
            &[(0, msg.len() as u32, true, msg)],
            &[],
        ));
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

fn codec_is_enabled(codec: Compression) -> bool {
    match codec {
        Compression::Gzip => cfg!(feature = "io-gzip"),
        Compression::Zstd => cfg!(all(
            feature = "io-zstd-c",
            not(target_family = "wasm"),
            not(miri)
        )),
        Compression::None | Compression::Lz4 => true,
        Compression::Bzip2 | Compression::Xz => false,
    }
}

#[cfg(feature = "std")]
fn write_chunked<W>(
    w: &mut W,
    data: &[u8],
    steps: &[usize],
    flush_every: usize,
    mut write_fn: impl FnMut(&mut W, &[u8]),
    mut flush_fn: impl FnMut(&mut W),
) {
    let (mut pos, mut idx) = (0usize, 0usize);
    while pos < data.len() {
        let take = steps[idx % steps.len()].min(data.len() - pos);
        write_fn(w, &data[pos..pos + take]);
        pos += take;
        idx += 1;
        if idx.is_multiple_of(flush_every) {
            flush_fn(w);
        }
    }
}

#[test]
fn compress_block_roundtrips_all_enabled_codecs() {
    let big = make_multiblock_payload(if cfg!(miri) { 2048 } else { 80 * 1024 });
    let samples: &[&[u8]] = &[
        b"",
        b"a",
        b"hello world",
        b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        b"abcabcabcabcabcabcxyz1234567890abcabcabcabc",
        &big,
    ];

    let (mut comp, mut decomp) = (Vec::new(), Vec::new());
    for &(codec, gate) in &[
        (Codec::Uncompressed, Compression::None),
        (Codec::Snappy, Compression::None),
        (Codec::Lz4Raw, Compression::None),
        (Codec::Gzip, Compression::Gzip),
        (Codec::Zstd, Compression::Zstd),
    ] {
        for &sample in samples {
            let res = compress_block(codec, sample, &mut comp);
            if !codec_is_enabled(gate) {
                assert!(matches!(res, Err(CompressError::Unsupported(_))));
                continue;
            }
            res.unwrap();
            if sample.len() > 1024 && codec != Codec::Uncompressed {
                assert!(comp.len() < sample.len(), "{codec:?} failed to shrink");
            }
            decompress_block(codec, &comp, sample.len(), &mut decomp, 1 << 20).unwrap();
            assert_eq!(decomp.as_slice(), sample, "{codec:?} len={}", sample.len());
        }
    }
}

#[test]
fn lz4_frame_dependent_blocks_checksums_and_streaming_reader() {
    let payload = make_multiblock_payload(if cfg!(miri) { 800 } else { 200 * 1024 });
    let mut frame = Vec::new();
    append_lz4_frame(&payload, &mut frame).unwrap();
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

    let streamed = read_all_lz4(&multi, 7, None).unwrap();
    assert_eq!(streamed.len(), payload.len() * 2);
    assert_eq!(&streamed[..payload.len()], payload.as_slice());
    assert_eq!(&streamed[payload.len()..], payload.as_slice());

    // Dependent multi-block frame with block checksum + content size + content checksum.
    let mut dep = Vec::from(LZ4_FRAME_MAGIC.to_le_bytes());
    let mut hdr = [0u8; 10];
    (hdr[0], hdr[1]) = (0x5C, 0x40);
    hdr[2..10].copy_from_slice(&16u64.to_le_bytes());
    dep.extend_from_slice(&hdr);
    dep.push((xxh32(&hdr, 0) >> 8) as u8);
    let (b1, b2) = (b"abcdefgh", [0x04u8, 8, 0]);
    for (sz, data) in [(8u32 | 0x8000_0000, b1.as_slice()), (3, b2.as_slice())] {
        dep.extend_from_slice(&sz.to_le_bytes());
        dep.extend_from_slice(data);
        dep.extend_from_slice(&xxh32(data, 0).to_le_bytes());
    }
    dep.extend_from_slice(&0u32.to_le_bytes());
    dep.extend_from_slice(&xxh32(b"abcdefghabcdefgh", 0).to_le_bytes());

    let mut dep_out = Vec::new();
    decompress_lz4_frame(&dep, Some(16), &mut dep_out, 64).unwrap();
    assert_eq!(&dep_out, b"abcdefghabcdefgh");
    assert_eq!(read_all_lz4(&dep, 32, None).unwrap(), b"abcdefghabcdefgh");

    let mut bad_cchk = dep.clone();
    *bad_cchk.last_mut().unwrap() ^= 0xFF;
    assert!(decompress_lz4_frame(&bad_cchk, Some(16), &mut dep_out, 64).is_err());

    let mut sink = [0u8; 32];
    let mut capped = Lz4FrameReader::new(dep.as_slice()).with_max_output_bytes(8);
    assert_eq!(capped.read(&mut sink), Err(IoError::OutOfMemory));
    assert_eq!(capped.read(&mut sink), Err(IoError::OutOfMemory));
    assert_eq!(capped.read(&mut []), Err(IoError::OutOfMemory));

    let big_uncomp = make_lz4_test_frame(0x40, None, true, &alloc::vec![0u8; 65_536]);
    let mut capped_u = Lz4FrameReader::new(big_uncomp.as_slice()).with_max_output_bytes(64);
    assert_eq!(capped_u.read(&mut sink), Err(IoError::OutOfMemory));
    assert_eq!(capped_u.out_buf.capacity(), 0);
    assert_eq!(capped_u.read(&mut sink), Err(IoError::OutOfMemory));
    assert_eq!(capped_u.read(&mut []), Err(IoError::OutOfMemory));

    let mut sticky = Lz4FrameReader::new(bad_cchk.as_slice());
    loop {
        match sticky.read(&mut sink) {
            Ok(0) => panic!("expected corrupt checksum"),
            Ok(_) => continue,
            Err(e) => {
                assert_eq!(e, IoError::Corrupt);
                assert_eq!(sticky.read(&mut sink), Err(IoError::Corrupt));
                assert_eq!(sticky.read(&mut []), Err(IoError::Corrupt));
                break;
            }
        }
    }
}

#[test]
fn compression_parse_and_extension() {
    use alloc::string::ToString;
    for &(name, expected) in &[
        ("none", Compression::None),
        ("RAW", Compression::None),
        ("uncompressed", Compression::None),
        ("identity", Compression::None),
        ("gzip", Compression::Gzip),
        ("GZ", Compression::Gzip),
        (" zstd ", Compression::Zstd),
        ("zst", Compression::Zstd),
        ("lz4", Compression::Lz4),
        ("lz4-frame", Compression::Lz4),
        ("LZ4_FRAME", Compression::Lz4),
        ("bzip2", Compression::Bzip2),
        ("bz2", Compression::Bzip2),
        ("xz", Compression::Xz),
    ] {
        assert_eq!(Compression::parse(name), Some(expected), "name={name:?}");
        assert_eq!(
            Compression::parse(expected.canonical_name()),
            Some(expected)
        );
        assert_eq!(expected.to_string(), expected.canonical_name());
    }
    assert_eq!(
        (Compression::parse(""), Compression::parse("brotli")),
        (None, None)
    );
    for (ext, want) in [
        (".gz", Some(Compression::Gzip)),
        (" .gz ", Some(Compression::Gzip)),
        ("zst", Some(Compression::Zstd)),
        (".LZ4", Some(Compression::Lz4)),
        (".bz2", Some(Compression::Bzip2)),
        ("xz", Some(Compression::Xz)),
        ("json", None),
    ] {
        assert_eq!(Compression::from_extension(ext), want);
    }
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
fn compress_bytes_and_decompress_with_roundtrip_all_codecs() {
    let big = make_multiblock_payload(if cfg!(miri) { 4096 } else { 256 * 1024 });
    let payloads: &[&[u8]] = &[b"", b"a", b"hello compressed world!", &big];
    let configs: &[(Compression, &[Option<i32>])] = &[
        (Compression::None, &[None]),
        (Compression::Lz4, &[None, Some(1)]),
        (
            Compression::Gzip,
            &[None, Some(0), Some(1), Some(6), Some(9)],
        ),
        (Compression::Zstd, &[None, Some(1), Some(3), Some(9)]),
        (Compression::Bzip2, &[None]),
        (Compression::Xz, &[None]),
    ];

    let (mut comp, mut decomp) = (Vec::new(), Vec::new());
    for &(codec, levels) in configs {
        for &level in levels {
            for &sample in payloads {
                let res = compress_bytes(codec, level, sample, &mut comp);
                if !codec_is_enabled(codec) {
                    assert!(matches!(res, Err(CompressError::Unsupported(_))));
                    continue;
                }
                res.unwrap();
                match codec {
                    Compression::Gzip => {
                        assert!(comp.len() >= 18 && comp[..2] == [0x1F, 0x8B]);
                        #[cfg(feature = "io-gzip")]
                        {
                            let mut portable = Vec::new();
                            decompress_gzip_portable(&comp, &mut portable, sample.len(), true)
                                .unwrap();
                            assert_eq!(portable.as_slice(), sample);
                        }
                    }
                    Compression::Lz4 => {
                        assert!(
                            comp.len() >= 15
                                && u32::from_le_bytes(comp[..4].try_into().unwrap())
                                    == LZ4_FRAME_MAGIC
                        );
                    }
                    Compression::Zstd => {
                        assert!(
                            comp.len() >= 9
                                && u32::from_le_bytes(comp[..4].try_into().unwrap()) == 0xFD2F_B528
                        );
                    }
                    Compression::None | Compression::Bzip2 | Compression::Xz => {}
                }
                decompress_with(codec, &comp, &mut decomp, 1 << 20).unwrap();
                assert_eq!(decomp.as_slice(), sample, "codec={codec:?} level={level:?}");
                if sample.len() > 16 {
                    assert_eq!(
                        decompress_with(codec, &comp, &mut decomp, sample.len() - 1),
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
    let configs: &[(Compression, Option<i32>)] = &[
        (Compression::None, None),
        (Compression::Lz4, None),
        (Compression::Gzip, None),
        (Compression::Gzip, Some(1)),
        (Compression::Gzip, Some(9)),
        (Compression::Zstd, None),
        (Compression::Zstd, Some(1)),
        (Compression::Zstd, Some(7)),
        (Compression::Bzip2, None),
        (Compression::Xz, None),
    ];

    let mut decomp = Vec::new();
    for &(codec, level) in configs {
        for &sample in payloads {
            let res = CompressWriter::new(Vec::<u8>::new(), codec, level);
            if !codec_is_enabled(codec) {
                assert!(res.is_err());
                continue;
            }
            let mut writer = res.unwrap();
            assert_eq!(writer.codec(), codec);
            write_chunked(
                &mut writer,
                sample,
                &[13, 777, 16_384, 70_000],
                3,
                |w, c| w.write_all(c).unwrap(),
                |w| w.flush().unwrap(),
            );
            let compressed = writer.finish().unwrap();
            if sample.len() >= 64 * 1024 && codec != Compression::None {
                assert!(
                    compressed.len() < sample.len(),
                    "{codec:?} failed to shrink"
                );
            }
            decompress_with(codec, &compressed, &mut decomp, 1 << 20).unwrap();
            assert_eq!(decomp.as_slice(), sample, "codec={codec:?} level={level:?}");
            #[cfg(feature = "io-gzip")]
            if codec == Compression::Gzip {
                let mut portable = Vec::new();
                decompress_gzip_portable(&compressed, &mut portable, sample.len(), true).unwrap();
                assert_eq!(portable.as_slice(), sample);
            }
            if codec == Compression::Lz4 {
                assert_eq!(read_all_lz4(&compressed, 7, None).unwrap(), sample);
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
    impl FailWriter {
        const fn new(remaining: usize, fail_flush: bool) -> Self {
            Self {
                remaining,
                fail_flush,
            }
        }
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
    let mut out = Vec::new();
    let samples: &[&[u8]] = &[b"", b"hello portable gzip!", &big];
    for &level in &[0, 1, 6, 9] {
        for &sample in samples {
            let mut w = writer::GzipStreamWriter::new_portable(Vec::<u8>::new(), level);
            assert_eq!(w.write_bytes(&[]).unwrap(), 0);
            write_chunked(
                &mut w,
                sample,
                &[7, 257, 17_000],
                2,
                |w, c| assert_eq!(w.write_bytes(c).unwrap(), c.len()),
                |w| w.flush().unwrap(),
            );
            let gz = w.finish().unwrap();
            decompress_with(Compression::Gzip, &gz, &mut out, 1 << 20).unwrap();
            assert_eq!(out.as_slice(), sample);
            decompress_gzip_portable(&gz, &mut out, sample.len(), true).unwrap();
            assert_eq!(out.as_slice(), sample);
        }
    }

    let mut hdr_fail = writer::GzipStreamWriter::new_portable(FailWriter::new(0, false), 6);
    assert_eq!(
        hdr_fail.write_bytes(b"hello").unwrap_err().kind(),
        ErrorKind::BrokenPipe
    );

    let mut flush_fail =
        writer::GzipStreamWriter::new_portable(FailWriter::new(usize::MAX, true), 6);
    flush_fail.write_bytes(b"hello").unwrap();
    assert_eq!(
        flush_fail.flush().unwrap_err().kind(),
        ErrorKind::BrokenPipe
    );

    let mut ref_w = writer::GzipStreamWriter::new_portable(Vec::<u8>::new(), 6);
    ref_w.write_bytes(b"hello").unwrap();
    let full_len = ref_w.finish().unwrap().len();
    assert!(full_len > 18);
    let mut trailer_fail =
        writer::GzipStreamWriter::new_portable(FailWriter::new(full_len - 4, false), 6);
    trailer_fail.write_bytes(b"hello").unwrap();
    assert_eq!(
        trailer_fail.finish().unwrap_err().kind(),
        ErrorKind::BrokenPipe
    );
}

#[cfg(feature = "std")]
#[test]
fn compress_writer_drop_finalizes_trailer() {
    use std::io::Write;
    let payload = b"drop-finalized streaming frame payload";
    let mut out = Vec::new();
    for (codec, level) in [
        (Compression::Lz4, None),
        (Compression::Gzip, Some(6)),
        (Compression::Zstd, Some(3)),
    ] {
        if !codec_is_enabled(codec) {
            continue;
        }
        let mut sink = Vec::new();
        {
            let mut w = CompressWriter::new(&mut sink, codec, level).unwrap();
            w.write_all(payload).unwrap();
        }
        decompress_with(codec, &sink, &mut out, 1024).unwrap();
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
    let mut w = CompressWriter::new(Vec::new(), Compression::Gzip, Some(6)).unwrap();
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

    let mut lz4 = Vec::new();
    compress_bytes(Compression::Lz4, None, b"lz4 auto", &mut lz4).unwrap();
    assert_eq!(detect_compression(&lz4), Compression::Lz4);
    let mut out = Vec::new();
    let auto_cases: &[(&[u8], Compression, &[u8])] = &[
        (bz2_hello, Compression::Bzip2, b"hello, bzip2 world!\n"),
        (xz_hello, Compression::Xz, b"hello, xz world!\n"),
        (&lz4, Compression::Lz4, b"lz4 auto"),
        (b"plain", Compression::None, b"plain"),
    ];
    for &(input, kind, want) in auto_cases {
        assert_eq!(decompress_auto(input, &mut out, 1024).unwrap(), kind);
        assert_eq!(out, want);
    }
}

#[cfg(feature = "io-gzip")]
#[test]
fn deflate_raw_portable_roundtrip_window_limits_and_trailing_bytes() {
    let payload = b"raw rfc 1951 deflate payload repeated repeated repeated!";
    let long = alloc::vec![b'a'; 16_384];
    let (mut comp, mut out) = (Vec::new(), Vec::new());
    type DecompFn = fn(&[u8], &mut Vec<u8>, usize) -> Result<(), CompressError>;
    let fns: [DecompFn; 2] = [decompress_deflate_raw, decompress_deflate_raw_portable];

    for &(src, cap) in &[(payload.as_slice(), 1024usize), (long.as_slice(), 32_768)] {
        compress_deflate_raw(src, 6, &mut comp).unwrap();
        for f in fns {
            f(&comp, &mut out, cap).unwrap();
            assert_eq!(out, src);
        }
        assert_eq!(
            decompress_deflate_raw_portable(&comp, &mut out, src.len() - 1),
            Err(OutOfMemory)
        );
        assert!(out.len() < src.len());
    }

    compress_deflate_raw(payload, 6, &mut comp).unwrap();
    decompress_deflate_raw_portable_exact(&comp, &mut out, payload.len()).unwrap();
    assert_eq!(out, payload);

    let trunc = comp[..comp.len().saturating_sub(2)].to_vec();
    let mut trail = comp.clone();
    trail.push(0xAA);
    for (bad, cap) in [
        (trunc.as_slice(), payload.len()),
        (b"".as_slice(), 1024),
        (trail.as_slice(), 1024),
    ] {
        for f in fns {
            assert!(matches!(f(bad, &mut out, cap), Err(Corrupt(_))));
            assert!(out.len() <= cap);
        }
    }
}

#[test]
fn lz4_frame_streaming_block_max_and_content_size_boundaries() {
    let read_cap = |frame: &[u8], cap: u64| read_all_lz4(frame, 4096, Some(cap));
    let bms = 65_536usize;
    let (blk_eq, blk_over, blk_20) = (
        make_lz4_rle_block(bms),
        make_lz4_rle_block(bms + 1),
        make_lz4_rle_block(20),
    );
    for (frame, cap, exp) in [
        (
            make_lz4_test_frame(0x40, None, false, &blk_eq),
            (bms - 1) as u64,
            IoError::OutOfMemory,
        ),
        (
            make_lz4_test_frame(0x40, None, false, &blk_over),
            (bms - 1) as u64,
            IoError::Corrupt,
        ),
        (
            make_lz4_test_frame(0x40, None, false, &blk_eq),
            (bms - 2) as u64,
            IoError::OutOfMemory,
        ),
        (
            make_lz4_test_frame(0x70, Some(16), false, &blk_20),
            1024,
            IoError::Corrupt,
        ),
        (
            make_lz4_test_frame(0x70, Some(16), false, &blk_20),
            16,
            IoError::Corrupt,
        ),
        (
            make_lz4_test_frame(0x70, Some(16), true, &[b'a'; 20]),
            18,
            IoError::Corrupt,
        ),
        (
            make_lz4_test_frame(0x70, Some(32), false, &make_lz4_rle_block(32)),
            31,
            IoError::OutOfMemory,
        ),
    ] {
        assert_eq!(read_cap(&frame, cap), Err(exp));
    }

    let mut trunc_multi_ff_lits = alloc::vec![0xF0, 0xFF, 0xFF, 0x00];
    trunc_multi_ff_lits.resize(4 + 270, b'a');
    let mut unterminated_ff_lits = alloc::vec![0xF0, 0xFF];
    unterminated_ff_lits.resize(2 + 271, 0xFF);
    for block in [
        &[0xE0][..],
        &[0xF0, 0x00],
        &[0xF0, 0xFF],
        &[0x1F, b'a', 0x01, 0x00, 0xFF],
        &[0x1F, b'a', 0x01, 0x00, 0xFF, 0xFF],
        &[0x1F, b'a', 0x00, 0x00, 0xFF, 0x00],
        &trunc_multi_ff_lits,
        &unterminated_ff_lits,
    ] {
        assert_eq!(
            read_cap(&make_lz4_test_frame(0x40, None, false, block), 10),
            Err(IoError::Corrupt),
            "expected Corrupt for block {block:02X?}"
        );
    }
}

#[cfg(any(feature = "io-gzip", feature = "io-zstd"))]
fn assert_no_realloc_ok(
    out: &mut Vec<u8>,
    ptr: *const u8,
    cap: usize,
    expected: &[u8],
    f: impl FnOnce(&mut Vec<u8>) -> Result<(), CompressError>,
) {
    f(out).unwrap();
    assert_eq!(out.as_slice(), expected);
    assert_eq!((out.capacity(), out.as_ptr()), (cap, ptr));
}

#[cfg(any(feature = "io-gzip", feature = "io-zstd"))]
fn assert_no_realloc_err(
    out: &mut Vec<u8>,
    ptr: *const u8,
    cap: usize,
    max_len: usize,
    expected: CompressError,
    f: impl FnOnce(&mut Vec<u8>) -> Result<(), CompressError>,
) {
    assert_eq!(f(out), Err(expected));
    assert!(out.len() <= max_len);
    assert_eq!((out.capacity(), out.as_ptr()), (cap, ptr));
}

#[cfg(any(feature = "io-gzip", feature = "io-zstd"))]
fn assert_zero_cap_boundary(
    out: &mut Vec<u8>,
    empty: &[u8],
    one: &[u8],
    expected_err: CompressError,
    mut run: impl FnMut(&[u8], &mut Vec<u8>) -> Result<(), CompressError>,
) {
    run(empty, out).unwrap();
    assert!(out.is_empty());
    assert_eq!(run(one, out), Err(expected_err));
    assert!(out.is_empty());
}

#[cfg(any(feature = "io-gzip", feature = "io-zstd"))]
#[test]
fn grow_inc_out_reused_capacity_and_error_truncation() {
    // Fresh empty Vec grows incrementally (8 KiB), never eagerly to `limit`.
    let mut fresh = Vec::new();
    grow_inc_out(&mut fresh, 1, 4096, 1 << 20).unwrap();
    assert_eq!(fresh.len(), 8192);

    // Large pre-sized Vec reuses its existing allocation without reallocating AND only
    // zeroes incrementally while strictly clamping to `limit` when `limit < 8 KiB`.
    let large_cap = if cfg!(miri) { 64 * 1024 } else { 1 << 20 };
    let mut reused = Vec::with_capacity(large_cap);
    let orig_ptr = reused.as_ptr();
    for (clear, need, limit, exp_len) in [
        (false, 1, large_cap, 8192),
        (false, 8193, large_cap, 16_384),
        (true, 1, 5000, 5000),
    ] {
        if clear {
            reused.clear();
        }
        grow_inc_out(&mut reused, need, 4096, limit).unwrap();
        assert_eq!(
            (reused.len(), reused.capacity(), reused.as_ptr()),
            (exp_len, large_cap, orig_ptr)
        );
    }

    #[cfg(feature = "io-gzip")]
    {
        let (payload_len, cap, tight, level) = if cfg!(miri) {
            (10 * 1024, 16 * 1024, 6 * 1024, 1)
        } else {
            (48 * 1024, 64 * 1024, 24 * 1024, 6)
        };
        let payload: Vec<u8> = (0..payload_len).map(|i| (i % 251) as u8).collect();
        let (mut raw_comp, mut gz_comp) = (Vec::new(), Vec::new());
        compress_deflate_raw(&payload, level, &mut raw_comp).unwrap();
        compress_bytes(Compression::Gzip, Some(level), &payload, &mut gz_comp).unwrap();

        let mut out = Vec::with_capacity(cap);
        let out_ptr = out.as_ptr();
        type CapDecFn = fn(&[u8], usize, &mut Vec<u8>) -> Result<(), CompressError>;
        for (src, lim, f) in [
            (
                &raw_comp,
                1 << 20,
                (|s, l, o| decompress_deflate_raw(s, o, l)) as CapDecFn,
            ),
            (&raw_comp, 1 << 20, |s, l, o| {
                decompress_deflate_raw_portable(s, o, l)
            }),
            (&gz_comp, 1 << 20, |s, l, o| {
                decompress_with(Compression::Gzip, s, o, l)
            }),
            (&gz_comp, payload.len(), |s, l, o| {
                decompress_gzip_portable(s, o, l, true)
            }),
        ] {
            assert_no_realloc_ok(&mut out, out_ptr, cap, &payload, |o| f(src, lim, o));
        }

        // Enforce max_bytes < out.capacity() without exceeding max_bytes or reallocating.
        for (src, exp, f) in [
            (
                &raw_comp,
                OutOfMemory,
                (|s, l, o| decompress_deflate_raw(s, o, l)) as CapDecFn,
            ),
            (&raw_comp, OutOfMemory, |s, l, o| {
                decompress_deflate_raw_portable(s, o, l)
            }),
            (&gz_comp, OutOfMemory, |s, l, o| {
                decompress_with(Compression::Gzip, s, o, l)
            }),
            (&gz_comp, OutOfMemory, |s, l, o| {
                decompress_gzip_portable(s, o, l, false)
            }),
            (
                &gz_comp,
                Corrupt("Gzip decompressed length mismatch"),
                |s, l, o| decompress_gzip_portable(s, o, l, true),
            ),
        ] {
            assert_no_realloc_err(&mut out, out_ptr, cap, tight, exp, |o| f(src, tight, o));
        }

        // max_bytes == 0 boundary: valid empty streams succeed and 1-byte streams fail cleanly.
        let (mut empty_raw, mut one_raw, mut empty_gz, mut one_gz) =
            (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        compress_deflate_raw(b"", level, &mut empty_raw).unwrap();
        compress_deflate_raw(b"a", level, &mut one_raw).unwrap();
        compress_bytes(Compression::Gzip, Some(level), b"", &mut empty_gz).unwrap();
        compress_bytes(Compression::Gzip, Some(level), b"a", &mut one_gz).unwrap();

        type DecFn = fn(&[u8], &mut Vec<u8>) -> Result<(), CompressError>;
        for (empty, one, exp, f) in [
            (
                &empty_raw,
                &one_raw,
                OutOfMemory,
                (|s, o| decompress_deflate_raw(s, o, 0)) as DecFn,
            ),
            (&empty_gz, &one_gz, OutOfMemory, |s, o| {
                decompress_with(Compression::Gzip, s, o, 0)
            }),
            (
                &empty_gz,
                &one_gz,
                Corrupt("Gzip decompressed length mismatch"),
                |s, o| decompress_gzip(s, 0, o, 0),
            ),
            (&empty_raw, &one_raw, OutOfMemory, |s, o| {
                decompress_deflate_raw_portable(s, o, 0)
            }),
            (&empty_gz, &one_gz, OutOfMemory, |s, o| {
                decompress_gzip_portable(s, o, 0, false)
            }),
            (
                &empty_gz,
                &one_gz,
                Corrupt("Gzip decompressed length mismatch"),
                |s, o| decompress_gzip_portable(s, o, 0, true),
            ),
        ] {
            assert_zero_cap_boundary(&mut out, empty, one, exp, f);
        }
        assert_eq!((out.capacity(), out.as_ptr()), (cap, out_ptr));

        // Empty input must clear any pre-populated `out` on both native and portable paths.
        for (err, f) in [
            (
                Corrupt("empty Gzip stream"),
                (|o: &mut Vec<u8>| decompress_with(Compression::Gzip, b"", o, 1 << 20))
                    as fn(&mut Vec<u8>) -> Result<(), CompressError>,
            ),
            (
                Corrupt("empty deflate stream"),
                (|o: &mut Vec<u8>| decompress_deflate_raw(b"", o, 1 << 20))
                    as fn(&mut Vec<u8>) -> Result<(), CompressError>,
            ),
        ] {
            out.extend_from_slice(b"stale");
            assert_eq!(f(&mut out), Err(err));
            assert!(out.is_empty());
        }

        // Error exit paths must truncate `out` to decoded bytes (not padded capacity).
        let mut prefix_gz = Vec::new();
        compress_bytes(Compression::Gzip, Some(level), &[b'p'; 100], &mut prefix_gz).unwrap();
        prefix_gz.extend_from_slice(&[0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 255, 0xFF, 0xFF]);
        assert!(matches!(
            decompress_with(Compression::Gzip, &prefix_gz, &mut out, 1 << 20),
            Err(Corrupt(_))
        ));
        assert_eq!(out, &[b'p'; 100]);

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
        let zstd_rle = make_zstd_frame(
            0x00,
            Some(7u8 << 3),
            &[],
            &[(1, zstd_len as u32, true, b"Z")],
            &[],
        );
        let expected_z = alloc::vec![b'Z'; zstd_len];

        let mut out = Vec::with_capacity(cap);
        let out_ptr = out.as_ptr();
        assert_no_realloc_ok(&mut out, out_ptr, cap, &expected_z, |o| {
            decompress_with(Compression::Zstd, &zstd_rle, o, 1 << 20)
        });

        // ruzstd sizes larger blocks via `need = next_total`, completing within `cap` without reallocating.
        let mut out_ruzstd = Vec::with_capacity(cap);
        let ruzstd_ptr = out_ruzstd.as_ptr();
        assert_no_realloc_ok(&mut out_ruzstd, ruzstd_ptr, cap, &expected_z, |o| {
            decompress_zstd_ruzstd_incremental(&zstd_rle, o, 1 << 20, false)
        });

        // Enforce max_bytes < out.capacity() without exceeding max_bytes or reallocating.
        let mut out_tight = Vec::with_capacity(cap);
        let tight_ptr = out_tight.as_ptr();
        assert_no_realloc_err(&mut out_tight, tight_ptr, cap, tight, OutOfMemory, |o| {
            decompress_zstd_ruzstd_incremental(&zstd_rle, o, tight, false)
        });

        // max_bytes == 0 boundary for ruzstd (and C zstd below): valid empty frame succeeds, 1-byte fails.
        let empty_zstd = make_zstd_frame(0x20, None, &[0], &[(0, 0, true, &[])], &[]);
        let one_zstd = make_zstd_frame(0x20, None, &[1], &[(0, 1, true, b"a")], &[]);
        assert_zero_cap_boundary(
            &mut out_ruzstd,
            &empty_zstd,
            &one_zstd,
            OutOfMemory,
            |s, o| decompress_zstd_ruzstd_incremental(s, o, 0, false),
        );
        assert_zero_cap_boundary(
            &mut out_ruzstd,
            &empty_zstd,
            &one_zstd,
            Corrupt("ruzstd decompressed length mismatch"),
            |s, o| decompress_zstd_ruzstd_incremental(s, o, 0, true),
        );

        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            assert_no_realloc_err(&mut out_tight, tight_ptr, cap, tight, OutOfMemory, |o| {
                decompress_zstd_c_incremental(
                    &zstd_rle,
                    o,
                    tight,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX,
                )
            });
            assert_zero_cap_boundary(
                &mut out_tight,
                &empty_zstd,
                &one_zstd,
                OutOfMemory,
                |s, o| decompress_zstd_c_incremental(s, o, 0, false, DEFAULT_ZSTD_WINDOW_LOG_MAX),
            );
            assert_zero_cap_boundary(
                &mut out_tight,
                &empty_zstd,
                &one_zstd,
                Corrupt("Zstd decompressed length mismatch"),
                |s, o| decompress_zstd_c_incremental(s, o, 0, true, DEFAULT_ZSTD_WINDOW_LOG_MAX),
            );
            assert_eq!((out_tight.capacity(), out_tight.as_ptr()), (cap, tight_ptr));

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
            let rle_specs: Vec<_> = (0..stream_blocks)
                .map(|i| (1u8, 128 * 1024u32, i + 1 == stream_blocks, b"S".as_slice()))
                .collect();
            let stream_rle = make_zstd_frame(0x00, Some(7u8 << 3), &[], &rle_specs, &[]);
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
        for (inp, err) in [
            (b"".as_slice(), Corrupt("truncated Zstd frame")),
            (b"not zstd".as_slice(), Corrupt("invalid Zstd frame magic")),
        ] {
            out.extend_from_slice(b"stale");
            assert_eq!(
                decompress_with(Compression::Zstd, inp, &mut out, 1 << 20),
                Err(err)
            );
            assert!(out.is_empty());
        }

        // Mid-stream corruption after a 100-byte frame truncates `out` to 100 bytes.
        let partial_zstd = make_zstd_frame(
            0x20,
            None,
            &[100],
            &[(1, 100, true, b"X")],
            &[0xDE, 0xAD, 0xBE, 0xEF],
        );
        assert_eq!(
            decompress_zstd_ruzstd_incremental(&partial_zstd, &mut out_ruzstd, 1 << 20, false),
            Err(Corrupt("ruzstd decompression failed"))
        );
        assert_eq!(out_ruzstd, &[b'X'; 100]);

        #[cfg(all(feature = "io-zstd-c", not(target_family = "wasm"), not(miri)))]
        {
            assert!(matches!(
                decompress_zstd_c_incremental(
                    &partial_zstd,
                    &mut out,
                    1 << 20,
                    false,
                    DEFAULT_ZSTD_WINDOW_LOG_MAX
                ),
                Err(Corrupt(_))
            ));
            assert_eq!(out, &[b'X'; 100]);

            // Bulk path (`decompress_zstd` -> `decompress_zstd_c_with`): bad content checksum clears `out`.
            let bad_checksum_zstd = make_zstd_frame(
                0x24,
                None,
                &[100],
                &[(1, 100, true, b"X")],
                &[0xDE, 0xAD, 0xBE, 0xEF],
            );
            assert_eq!(
                decompress_zstd(&bad_checksum_zstd, 100, &mut out, 1 << 20, None),
                Err(Corrupt("Zstd decompression failed"))
            );
            assert!(out.is_empty());

            // Bulk path: decoded length mismatch truncates `out` to `written` (not padded `expected_len`).
            let short_zstd = make_zstd_frame(
                0x00,
                Some(0),
                &[],
                &[(2, 12, true, b"\x500123456789\x00")],
                &[],
            );
            assert_eq!(
                decompress_zstd(&short_zstd, 64, &mut out, 1 << 20, None),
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
    decompress_zstd(&no_fcs_frame, payload.len(), &mut out, payload.len(), None).unwrap();
    assert_eq!(out, payload);
    assert_eq!(out.capacity(), 128 * 1024);
    assert_eq!(out.as_ptr(), orig_ptr);

    // Reused buffer with spare capacity > 65_536 must NOT inflate past expected_len/max_bytes.
    for (expected_len, max_bytes) in [(64, 64), (0, 0)] {
        assert_eq!(
            decompress_zstd(&no_fcs_frame, expected_len, &mut out, max_bytes, None),
            Err(Corrupt("Zstd decompression failed"))
        );
        assert!(out.is_empty());
        assert_eq!(out.capacity(), 128 * 1024);
        assert_eq!(out.as_ptr(), orig_ptr);
    }
}

#[test]
fn hadoop_lz4_and_lzo_block_decompression() {
    let wrap_hadoop = |uncomp_len: usize, subblocks: &[&[u8]]| -> Vec<u8> {
        let mut h = Vec::new();
        h.extend_from_slice(&(uncomp_len as u32).to_be_bytes());
        for sub in subblocks {
            h.extend_from_slice(&(sub.len() as u32).to_be_bytes());
            h.extend_from_slice(sub);
        }
        h
    };

    // 1. Legacy Hadoop LZ4 block framing (multi-subblock).
    let p1 = b"hello world hello world hello world 1234567890!";
    let p2 = b"second subblock second subblock!";
    let (mut z1, mut z2) = (Vec::new(), Vec::new());
    compress_block(Codec::Lz4Raw, p1, &mut z1).unwrap();
    compress_block(Codec::Lz4Raw, p2, &mut z2).unwrap();
    let hadoop_lz4 = wrap_hadoop(p1.len() + p2.len(), &[&z1, &z2]);

    let mut out = Vec::new();
    decompress_block(
        Codec::HadoopLz4,
        &hadoop_lz4,
        p1.len() + p2.len(),
        &mut out,
        4096,
    )
    .unwrap();
    let mut want_lz4 = p1.to_vec();
    want_lz4.extend_from_slice(p2);
    assert_eq!(out, want_lz4);

    // 2. Hadoop LZO: initial >17 literal run (`t = 17 + 6 = 23`), M2 match, EOS.
    let lzo_m2: &[u8] = &[
        23, b'a', b'b', b'c', b'd', b'e', b'f', // 6 literals -> "abcdef"
        0xB4, 0x00, // M2: len=(5+1)=6, dist=1+5+0=6 -> "abcdef"
        0x11, 0x00, 0x00, // EOS
    ];
    let h_m2 = wrap_hadoop(12, &[lzo_m2]);
    decompress_block(Codec::Lzo, &h_m2, 12, &mut out, 4096).unwrap();
    assert_eq!(out, b"abcdefabcdef");

    // 3. LZO1X starting with `src[0] < 16` (4-byte literal run `t = 1` -> `1 + 3 = 4`),
    // followed by M3 match (len=5 -> `0x20 | 3 = 0x23`, dist=4 -> `b0 = 3<<2 | 1 = 0x0D` with trail=1),
    // literal `'Z'`, short M1 match (dist=1, len=2 -> `t = 0x00`, `next = 0x00`, trail=0),
    // then extended `t = 0x00` literal run (1 + 15 + 3 = 19 bytes) and EOS.
    let mut lzo_full: Vec<u8> = alloc::vec![
        0x01, b'A', b'B', b'C', b'D', // initial t<16: 4 literals -> "ABCD"
        0x23, 0x0D, 0x00, b'Z', // M3: len=3+2=5, dist=1+3=4 -> "ABCDA", trail=1 -> "Z"
        0x00, 0x00, // AfterShortLiteral M1: dist=1, len=2 -> "ZZ", trail=0
        0x00, 0x01, // NeedLiteralOrMatch t=0: ext(15+1)+3 = 19 literals
    ];
    lzo_full.extend_from_slice(b"0123456789abcdefghi");
    lzo_full.extend_from_slice(&[0x11, 0x00, 0x00]); // EOS
    let want_full = b"ABCDABCDAZZZ0123456789abcdefghi";
    let h_full = wrap_hadoop(want_full.len(), &[&lzo_full]);
    decompress_block(Codec::Lzo, &h_full, want_full.len(), &mut out, 4096).unwrap();
    assert_eq!(out, want_full);

    // 4. LZO1X long M1 after >=4 literals (dist = 2049, len = 3, trail = 0) + M4 match (dist = 0x4000, len = 3).
    let mut lzo_m1_m4 = alloc::vec![0x00];
    // 16384 literals = 15 + 64*255 + 46 + 3 = 16384 -> 64 zero bytes + 46.
    lzo_m1_m4.extend(core::iter::repeat_n(0u8, 64));
    lzo_m1_m4.push(46);
    let mut base_16k = alloc::vec![b'x'; 16_384];
    base_16k[0..3].copy_from_slice(b"M4!");
    base_16k[16_384 - 2049..16_384 - 2046].copy_from_slice(b"M1!");
    lzo_m1_m4.extend_from_slice(&base_16k);
    // AfterLongLiteral M1: dist = 1 + 0x0800 = 2049, len = 3, trail = 0 (`t = 0x00, next = 0x00`).
    lzo_m1_m4.extend_from_slice(&[0x00, 0x00]);
    // Now out.len() = 16387; M4 dist = 0x4000 + 3 = 16387 -> points to index 0 ("M4!"), len = 1 + 2 = 3, trail = 0.
    lzo_m1_m4.extend_from_slice(&[0x11, 0x0C, 0x00]);
    lzo_m1_m4.extend_from_slice(&[0x11, 0x00, 0x00]); // EOS
    let mut want_m1_m4 = base_16k;
    want_m1_m4.extend_from_slice(b"M1!M4!");
    let h_m1_m4 = wrap_hadoop(want_m1_m4.len(), &[&lzo_m1_m4]);
    decompress_block(Codec::Lzo, &h_m1_m4, want_m1_m4.len(), &mut out, 65_536).unwrap();
    assert_eq!(out, want_m1_m4);

    // 5. Cross-subblock dictionary isolation: subblock 2 must NOT read into subblock 1.
    let bad_sub2: &[u8] = &[
        18, b'z', // 1 literal ('z') -> AfterShortLiteral
        0x04, 0x00, // M1: dist=2 (reaches into subblock 1!), len=2
        0x11, 0x00, 0x00,
    ];
    let h_cross = wrap_hadoop(15, &[lzo_m2, bad_sub2]);
    assert!(decompress_block(Codec::Lzo, &h_cross, 15, &mut out, 4096).is_err());

    // 6. Truncated LZO fails cleanly without panic.
    assert!(decompress_block(Codec::Lzo, &h_m2[..h_m2.len() - 2], 12, &mut out, 4096).is_err());
}
