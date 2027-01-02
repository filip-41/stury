#![no_main]

use libfuzzer_sys::fuzz_target;
use stury::formats::json::{
    ParseOptions, build, build_parallel_with_tier_and_chunk, validate,
    validate_parallel_with_tier_and_chunk, validate_parallel_with_tier_chunk_and_wave,
};
use stury::host::{InlineExecutor, NeverCancel};
use stury::kern::{IsaTier, detect_tier};
use stury::model::{NodeKind, ParseError, TreeTape, node_flags};
use stury_fuzz::shared_pool;

fn assert_tape_result_eq(
    ref_b: &Result<TreeTape<'_>, ParseError>,
    got_b: &Result<TreeTape<'_>, ParseError>,
    label: &str,
) {
    match (ref_b, got_b) {
        (Ok(rt), Ok(gt)) => {
            assert_eq!(gt.nodes(), rt.nodes(), "{label} nodes mismatch");
            assert_eq!(
                gt.root_close(),
                rt.root_close(),
                "{label} root_close mismatch"
            );
        }
        (Err(re), Err(ge)) => assert_eq!(ge, re, "{label} build err mismatch"),
        _ => panic!("{label} build ok/err mismatch"),
    }
}

fuzz_target!(|data: &[u8]| {
    if data.len() < 2 || data.len() > 65_536 {
        return;
    }

    let b0 = data[0];
    let b1 = data[1];
    let src = &data[2..];

    let chunk_size = match b0 & 3 {
        0 => 64,
        1 => 128,
        2 => 256,
        _ => 512,
    };
    let max_depth = match (b0 >> 2) & 7 {
        0 => 0,
        1 => 1,
        2 => 2,
        3 => 4,
        4 => 8,
        5 => 64,
        6 => 128,
        _ => 1024,
    };
    let opts = ParseOptions {
        max_depth,
        allow_bom: (b0 & 0x20) != 0,
        allow_trailing: (b0 & 0x40) != 0,
        ..ParseOptions::default()
    };
    let active = detect_tier();
    let par_tier = if (b1 & 1) == 0 {
        active
    } else {
        IsaTier::Portable
    };

    // 1. Single-thread Portable vs active SIMD exact parity.
    let ref_v = validate(src, (opts).with_tier(IsaTier::Portable));
    let simd_v = validate(src, (opts).with_tier(active));
    assert_eq!(simd_v, ref_v, "SIMD vs Portable validate mismatch");

    let ref_b = build(src, (opts).with_tier(IsaTier::Portable));
    let simd_b = build(src, (opts).with_tier(active));
    assert_eq!(
        ref_v.is_ok(),
        ref_b.is_ok(),
        "Portable validate vs build ok/err mismatch"
    );
    assert_tape_result_eq(&ref_b, &simd_b, "SIMD vs Portable");

    // 2. Parallel single-document exact parity against Portable single-thread oracle.
    let par_v = validate_parallel_with_tier_and_chunk(
        src,
        opts,
        &InlineExecutor,
        &NeverCancel,
        par_tier,
        chunk_size,
    );
    assert_eq!(
        par_v, ref_v,
        "parallel validate mismatch (cs={chunk_size}, tier={par_tier:?}, opts={opts:?})"
    );

    let wave_size = if (b1 & 4) == 0 {
        chunk_size
    } else {
        chunk_size * 2
    };
    let wave_v = validate_parallel_with_tier_chunk_and_wave(
        src,
        opts,
        &InlineExecutor,
        &NeverCancel,
        par_tier,
        chunk_size,
        wave_size,
    );
    assert_eq!(
        wave_v, ref_v,
        "wave validate mismatch (cs={chunk_size}, wave={wave_size}, tier={par_tier:?}, opts={opts:?})"
    );

    let par_b = build_parallel_with_tier_and_chunk(
        src,
        opts,
        &InlineExecutor,
        &NeverCancel,
        par_tier,
        chunk_size,
    );
    assert_tape_result_eq(
        &ref_b,
        &par_b,
        &format!("parallel (cs={chunk_size}, tier={par_tier:?})"),
    );
    if let (Ok(rt), Ok(pt)) = (&ref_b, &par_b) {
        let mut scratch = Vec::new();
        for (i, &n) in rt.nodes().iter().enumerate() {
            if n.is_container() {
                assert_eq!(
                    pt.container_len(i as u32),
                    rt.container_len(i as u32),
                    "parallel container_len mismatch at {i}"
                );
            } else if n.kind() == Some(NodeKind::String) {
                pt.decode_string(n, &mut scratch)
                    .expect("string node")
                    .expect("valid JSON string must decode");
                let s = core::str::from_utf8(&scratch).expect("decoded string must be UTF-8");
                let pure_ascii = (n.flags() & node_flags::PURE_ASCII) != 0;
                assert_eq!(s.is_ascii(), pure_ascii, "PURE_ASCII flag mismatch");
            }
        }
    }

    // 3. Multi-threaded parallel check on larger inputs (reuses static 2-thread pool).
    if src.len() >= 128 && (b1 & 2) == 0 {
        let mt_b = build_parallel_with_tier_and_chunk(
            src,
            opts,
            shared_pool(),
            &NeverCancel,
            active,
            chunk_size,
        );
        assert_tape_result_eq(&ref_b, &mt_b, "MT parallel");
    }
});
