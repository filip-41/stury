//! Shared minimal Thrift Compact writer and Apache Parquet fixture builder for integration tests.

#![allow(dead_code)]

/// Minimal Thrift Compact Protocol encoder for synthesizing spec-compliant (and adversarial)
/// Apache Parquet fixtures without external writer dependencies.
pub struct ThriftWriter(pub Vec<u8>);

impl ThriftWriter {
    pub fn new() -> Self {
        Self(Vec::new())
    }

    pub fn uleb(&mut self, mut v: u64) {
        loop {
            let mut b = (v & 0x7F) as u8;
            v >>= 7;
            if v != 0 {
                b |= 0x80;
            }
            self.0.push(b);
            if v == 0 {
                break;
            }
        }
    }

    pub fn zigzag_i32(&mut self, v: i32) {
        self.uleb(((v << 1) ^ (v >> 31)) as u32 as u64);
    }

    pub fn zigzag_i64(&mut self, v: i64) {
        self.uleb(((v << 1) ^ (v >> 63)) as u64);
    }

    pub fn field(&mut self, last: &mut i16, fid: i16, ty: u8) {
        let d = fid - *last;
        assert!(d > 0 && d < 16, "field delta out of compact range: {d}");
        self.0.push(((d as u8) << 4) | ty);
        *last = fid;
    }

    pub fn field_i32(&mut self, last: &mut i16, fid: i16, v: i32) {
        self.field(last, fid, 5);
        self.zigzag_i32(v);
    }

    pub fn field_i64(&mut self, last: &mut i16, fid: i16, v: i64) {
        self.field(last, fid, 6);
        self.zigzag_i64(v);
    }

    pub fn field_bytes(&mut self, last: &mut i16, fid: i16, b: &[u8]) {
        self.field(last, fid, 8);
        self.uleb(b.len() as u64);
        self.0.extend_from_slice(b);
    }

    pub fn list_hdr(&mut self, elem_ty: u8, len: usize) {
        if len < 15 {
            self.0.push(((len as u8) << 4) | elem_ty);
        } else {
            self.0.push(0xF0 | elem_ty);
            self.uleb(len as u64);
        }
    }

    pub fn stop(&mut self) {
        self.0.push(0);
    }
}

/// Encodes a V1 `PageHeader` (`DATA_PAGE`, def=RLE, rep=RLE).
pub fn data_page_v1_header(uncomp: i32, comp: i32, num_values: i32, encoding: i32) -> Vec<u8> {
    let mut ph = ThriftWriter::new();
    let mut last = 0i16;
    ph.field_i32(&mut last, 1, 0); // DATA_PAGE
    ph.field_i32(&mut last, 2, uncomp);
    ph.field_i32(&mut last, 3, comp);
    ph.field(&mut last, 5, 12); // DataPageHeader
    {
        let mut dl = 0i16;
        ph.field_i32(&mut dl, 1, num_values);
        ph.field_i32(&mut dl, 2, encoding);
        ph.field_i32(&mut dl, 3, 3); // RLE
        ph.field_i32(&mut dl, 4, 3); // RLE
        ph.stop();
    }
    ph.stop();
    ph.0
}

/// Encodes a V2 `PageHeader` (`DATA_PAGE_V2`).
#[allow(clippy::too_many_arguments)]
pub fn data_page_v2_header(
    uncomp: i32,
    comp: i32,
    num_values: i32,
    num_nulls: i32,
    num_rows: i32,
    encoding: i32,
    def_len: i32,
    rep_len: i32,
    is_compressed: Option<bool>,
) -> Vec<u8> {
    let mut ph = ThriftWriter::new();
    let mut last = 0i16;
    ph.field_i32(&mut last, 1, 3); // DATA_PAGE_V2
    ph.field_i32(&mut last, 2, uncomp);
    ph.field_i32(&mut last, 3, comp);
    ph.field(&mut last, 8, 12); // DataPageHeaderV2
    {
        let mut h2 = 0i16;
        ph.field_i32(&mut h2, 1, num_values);
        ph.field_i32(&mut h2, 2, num_nulls);
        ph.field_i32(&mut h2, 3, num_rows);
        ph.field_i32(&mut h2, 4, encoding);
        ph.field_i32(&mut h2, 5, def_len);
        ph.field_i32(&mut h2, 6, rep_len);
        if let Some(c) = is_compressed {
            ph.field(&mut h2, 7, if c { 1 } else { 2 });
        }
        ph.stop();
    }
    ph.stop();
    ph.0
}

