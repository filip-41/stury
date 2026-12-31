//! Multi-version linearizability and ACID `ShadowOracle` for `.dbsty/` DST.
//!
//! Enforces all five storage invariants across live execution and simulated power-loss recovery:
//! 1. **Zero lost durable commits:** `S_rec >= S_max_durable_acked`.
//! 2. **Atomic prefix closure:** recovered state matches exact prefix `H[0..=S_rec]`.
//! 3. **Strict Snapshot Isolation & FCW:** pinned `ReadTx` snapshots remain bit-exact across
//!    concurrent writes, flushes, compactions, and VLog GC.
//! 4. **Cross-access-path bit-equivalence:** `get` == `scan_rows` == `scan_table` == SQL == index
//!    lookups == full-text search.
//! 5. **Zero space and file leaks:** `verify()` page conservation + clean durable directory.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use stury::host::{InlineExecutor, NeverCancel};
use stury::lang::sql::TableSchema;
use stury::model::columnar::{
    ColumnVector, LogicalType, OwnedBatch, ScalarValue, VariantRef, VectorBatch,
};
use stury::ops::query::{
    BatchTableSource, QueryEngine, RowLookup, ScanHint, TableSource, TextSearchHint,
};
use stury::ops::store::{
    ColumnSpec, CommitSeq, DbEngine, DbTableSource, Durability, IndexDef, IndexKind, ReadTx,
    SearchOptions, TableDef,
};

use crate::sim_vfs::SimVfs;

/// Total-order canonical key wrapper for [`ScalarValue`] (deterministic across `f64` bit patterns).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub enum CanonicalScalar {
    Null,
    Absent,
    Bool(bool),
    Int32(i32),
    Int64(i64),
    Int128(i128),
    UInt64(u64),
    Float64Bits(u64),
    Date32(i32),
    Timestamp64 {
        ticks: i64,
        tz_id: u16,
        unit_disc: u8,
    },
    Decimal128 {
        value: i128,
        precision: u8,
        scale: i8,
    },
    Utf8(String),
    Binary(Vec<u8>),
    Variant(Vec<u8>),
    List(Vec<Self>),
    Struct(Vec<(String, Self)>),
}

impl CanonicalScalar {
    #[must_use]
    pub fn from_scalar(v: &ScalarValue) -> Self {
        match v {
            ScalarValue::Null => Self::Null,
            ScalarValue::Absent => Self::Absent,
            ScalarValue::Bool(b) => Self::Bool(*b),
            ScalarValue::Int32(x) => Self::Int32(*x),
            ScalarValue::Int64(x) => Self::Int64(*x),
            ScalarValue::Int128(x) => Self::Int128(*x),
            ScalarValue::UInt64(x) => Self::UInt64(*x),
            ScalarValue::Float64(x) => Self::Float64Bits(x.to_bits()),
            ScalarValue::Date32(x) => Self::Date32(*x),
            ScalarValue::Timestamp64 { ticks, tz_id, unit } => Self::Timestamp64 {
                ticks: *ticks,
                tz_id: *tz_id,
                unit_disc: *unit as u8,
            },
            ScalarValue::Decimal128 {
                value,
                precision,
                scale,
            } => Self::Decimal128 {
                value: *value,
                precision: *precision,
                scale: *scale,
            },
            ScalarValue::Utf8(s) => Self::Utf8(s.clone()),
            ScalarValue::Binary(b) => Self::Binary(b.clone()),
            ScalarValue::Variant(b) => Self::Variant(b.clone()),
            ScalarValue::List(items) => Self::List(items.iter().map(Self::from_scalar).collect()),
            ScalarValue::Struct(fields) => Self::Struct(
                fields
                    .iter()
                    .map(|(k, val)| (String::from(k.as_ref()), Self::from_scalar(val)))
                    .collect(),
            ),
            other => Self::Utf8(format!("{other:?}")),
        }
    }
}

#[must_use]
pub fn scalar_bit_eq(a: &ScalarValue, b: &ScalarValue) -> bool {
    CanonicalScalar::from_scalar(a) == CanonicalScalar::from_scalar(b)
}

#[must_use]
pub fn row_bit_eq(a: &[ScalarValue], b: &[ScalarValue]) -> bool {
    a.len() == b.len() && a.iter().zip(b).all(|(x, y)| scalar_bit_eq(x, y))
}

fn assert_rows_bit_eq(a: &[Vec<ScalarValue>], b: &[Vec<ScalarValue>], ctx: &str) {
    assert_eq!(a.len(), b.len(), "{ctx}: len {} != {}", a.len(), b.len());
    for (idx, (x, y)) in a.iter().zip(b).enumerate() {
        assert!(row_bit_eq(x, y), "{ctx}[{idx}]: {x:?} != {y:?}");
    }
}

fn assert_rows_match_table_map(rows: &[Vec<ScalarValue>], tmodel: &TableModel, ctx: &str) {
    assert_eq!(
        rows.len(),
        tmodel.rows.len(),
        "{ctx}: count {} != expected {}",
        rows.len(),
        tmodel.rows.len()
    );
    let mut seen = BTreeSet::new();
    for row in rows {
        let pk = tmodel.extract_pk(row);
        let key = PkKey::from_scalars(&pk);
        assert!(seen.insert(key.clone()), "{ctx}: duplicate PK {pk:?}");
        let (_, exp_row) = tmodel
            .rows
            .get(&key)
            .unwrap_or_else(|| panic!("{ctx}: unexpected row PK={pk:?}"));
        assert!(
            row_bit_eq(row, exp_row),
            "{ctx}: row mismatch PK={pk:?}: actual={row:?} expected={exp_row:?}"
        );
    }
}

fn assert_rows_match_pk_set(
    got: &[Vec<ScalarValue>],
    exp: &[Vec<ScalarValue>],
    tmodel: &TableModel,
    ctx: &str,
) {
    fn to_map<'a>(
        rs: &'a [Vec<ScalarValue>],
        tmodel: &TableModel,
    ) -> BTreeMap<PkKey, &'a Vec<ScalarValue>> {
        rs.iter()
            .map(|r| (PkKey::from_scalars(&tmodel.extract_pk(r)), r))
            .collect()
    }
    let (gm, em) = (to_map(got, tmodel), to_map(exp, tmodel));
    assert_eq!(
        got.len(),
        exp.len(),
        "{ctx}: len {} != expected {}",
        got.len(),
        exp.len()
    );
    assert_eq!(
        gm.len(),
        em.len(),
        "{ctx}: unique PK count {} != {}",
        gm.len(),
        em.len()
    );
    for (k, er) in &em {
        let gr = gm
            .get(k)
            .unwrap_or_else(|| panic!("{ctx}: missed PK {k:?}"));
        assert!(
            row_bit_eq(gr, er),
            "{ctx}: row mismatch PK={k:?}: {gr:?} != {er:?}"
        );
    }
}

/// Canonical primary-key tuple used as `BTreeMap` key inside the shadow state.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct PkKey(pub Vec<CanonicalScalar>);

impl PkKey {
    #[must_use]
    pub fn from_scalars(pk: &[ScalarValue]) -> Self {
        Self(pk.iter().map(CanonicalScalar::from_scalar).collect())
    }
}

/// Flattens columnar [`OwnedBatch`]es into row vectors.
#[must_use]
pub fn flatten_owned_batches(batches: &[OwnedBatch]) -> Vec<Vec<ScalarValue>> {
    let mut rows = Vec::new();
    for b in batches {
        let row_of = |r: usize| {
            b.columns
                .iter()
                .map(|c| c.slice_row_typed_scalar(r))
                .collect()
        };
        if let Some(ref sel) = b.sel {
            rows.extend(sel.iter().map(|&r| row_of(r as usize)));
        } else {
            rows.extend((0..b.raw_len).map(row_of));
        }
    }
    rows
}

/// Atomic logical mutation tracked by [`ShadowOracle`].
#[derive(Debug, Clone)]
pub enum ModelOp {
    CreateTable {
        name: String,
        columns: Vec<ColumnSpec>,
        pk_cols: Vec<usize>,
    },
    DropTable {
        name: String,
    },
    CreateIndex {
        table: String,
        name: String,
        cols: Vec<usize>,
        kind: IndexKind,
    },
    DropIndex {
        name: String,
    },
    Put {
        table: String,
        row: Vec<ScalarValue>,
    },
    Delete {
        table: String,
        pk: Vec<ScalarValue>,
    },
}

/// Reference secondary/search index descriptor tracked per snapshot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexModel {
    pub table: String,
    pub name: String,
    pub cols: Vec<usize>,
    pub kind: IndexKind,
}

fn sec_key_canonical(v: &ScalarValue) -> CanonicalScalar {
    match v {
        ScalarValue::Float64(f) if f.is_nan() => {
            CanonicalScalar::Float64Bits(0x7FF8_0000_0000_0000)
        }
        ScalarValue::Float64(f) if *f == 0.0 => CanonicalScalar::Float64Bits(0),
        ScalarValue::Absent => CanonicalScalar::Null,
        other => CanonicalScalar::from_scalar(other),
    }
}

fn sec_tuple_eq(row: &[ScalarValue], cols: &[usize], key_vals: &[ScalarValue]) -> bool {
    cols.len() == key_vals.len()
        && cols
            .iter()
            .zip(key_vals)
            .all(|(&c, kv)| sec_key_canonical(&row[c]) == sec_key_canonical(kv))
}

fn sql_literal(v: &ScalarValue) -> Option<String> {
    match v {
        ScalarValue::Int32(n) => Some(format!("{n}")),
        ScalarValue::Int64(n) => Some(format!("{n}")),
        ScalarValue::UInt64(n) => Some(format!("{n}")),
        ScalarValue::Bool(b) => Some(if *b { "TRUE" } else { "FALSE" }.into()),
        ScalarValue::Utf8(s) => Some(format!("'{}'", s.replace('\'', "''"))),
        _ => None,
    }
}

fn oracle_tokenize(s: &str) -> Vec<String> {
    let (mut out, mut cur) = (Vec::new(), String::new());
    for ch in s.chars() {
        if ch.is_alphanumeric() {
            cur.extend(ch.to_lowercase());
        } else if !cur.is_empty() {
            if cur.len() <= 128 {
                out.push(core::mem::take(&mut cur));
            } else {
                cur.clear();
            }
        }
    }
    if !cur.is_empty() && cur.len() <= 128 {
        out.push(cur);
    }
    out
}

fn oracle_row_text(v: &ScalarValue) -> &str {
    match v {
        ScalarValue::Utf8(s) => s.as_str(),
        ScalarValue::Variant(b) => {
            if b.len() < 4 {
                return "";
            }
            let mlen = u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize;
            let Some(meta) = b.get(4..4 + mlen) else {
                return "";
            };
            match VariantRef::decode(meta, &b[4 + mlen..]) {
                Some(VariantRef::Str(s) | VariantRef::Binary(s)) => {
                    core::str::from_utf8(s).unwrap_or("")
                }
                _ => "",
            }
        }
        _ => "",
    }
}