/// Encodes a `DICTIONARY_PAGE` `PageHeader` (`PLAIN` encoding).
pub fn dict_page_header(uncomp: i32, comp: i32, num_values: i32) -> Vec<u8> {
    let mut dh = ThriftWriter::new();
    let mut last = 0i16;
    dh.field_i32(&mut last, 1, 2); // DICTIONARY_PAGE
    dh.field_i32(&mut last, 2, uncomp);
    dh.field_i32(&mut last, 3, comp);
    dh.field(&mut last, 7, 12); // DictionaryPageHeader
    {
        let mut inner = 0i16;
        dh.field_i32(&mut inner, 1, num_values);
        dh.field_i32(&mut inner, 2, 0); // PLAIN
        dh.stop();
    }
    dh.stop();
    dh.0
}

/// Encodes a Thrift `ColumnIndex`.
fn encode_column_index(
    null_pages: &[bool],
    mins: &[Vec<u8>],
    maxs: &[Vec<u8>],
    boundary_order: i32,
    null_counts: Option<&[i64]>,
) -> Vec<u8> {
    let mut ci = ThriftWriter::new();
    let mut last = 0i16;
    ci.field(&mut last, 1, 9); // null_pages
    ci.list_hdr(2, null_pages.len());
    for &is_null in null_pages {
        ci.0.push(if is_null { 1 } else { 2 });
    }
    ci.field(&mut last, 2, 9); // min_values
    ci.list_hdr(8, mins.len());
    for m in mins {
        ci.uleb(m.len() as u64);
        ci.0.extend_from_slice(m);
    }
    ci.field(&mut last, 3, 9); // max_values
    ci.list_hdr(8, maxs.len());
    for m in maxs {
        ci.uleb(m.len() as u64);
        ci.0.extend_from_slice(m);
    }
    ci.field_i32(&mut last, 4, boundary_order);
    if let Some(ncs) = null_counts {
        ci.field(&mut last, 5, 9);
        ci.list_hdr(6, ncs.len());
        for &nc in ncs {
            ci.zigzag_i64(nc);
        }
    }
    ci.stop();
    ci.0
}

/// Encodes a Thrift `OffsetIndex` from `(offset, compressed_page_size, first_row_index)` tuples.
fn encode_offset_index(locs: &[(i64, i32, i64)]) -> Vec<u8> {
    let mut oi = ThriftWriter::new();
    let mut ol = 0i16;
    oi.field(&mut ol, 1, 9); // page_locations
    oi.list_hdr(12, locs.len());
    for &(off, sz, first_row) in locs {
        let mut pl = 0i16;
        oi.field_i64(&mut pl, 1, off);
        oi.field_i32(&mut pl, 2, sz);
        oi.field_i64(&mut pl, 3, first_row);
        oi.stop();
    }
    oi.stop();
    oi.0
}

/// Leaf column schema descriptor for `FileMetaData`.
#[derive(Clone, Copy)]
pub struct ColSchema<'a> {
    pub name: &'a str,
    pub phys_type: i32,
    pub rep_type: i32,
    pub type_len: Option<i32>,
    pub converted_type: Option<i32>,
    pub scale: Option<i32>,
    pub precision: Option<i32>,
    pub logical_type_string: bool,
}

impl<'a> ColSchema<'a> {
    pub const fn req(name: &'a str, phys_type: i32) -> Self {
        Self {
            name,
            phys_type,
            rep_type: 0,
            type_len: None,
            converted_type: None,
            scale: None,
            precision: None,
            logical_type_string: false,
        }
    }

    pub const fn opt(name: &'a str, phys_type: i32) -> Self {
        Self {
            rep_type: 1,
            ..Self::req(name, phys_type)
        }
    }

    pub const fn utf8(name: &'a str, rep_type: i32) -> Self {
        Self {
            name,
            phys_type: 6,
            rep_type,
            type_len: None,
            converted_type: Some(0),
            scale: None,
            precision: None,
            logical_type_string: false,
        }
    }