fn oracle_bm25f_scores(
    tmodel: &TableModel,
    cols: &[usize],
    col_weights: &[u16],
    q_toks: &[String],
    req_all: bool,
) -> BTreeMap<PkKey, f64> {
    let n = tmodel.rows.len() as f64;
    if n == 0.0 || q_toks.is_empty() {
        return BTreeMap::new();
    }
    let fc = cols.len();
    let weights: Vec<f64> = if col_weights.is_empty() {
        vec![1.0; fc]
    } else {
        col_weights.iter().map(|&w| f64::from(w) / 16.0).collect()
    };
    let mut fl_sums = vec![0.0f64; fc];
    let mut dfs = vec![0u64; q_toks.len()];
    let mut doc_data = Vec::with_capacity(tmodel.rows.len());
    for (pk, (_, row)) in &tmodel.rows {
        let mut flens = vec![0.0f64; fc];
        let mut tfs = Vec::new();
        let mut seen = vec![false; q_toks.len()];
        for (fi, &ci) in cols.iter().enumerate() {
            let toks = oracle_tokenize(oracle_row_text(&row[ci]));
            flens[fi] = toks.len() as f64;
            fl_sums[fi] += flens[fi];
            for (ti, qt) in q_toks.iter().enumerate() {
                let tf = toks.iter().filter(|t| *t == qt).count() as u32;
                if tf > 0 {
                    if !core::mem::replace(&mut seen[ti], true) {
                        dfs[ti] += 1;
                    }
                    tfs.push((ti, fi, tf));
                }
            }
        }
        if !tfs.is_empty() {
            doc_data.push((pk.clone(), flens, tfs));
        }
    }
    let avg_fl: Vec<f64> = fl_sums.into_iter().map(|s| s / n).collect();
    let (k1, b) = (1.2f64, 0.75f64);
    let idfs: Vec<f64> = dfs
        .iter()
        .map(|&df| {
            let df_c = (df as f64).min(n);
            (1.0 + ((n - df_c + 0.5) / (df_c + 0.5)).max(0.0)).ln()
        })
        .collect();
    let mut out = BTreeMap::new();
    for (pk, flens, tfs) in doc_data {
        let mut eff = vec![0.0f64; q_toks.len()];
        for (ti, fi, tf) in tfs {
            let ratio = if avg_fl[fi] > 0.0 {
                flens[fi] / avg_fl[fi]
            } else {
                1.0
            };
            eff[ti] += weights[fi] * f64::from(tf) / ((1.0 - b) + b * ratio).max(1e-9);
        }
        if req_all && eff.iter().any(|&v| v <= 0.0) {
            continue;
        }
        let mut score = 0.0;
        for (&i, &t) in idfs.iter().zip(&eff) {
            if t > 0.0 {
                score += i * t / (k1 + t);
            }
        }
        if score > 0.0 {
            out.insert(pk, score);
        }
    }
    out
}

fn oracle_batch_source(tmodel: &TableModel) -> BatchTableSource {
    let schema = TableSchema::from_pairs(
        tmodel
            .columns
            .iter()
            .map(|c| (c.name.clone(), c.logical_type.clone())),
    );
    let rows: Vec<&Vec<ScalarValue>> = tmodel.rows.values().map(|(_, r)| r).collect();
    let batches = if rows.is_empty() {
        Vec::new()
    } else {
        let cols: Vec<_> = tmodel
            .columns
            .iter()
            .enumerate()
            .map(|(ci, c)| {
                let vals: Vec<_> = rows.iter().map(|r| r[ci].clone()).collect();
                ColumnVector::try_from_scalars(c.logical_type.clone(), &vals).unwrap()
            })
            .collect();
        vec![VectorBatch {
            columns: cols,
            sel: None,
            raw_len: rows.len(),
            batch_seq: 0,
            batch_sub_seq: 0,
            outlier_mask: None,
            outlier_rows: None,
        }]
    };
    BatchTableSource::new(schema, batches)
}

/// Reference table state at a single MVCC commit sequence.
#[derive(Debug, Clone)]
pub struct TableModel {
    pub columns: Vec<ColumnSpec>,
    pub pk_cols: Vec<usize>,
    pub rows: BTreeMap<PkKey, (Vec<ScalarValue>, Vec<ScalarValue>)>,
    pub touched_pks: BTreeMap<PkKey, Vec<ScalarValue>>,
}

impl TableModel {
    fn new(columns: Vec<ColumnSpec>, pk_cols: Vec<usize>) -> Self {
        Self {
            columns,
            pk_cols,
            rows: BTreeMap::new(),
            touched_pks: BTreeMap::new(),
        }
    }
    fn extract_pk(&self, row: &[ScalarValue]) -> Vec<ScalarValue> {
        self.pk_cols.iter().map(|&idx| row[idx].clone()).collect()
    }
}

/// Full materialized database state at a single commit sequence `S`.
#[derive(Debug, Clone, Default)]
pub struct DbSnapshot {
    pub seq: CommitSeq,
    pub tables: BTreeMap<String, TableModel>,
    pub indexes: BTreeMap<String, IndexModel>,
}

impl DbSnapshot {
    #[must_use]
    pub fn check_unique_put(&self, table: &str, row: &[ScalarValue]) -> Option<String> {
        let tbl = self.tables.get(table)?;
        let pk = PkKey::from_scalars(&tbl.extract_pk(row));
        for idx in self.indexes.values() {
            if idx.table != table
                || idx.kind != IndexKind::Unique
                || idx.cols.iter().any(|&c| row[c].is_null_or_absent())
            {
                continue;
            }
            let key_vals: Vec<ScalarValue> = idx.cols.iter().map(|&c| row[c].clone()).collect();
            if tbl
                .rows
                .iter()
                .any(|(opk, (_, orow))| *opk != pk && sec_tuple_eq(orow, &idx.cols, &key_vals))
            {
                return Some(idx.name.clone());
            }
        }
        None
    }

    #[must_use]
    pub fn expected_rows_by_index(
        &self,
        index_name: &str,
        key_vals: &[ScalarValue],
    ) -> Vec<Vec<ScalarValue>> {
        let (Some(idx), Some(tbl)) = (
            self.indexes.get(index_name),
            self.indexes
                .get(index_name)
                .and_then(|i| self.tables.get(&i.table)),
        ) else {
            return Vec::new();
        };
        if idx.kind == IndexKind::Unique && key_vals.iter().any(ScalarValue::is_null_or_absent) {
            return Vec::new();
        }
        tbl.rows
            .values()
            .filter(|(_, row)| sec_tuple_eq(row, &idx.cols, key_vals))
            .map(|(_, row)| row.clone())
            .collect()
    }

    fn apply_ops(&mut self, ops: &[ModelOp]) {
        for op in ops {
            match op {
                ModelOp::CreateTable {
                    name,
                    columns,
                    pk_cols,
                } => {
                    self.tables.insert(
                        name.clone(),
                        TableModel::new(columns.clone(), pk_cols.clone()),
                    );
                }
                ModelOp::DropTable { name } => {
                    self.tables.remove(name);
                    self.indexes.retain(|_, idx| idx.table != *name);
                }
                ModelOp::CreateIndex {
                    table,
                    name,
                    cols,
                    kind,
                } => {
                    assert!(
                        self.tables.contains_key(table),
                        "oracle CreateIndex references missing table `{table}`"
                    );
                    self.indexes.insert(
                        name.clone(),
                        IndexModel {
                            table: table.clone(),
                            name: name.clone(),
                            cols: cols.clone(),
                            kind: *kind,
                        },
                    );
                }
                ModelOp::DropIndex { name } => {
                    self.indexes.remove(name);
                }
                ModelOp::Put { table, row } => {
                    let tbl = self
                        .tables
                        .get_mut(table)
                        .expect("oracle Put references missing table");
                    let pk = tbl.extract_pk(row);
                    let key = PkKey::from_scalars(&pk);
                    tbl.touched_pks.insert(key.clone(), pk.clone());
                    tbl.rows.insert(key, (pk, row.clone()));
                }
                ModelOp::Delete { table, pk } => {
                    let tbl = self
                        .tables
                        .get_mut(table)
                        .expect("oracle Delete references missing table");
                    let key = PkKey::from_scalars(pk);
                    tbl.touched_pks.insert(key.clone(), pk.clone());
                    tbl.rows.remove(&key);
                }
            }
        }
    }
}

/// Multi-version ACID & Snapshot Isolation oracle tracking commit history `H[0..=m]`.
#[derive(Debug, Clone)]
pub struct ShadowOracle {
    history: Vec<DbSnapshot>,
    max_durable_acked: CommitSeq,
    staged_in_flight: Option<DbSnapshot>,
}

impl Default for ShadowOracle {
    fn default() -> Self {
        Self::new()
    }
}

impl ShadowOracle {
    #[must_use]
    pub fn new() -> Self {
        Self {
            history: vec![DbSnapshot::default()],
            max_durable_acked: 0,
            staged_in_flight: None,
        }
    }

    #[must_use]
    pub fn head_seq(&self) -> CommitSeq {
        self.history.last().map_or(0, |s| s.seq)
    }

    #[must_use]
    pub fn max_possible_recovered_seq(&self) -> CommitSeq {
        self.staged_in_flight
            .as_ref()
            .map_or_else(|| self.head_seq(), |s| s.seq)
    }

    #[must_use]
    pub fn snapshot_at(&self, seq: CommitSeq) -> &DbSnapshot {
        if let Some(ref snap) = self.staged_in_flight
            && snap.seq == seq
        {
            return snap;
        }
        &self.history[usize::try_from(seq).expect("commit_seq fits usize")]
    }

    #[must_use]
    pub fn latest_snapshot(&self) -> &DbSnapshot {
        self.snapshot_at(self.head_seq())
    }

    pub fn stage_commit(&mut self, ops: Vec<ModelOp>) {
        assert!(
            self.staged_in_flight.is_none(),
            "nested stage_commit without finishing previous staged commit"
        );
        if ops.is_empty() {
            return;
        }
        let mut next_snap = self.latest_snapshot().clone();
        next_snap.seq = self.head_seq() + 1;
        next_snap.apply_ops(&ops);
        self.staged_in_flight = Some(next_snap);
    }

    pub fn confirm_staged(&mut self, seq: CommitSeq, durability: Durability) {
        let Some(snapshot) = self.staged_in_flight.take() else {
            assert_eq!(
                seq,
                self.head_seq(),
                "empty commit should return unchanged commit_seq"
            );
            return;
        };
        assert_eq!(
            seq, snapshot.seq,
            "commit sequence gap: expected {}, got {seq}",
            snapshot.seq
        );
        if durability == Durability::Immediate {
            self.max_durable_acked = self.max_durable_acked.max(seq);
        }
        self.history.push(snapshot);
    }

    pub fn discard_staged(&mut self) {
        self.staged_in_flight = None;
    }