    pub const fn decimal(
        name: &'a str,
        phys_type: i32,
        rep_type: i32,
        type_len: Option<i32>,
        precision: i32,
        scale: i32,
    ) -> Self {
        Self {
            name,
            phys_type,
            rep_type,
            type_len,
            converted_type: Some(5),
            scale: Some(scale),
            precision: Some(precision),
            logical_type_string: false,
        }
    }
}

/// Encodes `BYTE_ARRAY` PLAIN payload (`u32 LE` length-prefixed slices).
pub fn encode_plain_byte_array(entries: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::new();
    for &e in entries {
        out.extend_from_slice(&(e.len() as u32).to_le_bytes());
        out.extend_from_slice(e);
    }
    out
}

/// Optional `Statistics` metadata on a `ColumnMetaData`.
#[derive(Clone, Copy, Default)]
pub struct ColStats<'a> {
    pub null_count: Option<i64>,
    pub max_value: Option<&'a [u8]>,
    pub min_value: Option<&'a [u8]>,
}

/// Descriptor for a single `ColumnChunk` inside a `RowGroup`.
pub struct ColChunkSpec<'a> {
    pub name: &'a str,
    pub phys_type: i32,
    pub encodings: &'a [i32],
    pub codec: i32,
    pub num_values: i64,
    pub total_uncompressed: i64,
    pub total_compressed: i64,
    pub file_offset: i64,
    pub data_page_offset: i64,
    pub dict_page_offset: Option<i64>,
    pub stats: Option<ColStats<'a>>,
    pub bloom_offset: Option<i64>,
    pub bloom_length: Option<i32>,
    pub offset_index: Option<(i64, i32)>,
    pub column_index: Option<(i64, i32)>,
}

impl<'a> ColChunkSpec<'a> {
    pub const fn plain(
        name: &'a str,
        phys_type: i32,
        num_values: i64,
        data_offset: i64,
        total_bytes: i64,
    ) -> Self {
        Self {
            name,
            phys_type,
            encodings: &[0],
            codec: 0,
            num_values,
            total_uncompressed: total_bytes,
            total_compressed: total_bytes,
            file_offset: data_offset,
            data_page_offset: data_offset,
            dict_page_offset: None,
            stats: None,
            bloom_offset: None,
            bloom_length: None,
            offset_index: None,
            column_index: None,
        }
    }
}

/// Descriptor for a `RowGroup` in `FileMetaData`.
pub struct RowGroupSpec<'a> {
    pub columns: Vec<ColChunkSpec<'a>>,
    pub total_byte_size: i64,
    pub num_rows: i64,
}