    pub fn mark_durable_up_to(&mut self, seq: CommitSeq) {
        self.max_durable_acked = self.max_durable_acked.max(seq.min(self.head_seq()));
    }

    /// **Invariants 1, 2, 4 on Crash Recovery.**
    pub fn verify_and_adopt_recovery(&mut self, db: &Arc<DbEngine>, ctx: &str) -> CommitSeq {
        let rec_seq = db.status().published_commit_seq;
        let min_ok = self.max_durable_acked;
        let max_ok = self.max_possible_recovered_seq();
        assert!(
            rec_seq >= min_ok,
            "[{ctx}] INVARIANT 1 VIOLATION (lost durable commit): recovered seq {rec_seq} < max_durable_acked {min_ok}"
        );
        assert!(
            rec_seq <= max_ok,
            "[{ctx}] INVARIANT 2 VIOLATION (phantom future commit): recovered seq {rec_seq} > max_possible {max_ok}"
        );
        if let Some(snapshot) = self.staged_in_flight.take()
            && rec_seq == snapshot.seq
        {
            self.history.push(snapshot);
        }
        self.history
            .truncate(usize::try_from(rec_seq + 1).expect("rec_seq fits usize"));
        self.mark_durable_up_to(rec_seq);

        let rtx = Arc::new(
            db.begin_read()
                .unwrap_or_else(|e| panic!("[{ctx}] begin_read failed after recovery: {e}")),
        );
        assert_eq!(
            rtx.read_seq(),
            rec_seq,
            "[{ctx}] ReadTx::read_seq diverged from status().published_commit_seq"
        );
        self.assert_snapshot_matches(&rtx, rec_seq, ctx);
        rec_seq
    }