/// Appends a Thrift Compact `FileMetaData`, 4-byte footer length, and trailing `PAR1` magic.
fn finish_parquet(
    file: &mut Vec<u8>,
    schema: &[ColSchema<'_>],
    row_groups: &[RowGroupSpec<'_>],
    file_num_rows: i64,
) {
    let mut fm = ThriftWriter::new();
    let mut fl = 0i16;
    fm.field_i32(&mut fl, 1, 2); // version
    fm.field(&mut fl, 2, 9); // schema
    fm.list_hdr(12, 1 + schema.len());
    {
        let mut sl = 0i16;
        fm.field_bytes(&mut sl, 4, b"schema");
        fm.field_i32(&mut sl, 5, schema.len() as i32);
        fm.stop();
    }
    for col in schema {
        let mut sl = 0i16;
        fm.field_i32(&mut sl, 1, col.phys_type);
        if let Some(tl) = col.type_len {
            fm.field_i32(&mut sl, 2, tl);
        }
        fm.field_i32(&mut sl, 3, col.rep_type);
        fm.field_bytes(&mut sl, 4, col.name.as_bytes());
        if let Some(ct) = col.converted_type {
            fm.field_i32(&mut sl, 6, ct);
        }
        if let Some(sc) = col.scale {
            fm.field_i32(&mut sl, 7, sc);
        }
        if let Some(pr) = col.precision {
            fm.field_i32(&mut sl, 8, pr);
        }
        if col.logical_type_string {
            fm.field(&mut sl, 10, 12);
            let mut ll = 0i16;
            fm.field(&mut ll, 1, 12);
            fm.stop();
            fm.stop();
        }
        fm.stop();
    }
    fm.field_i64(&mut fl, 3, file_num_rows);
    fm.field(&mut fl, 4, 9); // row_groups
    fm.list_hdr(12, row_groups.len());
    for rg in row_groups {
        let mut rgl = 0i16;
        fm.field(&mut rgl, 1, 9); // columns
        fm.list_hdr(12, rg.columns.len());
        for cc in &rg.columns {
            let mut ccl = 0i16;
            fm.field_i64(&mut ccl, 2, cc.file_offset);
            fm.field(&mut ccl, 3, 12); // ColumnMetaData
            {
                let mut ml = 0i16;
                fm.field_i32(&mut ml, 1, cc.phys_type);
                fm.field(&mut ml, 2, 9); // encodings
                fm.list_hdr(5, cc.encodings.len());
                for &enc in cc.encodings {
                    fm.zigzag_i32(enc);
                }
                fm.field(&mut ml, 3, 9); // path_in_schema
                fm.list_hdr(8, 1);
                fm.uleb(cc.name.len() as u64);
                fm.0.extend_from_slice(cc.name.as_bytes());
                fm.field_i32(&mut ml, 4, cc.codec);
                fm.field_i64(&mut ml, 5, cc.num_values);
                fm.field_i64(&mut ml, 6, cc.total_uncompressed);
                fm.field_i64(&mut ml, 7, cc.total_compressed);
                fm.field_i64(&mut ml, 9, cc.data_page_offset);
                if let Some(doff) = cc.dict_page_offset {
                    fm.field_i64(&mut ml, 11, doff);
                }
                if let Some(st) = cc.stats {
                    fm.field(&mut ml, 12, 12); // Statistics
                    let mut stl = 0i16;
                    if let Some(nc) = st.null_count {
                        fm.field_i64(&mut stl, 3, nc);
                    }
                    if let Some(v) = st.max_value {
                        fm.field_bytes(&mut stl, 5, v);
                    }
                    if let Some(v) = st.min_value {
                        fm.field_bytes(&mut stl, 6, v);
                    }
                    fm.stop();
                }
                if let Some(bo) = cc.bloom_offset {
                    fm.field_i64(&mut ml, 14, bo);
                }
                if let Some(bl) = cc.bloom_length {
                    fm.field_i32(&mut ml, 15, bl);
                }
                fm.stop();
            }
            if let Some((oi_off, oi_len)) = cc.offset_index {
                fm.field_i64(&mut ccl, 4, oi_off);
                fm.field_i32(&mut ccl, 5, oi_len);
            }
            if let Some((ci_off, ci_len)) = cc.column_index {
                fm.field_i64(&mut ccl, 6, ci_off);
                fm.field_i32(&mut ccl, 7, ci_len);
            }
            fm.stop();
        }
        fm.field_i64(&mut rgl, 2, rg.total_byte_size);
        fm.field_i64(&mut rgl, 3, rg.num_rows);
        fm.stop();
    }
    fm.stop();

    let footer_len = fm.0.len() as u32;
    file.extend_from_slice(&fm.0);
    file.extend_from_slice(&footer_len.to_le_bytes());
    file.extend_from_slice(b"PAR1");
}

/// Convenience wrapper for single-column, single-RowGroup Parquet fixtures.
fn finish_single_col_parquet(
    file: &mut Vec<u8>,
    schema: ColSchema<'_>,
    cc: ColChunkSpec<'_>,
    rg_total_bytes: i64,
    rg_num_rows: i64,
    file_num_rows: i64,
) {
    let rg = [RowGroupSpec {
        columns: vec![cc],
        total_byte_size: rg_total_bytes,
        num_rows: rg_num_rows,
    }];
    finish_parquet(file, &[schema], &rg, file_num_rows);
}

/// Builds a multi-RowGroup, multi-page, PageIndex-annotated 2-column REQUIRED INT64 Parquet file.
pub fn build_indexed_i64_parquet(
    col_names: [&str; 2],
    n_rgs: usize,
    pages_per_rg: usize,
    rows_per_page: usize,
    val_fn: impl Fn(usize, i64) -> i64,
) -> Vec<u8> {
    let mut b = ParquetFileBuilder::new();
    let rows_per_rg = (pages_per_rg * rows_per_page) as i64;
    let total_rows = (n_rgs as i64) * rows_per_rg;
    let mut rg_specs = Vec::with_capacity(n_rgs);

    struct BuiltCol {
        data_offset: i64,
        total_bytes: i64,
        locs: Vec<(i64, i32, i64)>,
        mins: Vec<Vec<u8>>,
        maxs: Vec<Vec<u8>>,
        rg_min: Vec<u8>,
        rg_max: Vec<u8>,
        ci: (i64, i32),
        oi: (i64, i32),
    }

    let mut all_built: Vec<Vec<BuiltCol>> = Vec::with_capacity(n_rgs);
    for rg_i in 0..n_rgs {
        let rg_base = (rg_i as i64) * rows_per_rg;
        let mut cols = Vec::with_capacity(2);
        for col_id in 0..2 {
            let data_offset = b.pos();
            let (mut locs, mut mins, mut maxs) = (Vec::new(), Vec::new(), Vec::new());
            let (mut rg_min, mut rg_max) = (i64::MAX, i64::MIN);
            for p in 0..pages_per_rg {
                let first_row = (p * rows_per_page) as i64;
                let mut payload = Vec::with_capacity(rows_per_page * 8);
                let (mut pmin, mut pmax) = (i64::MAX, i64::MIN);
                for r in 0..rows_per_page {
                    let row = rg_base + first_row + r as i64;
                    let v = val_fn(col_id, row);
                    pmin = pmin.min(v);
                    pmax = pmax.max(v);
                    payload.extend_from_slice(&v.to_le_bytes());
                }
                rg_min = rg_min.min(pmin);
                rg_max = rg_max.max(pmax);

                let (page_offset, total_page_bytes) =
                    b.push_v1_page(&payload, rows_per_page as i32, 0);
                locs.push((page_offset, total_page_bytes, first_row));
                mins.push(pmin.to_le_bytes().to_vec());
                maxs.push(pmax.to_le_bytes().to_vec());
            }
            let total_bytes = b.pos() - data_offset;
            cols.push(BuiltCol {
                data_offset,
                total_bytes,
                locs,
                mins,
                maxs,
                rg_min: rg_min.to_le_bytes().to_vec(),
                rg_max: rg_max.to_le_bytes().to_vec(),
                ci: (0, 0),
                oi: (0, 0),
            });
        }
        for col in &mut cols {
            let null_pages = vec![false; col.locs.len()];
            let null_counts = vec![0i64; col.locs.len()];
            col.ci = b.push_column_index(&null_pages, &col.mins, &col.maxs, 1, Some(&null_counts));
            col.oi = b.push_offset_index(&col.locs);
        }
        all_built.push(cols);
    }

    for cols in &all_built {
        let mut cc_specs = Vec::with_capacity(2);
        let mut total_rg_bytes = 0i64;
        for (idx, col) in cols.iter().enumerate() {
            total_rg_bytes += col.total_bytes;
            let mut cc = ColChunkSpec::plain(
                col_names[idx],
                2,
                rows_per_rg,
                col.data_offset,
                col.total_bytes,
            );
            cc.stats = Some(ColStats {
                null_count: Some(0),
                max_value: Some(&col.rg_max),
                min_value: Some(&col.rg_min),
            });
            cc.offset_index = Some(col.oi);
            cc.column_index = Some(col.ci);
            cc_specs.push(cc);
        }
        rg_specs.push(RowGroupSpec {
            columns: cc_specs,
            total_byte_size: total_rg_bytes,
            num_rows: rows_per_rg,
        });
    }

    let schema = [
        ColSchema::req(col_names[0], 2),
        ColSchema::req(col_names[1], 2),
    ];
    b.finish(&schema, &rg_specs, total_rows)
}

/// Builds a single-column REQUIRED INT64 Parquet file with an arbitrary `declared_num_rows` in
/// `FileMetaData` (for testing corrupt/mismatched footer row-count guards and zero-I/O `COUNT(*)`).
pub fn build_i64_parquet_with_meta_rows(
    col_name: &str,
    values: &[i64],
    declared_num_rows: i64,
) -> Vec<u8> {
    let mut b = ParquetFileBuilder::new();
    let mut payload = Vec::with_capacity(values.len() * 8);
    for &v in values {
        payload.extend_from_slice(&v.to_le_bytes());
    }
    let (data_offset, total_bytes) = b.push_v1_page(&payload, values.len() as i32, 0);
    let total_bytes = i64::from(total_bytes);
    let n = values.len() as i64;
    let cc = ColChunkSpec::plain(col_name, 2, n, data_offset, total_bytes);
    b.finish_single_col(
        ColSchema::req(col_name, 2),
        cc,
        total_bytes,
        n,
        declared_num_rows,
    )
}

/// Fluent builder for synthesizing Apache Parquet files in integration tests without repeating
/// `b"PAR1"` header/offset/footer boilerplate.
pub struct ParquetFileBuilder {
    pub buf: Vec<u8>,
}

impl Default for ParquetFileBuilder {
    fn default() -> Self {
        Self::new()
    }
}

impl ParquetFileBuilder {
    pub fn new() -> Self {
        Self {
            buf: b"PAR1".to_vec(),
        }
    }

    pub fn pos(&self) -> i64 {
        self.buf.len() as i64
    }

    pub fn push_raw(&mut self, bytes: &[u8]) -> (i64, i32) {
        let off = self.pos();
        self.buf.extend_from_slice(bytes);
        (off, bytes.len() as i32)
    }

    pub fn push_page(&mut self, header: &[u8], payload: &[u8]) -> (i64, i32) {
        let off = self.pos();
        self.buf.extend_from_slice(header);
        self.buf.extend_from_slice(payload);
        (off, (header.len() + payload.len()) as i32)
    }

    pub fn push_v1_page(&mut self, payload: &[u8], num_values: i32, encoding: i32) -> (i64, i32) {
        let hdr = data_page_v1_header(
            payload.len() as i32,
            payload.len() as i32,
            num_values,
            encoding,
        );
        self.push_page(&hdr, payload)
    }

    pub fn push_v2_page(
        &mut self,
        payload: &[u8],
        num_values: i32,
        num_nulls: i32,
        encoding: i32,
        def_len: i32,
        is_compressed: Option<bool>,
    ) -> (i64, i32) {
        let hdr = data_page_v2_header(
            payload.len() as i32,
            payload.len() as i32,
            num_values,
            num_nulls,
            num_values,
            encoding,
            def_len,
            0,
            is_compressed,
        );
        self.push_page(&hdr, payload)
    }

    pub fn push_dict_page(&mut self, payload: &[u8], num_values: i32) -> (i64, i32) {
        let hdr = dict_page_header(payload.len() as i32, payload.len() as i32, num_values);
        self.push_page(&hdr, payload)
    }

    pub fn push_bloom_filter(&mut self, union_tags: [i16; 3], bitset: &[u8]) -> (i64, i32) {
        let mut bh = ThriftWriter::new();
        let mut bl = 0i16;
        bh.field_i32(&mut bl, 1, bitset.len() as i32);
        for (fid, tag) in [
            (2i16, union_tags[0]),
            (3, union_tags[1]),
            (4, union_tags[2]),
        ] {
            bh.field(&mut bl, fid, 12);
            let mut ul = 0i16;
            bh.field(&mut ul, tag, 12);
            bh.stop();
            bh.stop();
        }
        bh.stop();
        self.push_page(&bh.0, bitset)
    }

    pub fn push_offset_index(&mut self, locs: &[(i64, i32, i64)]) -> (i64, i32) {
        let bytes = encode_offset_index(locs);
        self.push_raw(&bytes)
    }

    pub fn push_column_index(
        &mut self,
        null_pages: &[bool],
        mins: &[Vec<u8>],
        maxs: &[Vec<u8>],
        boundary_order: i32,
        null_counts: Option<&[i64]>,
    ) -> (i64, i32) {
        let bytes = encode_column_index(null_pages, mins, maxs, boundary_order, null_counts);
        self.push_raw(&bytes)
    }

    pub fn finish(
        mut self,
        schema: &[ColSchema<'_>],
        row_groups: &[RowGroupSpec<'_>],
        file_num_rows: i64,
    ) -> Vec<u8> {
        finish_parquet(&mut self.buf, schema, row_groups, file_num_rows);
        self.buf
    }

    pub fn finish_single_col(
        mut self,
        schema: ColSchema<'_>,
        cc: ColChunkSpec<'_>,
        rg_total_bytes: i64,
        rg_num_rows: i64,
        file_num_rows: i64,
    ) -> Vec<u8> {
        finish_single_col_parquet(
            &mut self.buf,
            schema,
            cc,
            rg_total_bytes,
            rg_num_rows,
            file_num_rows,
        );
        self.buf
    }
}

/// Builds a single-column, single-page Parquet file with customizable schema, codec, encoding,
/// uncompressed size, payload, and optional column-chunk statistics.
#[allow(clippy::too_many_arguments)]
pub fn build_single_page_parquet(
    schema: ColSchema<'_>,
    codec: i32,
    encoding: i32,
    uncomp_size: i32,
    page_header: &[u8],
    payload: &[u8],
    num_rows: i64,
    stats: Option<ColStats<'_>>,
) -> Vec<u8> {
    let mut b = ParquetFileBuilder::new();
    let (off, total) = b.push_page(page_header, payload);
    let encs = [encoding];
    let mut cc = ColChunkSpec::plain(
        schema.name,
        schema.phys_type,
        num_rows,
        off,
        i64::from(total),
    );
    cc.encodings = &encs;
    cc.codec = codec;
    cc.total_uncompressed = i64::from(uncomp_size);
    cc.stats = stats;
    b.finish_single_col(schema, cc, i64::from(total), num_rows, num_rows)
}

/// Builds a single-column `RLE_DICTIONARY` UTF-8 Parquet file.
pub fn build_utf8_dict_parquet(
    col_name: &str,
    entries: &[&[u8]],
    data_payload: &[u8],
    num_rows: i64,
) -> Vec<u8> {
    let mut b = ParquetFileBuilder::new();
    let dict_payload = encode_plain_byte_array(entries);
    let (dict_off, _) = b.push_dict_page(&dict_payload, entries.len() as i32);
    let (data_off, _) = b.push_v1_page(data_payload, num_rows as i32, 8);
    let total = b.pos() - dict_off;
    let mut cc = ColChunkSpec::plain(col_name, 6, num_rows, data_off, total);
    cc.encodings = &[8];
    cc.file_offset = dict_off;
    cc.dict_page_offset = Some(dict_off);
    b.finish_single_col(ColSchema::utf8(col_name, 0), cc, total, num_rows, num_rows)
}

#[cfg(feature = "fmt-parquet")]
pub fn write_parquet_batch(
    path: &std::path::Path,
    names: &[&str],
    schema: &[stury::model::columnar::LogicalType],
    batch: &stury::model::columnar::VectorBatch<'static>,
) {
    use stury::formats::parquet::{ParquetBatchWriter, ParquetWriteOptions};
    use stury::model::write::FormatBatchWriter;

    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut w = ParquetBatchWriter::new(ParquetWriteOptions::default()).unwrap();
    let mut buf = Vec::new();
    w.begin(names, schema, &mut buf).unwrap();
    w.write_batch(batch, &mut buf).unwrap();
    w.finish(&mut buf).unwrap();
    std::fs::write(path, buf).unwrap();
}

#[cfg(feature = "fmt-parquet")]
pub fn read_parquet_batches_result(
    bytes: Vec<u8>,
    preds: Vec<stury::model::columnar::ScanPredicate>,
) -> Result<Vec<stury::model::columnar::OwnedBatch>, stury::formats::parquet::ParquetError> {
    use std::sync::Arc;
    use stury::host::{Executor, InlineExecutor, NeverCancel, OwnedReadAt};

    stury::formats::parquet::ParquetSource::new(
        Arc::new(OwnedReadAt::from_vec(bytes)),
        None,
        stury::formats::parquet::ParquetReadOptions {
            projection: None,
            predicates: preds,
            target_parallelism: InlineExecutor.parallelism(),
            ..Default::default()
        },
    )
    .and_then(|src| {
        stury::formats::parquet::read_parquet_batches(&src, &InlineExecutor, &NeverCancel)
    })
}

#[cfg(feature = "fmt-parquet")]
pub fn read_parquet_rows(
    bytes: Vec<u8>,
    preds: Vec<stury::model::columnar::ScanPredicate>,
) -> Vec<Vec<stury::model::columnar::ScalarValue>> {
    let batches = read_parquet_batches_result(bytes, preds).expect("read_parquet_batches");
    crate::common::columnar::collect_rows(&batches)
}