    /// **Invariants 2, 3, 4 on any `ReadTx`.**
    pub fn assert_snapshot_matches(&self, rtx: &Arc<ReadTx>, expected_seq: CommitSeq, ctx: &str) {
        assert_eq!(
            rtx.read_seq(),
            expected_seq,
            "[{ctx}] ReadTx snapshot seq mismatch"
        );
        let expected = self.snapshot_at(expected_seq);

        // 1. Catalog table & index set exact match.
        let actual_names: BTreeSet<String> = rtx.tables().into_iter().map(|t| t.name).collect();
        let expected_names: BTreeSet<String> = expected.tables.keys().cloned().collect();
        assert_eq!(
            actual_names, expected_names,
            "[{ctx}] table catalog mismatch at seq={expected_seq}"
        );
        let actual_idx: BTreeSet<String> = rtx.indexes().into_iter().map(|i| i.name).collect();
        let expected_idx: BTreeSet<String> = expected.indexes.keys().cloned().collect();
        assert_eq!(
            actual_idx, expected_idx,
            "[{ctx}] index catalog mismatch at seq={expected_seq}"
        );

        // 2. Per-table cross-access-path equivalence & bit-exact content check.
        for (tname, tmodel) in &expected.tables {
            let def: TableDef = rtx
                .table_def(tname)
                .unwrap_or_else(|| {
                    panic!("[{ctx}] missing table_def({tname}) at seq={expected_seq}")
                })
                .clone();
            assert_eq!(
                def.columns, tmodel.columns,
                "[{ctx}] column spec mismatch for `{tname}` at seq={expected_seq}"
            );
            assert_eq!(
                def.pk_cols, tmodel.pk_cols,
                "[{ctx}] pk_cols mismatch for `{tname}` at seq={expected_seq}"
            );

            // Access paths A, B, C: scan_rows, full scan_table, projected scan_table.
            let scanned_rows: Vec<Vec<ScalarValue>> = rtx
                .scan_rows(tname)
                .unwrap_or_else(|e| panic!("[{ctx}] scan_rows({tname}) failed: {e}"))
                .collect();
            let batch_rows = flatten_owned_batches(
                &rtx.scan_table(tname, None, &NeverCancel)
                    .unwrap_or_else(|e| panic!("[{ctx}] scan_table({tname}) failed: {e}")),
            );
            assert_rows_bit_eq(
                &scanned_rows,
                &batch_rows,
                &format!(
                    "[{ctx}] INVARIANT 4 scan_rows vs scan_table `{tname}` seq={expected_seq}"
                ),
            );

            let proj: Vec<usize> =
                if def.columns.len() >= 2 && def.pk_cols[0] != def.columns.len() - 1 {
                    vec![def.pk_cols[0], def.columns.len() - 1]
                } else {
                    vec![0]
                };
            let proj_rows = flatten_owned_batches(
                &rtx.scan_table(tname, Some(&proj), &NeverCancel)
                    .unwrap_or_else(|e| {
                        panic!("[{ctx}] projected scan_table({tname}) failed: {e}")
                    }),
            );
            let expected_proj: Vec<Vec<ScalarValue>> = scanned_rows
                .iter()
                .map(|r| proj.iter().map(|&c| r[c].clone()).collect())
                .collect();
            assert_rows_bit_eq(
                &proj_rows,
                &expected_proj,
                &format!("[{ctx}] INVARIANT 4 projected scan_table `{tname}`"),
            );
            assert_rows_match_table_map(
                &scanned_rows,
                tmodel,
                &format!("[{ctx}] INVARIANT 2/3 scan_rows `{tname}` seq={expected_seq}"),
            );

            // Access path D: ReadTx::get for every live AND historically touched PK.
            for (key, pk) in &tmodel.touched_pks {
                let got = rtx
                    .get(tname, pk)
                    .unwrap_or_else(|e| panic!("[{ctx}] get({tname}, {pk:?}) failed: {e}"));
                match (got, tmodel.rows.get(key)) {
                    (Some(actual_row), Some((_, exp_row))) => assert!(
                        row_bit_eq(&actual_row, exp_row),
                        "[{ctx}] INVARIANT 4 get({tname}, {pk:?}) mismatch at seq={expected_seq}: {actual_row:?} != {exp_row:?}"
                    ),
                    (None, None) => {}
                    (actual, expected_opt) => panic!(
                        "[{ctx}] INVARIANT 4 get({tname}, {pk:?}) presence mismatch: {actual:?} vs {expected_opt:?}"
                    ),
                }
            }

            // Access path E: DbTableSource + QueryEngine SQL parity (`COUNT(*)`, `SELECT *`, `RowLookup`).
            let src = Arc::new(
                DbTableSource::from_read_tx(Arc::clone(rtx), tname)
                    .unwrap_or_else(|e| panic!("[{ctx}] DbTableSource({tname}) failed: {e}")),
            );
            let qe = QueryEngine::new().with_table(tname, Arc::clone(&src) as Arc<dyn TableSource>);
            let cnt_rows = qe
                .query_sql_serial(&format!("SELECT COUNT(*) FROM {tname}"))
                .unwrap_or_else(|e| panic!("[{ctx}] SQL COUNT(*) `{tname}` failed: {e}"))
                .rows();
            assert_eq!(
                cnt_rows,
                vec![vec![ScalarValue::Int64(tmodel.rows.len() as i64)]],
                "[{ctx}] INVARIANT 4 SQL COUNT(*) mismatch for `{tname}` at seq={expected_seq}"
            );
            let sql_rows = qe
                .query_sql_serial(&format!("SELECT * FROM {tname}"))
                .unwrap_or_else(|e| panic!("[{ctx}] SQL SELECT * `{tname}` failed: {e}"))
                .rows();
            assert_rows_match_table_map(
                &sql_rows,
                tmodel,
                &format!("[{ctx}] INVARIANT 4 SQL SELECT * `{tname}` seq={expected_seq}"),
            );

            if def.pk_cols.len() == 1 {
                let pk_col = def.pk_cols[0];
                for (key, pk) in tmodel.touched_pks.iter().take(8) {
                    if pk[0].is_null_or_absent()
                        || matches!(pk[0], ScalarValue::Float64(f) if f.is_nan())
                    {
                        continue;
                    }
                    let lrows = flatten_owned_batches(
                        &src.lookup_rows(pk_col, &pk[0], None, &NeverCancel)
                            .unwrap_or_else(|e| panic!("[{ctx}] RowLookup({tname}) failed: {e}")),
                    );
                    match tmodel.rows.get(key) {
                        Some((_, exp_row)) => {
                            assert_eq!(lrows.len(), 1, "[{ctx}] RowLookup expected 1 row");
                            assert!(row_bit_eq(&lrows[0], exp_row));
                        }
                        None => assert!(lrows.is_empty(), "[{ctx}] RowLookup expected 0 rows"),
                    }
                }
            }

            // Access path F: Secondary index parity (`get_by_index`, `RowLookup`, SQL `WHERE`).
            for idx in expected.indexes.values() {
                if idx.table != *tname
                    || !matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary)
                {
                    continue;
                }
                let mut probe_keys = Vec::new();
                let mut seen_probes = BTreeSet::new();
                for (_, row) in tmodel.rows.values() {
                    let kv: Vec<ScalarValue> = idx.cols.iter().map(|&c| row[c].clone()).collect();
                    let ck: Vec<CanonicalScalar> = kv.iter().map(sec_key_canonical).collect();
                    if seen_probes.insert(ck) {
                        probe_keys.push(kv);
                        if probe_keys.len() >= 12 {
                            break;
                        }
                    }
                }
                probe_keys.push(
                    idx.cols
                        .iter()
                        .map(|&c| match def.columns[c].logical_type.unwrap_dict() {
                            LogicalType::Int64 => ScalarValue::Int64(-999_999_999),
                            LogicalType::Utf8 => {
                                ScalarValue::Utf8(String::from("__dbsty_absent_probe__"))
                            }
                            LogicalType::Float64 => ScalarValue::Float64(-999_999.25),
                            _ => ScalarValue::Null,
                        })
                        .collect(),
                );
                for key_vals in &probe_keys {
                    let exp_rows = expected.expected_rows_by_index(&idx.name, key_vals);
                    let got_rows =
                        rtx.get_by_index(tname, &idx.name, key_vals)
                            .unwrap_or_else(|e| {
                                panic!("[{ctx}] get_by_index({tname}, {}) failed: {e}", idx.name)
                            });
                    assert_rows_match_pk_set(
                        &got_rows,
                        &exp_rows,
                        tmodel,
                        &format!(
                            "[{ctx}] INVARIANT 4 get_by_index({}, {key_vals:?})",
                            idx.name
                        ),
                    );
                    if idx.cols.len() == 1
                        && !key_vals[0].is_null_or_absent()
                        && !matches!(key_vals[0], ScalarValue::Float64(f) if f.is_nan())
                    {
                        let lrows = flatten_owned_batches(
                            &src.lookup_rows(idx.cols[0], &key_vals[0], None, &NeverCancel)
                                .unwrap_or_else(|e| {
                                    panic!(
                                        "[{ctx}] sec RowLookup({tname}, {}) failed: {e}",
                                        idx.name
                                    )
                                }),
                        );
                        assert_eq!(
                            lrows.len(),
                            exp_rows.len(),
                            "[{ctx}] INVARIANT 4 sec RowLookup({}, {key_vals:?}) len mismatch",
                            idx.name
                        );
                    }
                    let lits: Option<Vec<String>> = idx
                        .cols
                        .iter()
                        .zip(key_vals)
                        .map(|(&c, v)| {
                            Some(format!("{} = {}", def.columns[c].name, sql_literal(v)?))
                        })
                        .collect();
                    if let Some(conds) = lits {
                        let sql = format!("SELECT * FROM {tname} WHERE {}", conds.join(" AND "));
                        let qrows = qe
                            .query_sql_serial(&sql)
                            .unwrap_or_else(|e| panic!("[{ctx}] SQL `{sql}` failed: {e}"))
                            .rows();
                        assert_eq!(
                            qrows.len(),
                            exp_rows.len(),
                            "[{ctx}] INVARIANT 4 SQL `{sql}` len mismatch"
                        );
                    }
                }
            }

            // Access path G: Search index parity (`search`, `search_source`, SQL pushdown, Regex).
            let search_idxs: Vec<_> = expected
                .indexes
                .values()
                .filter(|i| i.table == *tname && i.kind == IndexKind::Search)
                .collect();
            if !search_idxs.is_empty() {
                let ref_qe = QueryEngine::new().with_table(
                    tname,
                    Arc::new(oracle_batch_source(tmodel)) as Arc<dyn TableSource>,
                );
                let assert_sql_eq = |sql: &str| {
                    let got = qe
                        .query_sql_serial(sql)
                        .unwrap_or_else(|e| panic!("[{ctx}] indexed SQL `{sql}` failed: {e}"))
                        .rows();
                    let exp = ref_qe
                        .query_sql_serial(sql)
                        .unwrap_or_else(|e| panic!("[{ctx}] oracle SQL `{sql}` failed: {e}"))
                        .rows();
                    assert_rows_match_pk_set(
                        &got,
                        &exp,
                        tmodel,
                        &format!("[{ctx}] INVARIANT 4 SQL `{sql}` seq={expected_seq}"),
                    );
                };
                for idx in search_idxs {
                    let mut sample_toks = Vec::new();
                    'collect_toks: for (_, row) in tmodel.rows.values() {
                        for &c in &idx.cols {
                            for tok in oracle_tokenize(oracle_row_text(&row[c])) {
                                if !sample_toks.contains(&tok) {
                                    sample_toks.push(tok);
                                }
                                if sample_toks.len() >= 4 {
                                    break 'collect_toks;
                                }
                            }
                        }
                    }
                    let mut queries = vec![String::from("__dbsty_absent_tok__")];
                    if let Some(t0) = sample_toks.first() {
                        queries.push(t0.clone());
                    }
                    if sample_toks.len() >= 2 {
                        queries.push(format!("{} {}", sample_toks[0], sample_toks[1]));
                    }
                    let col_weights = rtx
                        .table_indexes(def.table_id)
                        .into_iter()
                        .find(|i: &IndexDef| i.name == idx.name)
                        .map(|i| i.col_weights)
                        .unwrap_or_default();
                    for q in &queries {
                        let q_toks_vec: Vec<String> = oracle_tokenize(q)
                            .into_iter()
                            .collect::<BTreeSet<_>>()
                            .into_iter()
                            .collect();
                        for req_all in [false, true] {
                            #[allow(clippy::field_reassign_with_default)]
                            let sopts = {
                                let mut o = SearchOptions::default();
                                o.require_all_terms = req_all;
                                o
                            };
                            let hits =
                                rtx.search(tname, &idx.name, q, &sopts).unwrap_or_else(|e| {
                                    panic!("[{ctx}] search({}, `{q}`) failed: {e}", idx.name)
                                });
                            let exp_scores = oracle_bm25f_scores(
                                tmodel,
                                &idx.cols,
                                &col_weights,
                                &q_toks_vec,
                                req_all,
                            );
                            let exp_pks: BTreeSet<PkKey> = exp_scores.keys().cloned().collect();
                            let got_pks: BTreeSet<PkKey> =
                                hits.iter().map(|h| PkKey::from_scalars(&h.pk)).collect();
                            assert_eq!(
                                got_pks, exp_pks,
                                "[{ctx}] INVARIANT 4 search({}, `{q}`, all={req_all}) PK set mismatch",
                                idx.name
                            );
                            for w in hits.windows(2) {
                                assert!(
                                    w[0].score > 0.0
                                        && w[1].score > 0.0
                                        && w[0].score >= w[1].score,
                                    "[{ctx}] search score ordering broken"
                                );
                                if (w[0].score - w[1].score).abs() == 0.0 {
                                    assert!(
                                        PkKey::from_scalars(&w[0].pk)
                                            < PkKey::from_scalars(&w[1].pk),
                                        "[{ctx}] search tie-break (score DESC, pk ASC) broken"
                                    );
                                }
                            }
                            for h in &hits {
                                let k = PkKey::from_scalars(&h.pk);
                                assert!(row_bit_eq(&h.row, &tmodel.rows[&k].1));
                                let exp_s = exp_scores[&k];
                                assert!(
                                    (h.score - exp_s).abs() <= exp_s * 0.15 + 1e-5,
                                    "[{ctx}] BM25F score parity mismatch for pk={k:?}: got={} exp={exp_s}",
                                    h.score
                                );
                            }
                        }
                        let ssrc = rtx
                            .search_source(tname, &idx.name, q, &SearchOptions::default())
                            .unwrap_or_else(|e| panic!("[{ctx}] search_source failed: {e}"));
                        let srows = QueryEngine::new()
                            .with_table("hits", Arc::new(ssrc) as Arc<dyn TableSource>)
                            .query_sql_serial("SELECT * FROM hits")
                            .unwrap()
                            .rows();
                        let hits = rtx
                            .search(tname, &idx.name, q, &SearchOptions::default())
                            .unwrap();
                        assert_eq!(srows.len(), hits.len());
                    }
                    let col0 = &def.columns[idx.cols[0]];
                    if matches!(
                        col0.logical_type.unwrap_dict(),
                        LogicalType::Utf8 | LogicalType::Variant
                    ) {
                        let cn = &col0.name;
                        let probe = sample_toks
                            .first()
                            .map_or("xyz", String::as_str)
                            .replace('\'', "''");
                        for sql in [
                            format!("SELECT * FROM {tname} WHERE search({cn}, '{probe}')"),
                            format!("SELECT * FROM {tname} WHERE {cn} LIKE '%{probe}%'"),
                            format!(
                                "SELECT * FROM {tname} WHERE {cn} ILIKE '%{}%'",
                                probe.to_uppercase()
                            ),
                            format!("SELECT * FROM {tname} WHERE contains({cn}, '{probe}')"),
                            format!(
                                "SELECT * FROM {tname} WHERE search({cn}, '__dbsty_absent_tok__')"
                            ),
                        ] {
                            assert_sql_eq(&sql);
                        }
                        for (pat, ci) in [
                            (probe.clone(), false),
                            (format!("{probe}|__dbsty_alt_tok__"), false),
                            (format!("(?i){}", probe.to_uppercase()), true),
                            (format!("zzzz{{x|{probe}}}"), false),
                        ] {
                            let mut re_hint = ScanHint::default();
                            re_hint
                                .text_hints
                                .push((idx.cols[0], TextSearchHint::Regex(pat.clone())));
                            let msrc = src
                                .open_source_with_hint(
                                    None,
                                    &[],
                                    None,
                                    None,
                                    &re_hint,
                                    &InlineExecutor,
                                    &NeverCancel,
                                )
                                .unwrap();
                            let mut cur = msrc.new_cursor();
                            let mut re_pks = BTreeSet::new();
                            let mut b = OwnedBatch::new_with_schema(&[], 0);
                            while cur.next_batch(&mut b, &NeverCancel).unwrap() {
                                for r in flatten_owned_batches(core::slice::from_ref(&b)) {
                                    re_pks.insert(PkKey::from_scalars(&tmodel.extract_pk(&r)));
                                }
                            }
                            let needle = if ci {
                                probe.to_lowercase()
                            } else {
                                probe.clone()
                            };
                            for (k, (_, r)) in &tmodel.rows {
                                let txt = oracle_row_text(&r[idx.cols[0]]);
                                let matches = if ci {
                                    txt.to_lowercase().contains(&needle)
                                } else {
                                    txt.contains(&needle)
                                };
                                assert!(
                                    !matches || re_pks.contains(k),
                                    "[{ctx}] INVARIANT 4 TextSearchHint::Regex(`{pat}`) missed PK {k:?}"
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    /// **Invariant 5 (Zero space and file leaks).**
    pub fn assert_zero_leaks(
        db: &DbEngine,
        vfs: &SimVfs,
        require_clean_directory: bool,
        ctx: &str,
    ) {
        let rep = db
            .verify()
            .unwrap_or_else(|e| panic!("[{ctx}] INVARIANT 5 verify() failed: {e}"));
        let st = db.status();
        assert_eq!(
            rep.verified_index_pages + rep.free_index_pages,
            st.index_allocated_pages,
            "[{ctx}] INVARIANT 5 page leak: verified={} + free={} != allocated={}",
            rep.verified_index_pages,
            rep.free_index_pages,
            st.index_allocated_pages
        );
        assert_eq!(rep.live_tables, st.tables.len(), "[{ctx}] live_tables");
        assert_eq!(
            rep.verified_sty_segments, st.live_sty_segments,
            "[{ctx}] verified_sty_segments"
        );
        assert_eq!(
            rep.verified_sidx_segments, st.live_sidx_segments,
            "[{ctx}] verified_sidx_segments"
        );
        assert_eq!(
            rep.verified_vlog_segments, st.live_vlog_segments,
            "[{ctx}] verified_vlog_segments"
        );

        if require_clean_directory {
            let durable = vfs.durable_file_names();
            let specs: &[(&str, &str, usize)] = &[
                ("MANIFEST-", ".mnf", 1),
                ("INDEX-", ".idx", 1),
                ("WAL-", ".wal", st.live_wal_segments),
                ("SEG-", ".sty", rep.verified_sty_segments),
                ("SRCH-", ".sidx", rep.verified_sidx_segments),
                ("VLOG-", ".vlg", rep.verified_vlog_segments),
            ];
            let mut counts = [0usize; 6];
            for name in &durable {
                if matches!(name.as_str(), "LOCK" | "GC.lock" | "CURRENT") {
                    continue;
                }
                let Some(idx) = specs
                    .iter()
                    .position(|(p, s, _)| name.starts_with(p) && name.ends_with(s))
                else {
                    panic!(
                        "[{ctx}] INVARIANT 5 unexpected orphan file `{name}` in durable dir: {durable:?}"
                    );
                };
                counts[idx] += 1;
            }
            for ((pfx, _, expected), &actual) in specs.iter().zip(&counts) {
                assert_eq!(
                    actual, *expected,
                    "[{ctx}] INVARIANT 5 durable {pfx}* count {actual} != expected {expected} ({durable:?})"
                );
            }
        }
    }
}
