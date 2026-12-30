//! Snapshot-isolation [`ReadTx`]: point reads, secondary-index lookups, table scans, `.sidx`
//! BM25F full-text search, and `query-core` text-prefiltered / delta streaming bridges.

use super::*;

#[derive(Clone)]
pub(crate) enum RowSrc {
    Inline(Vec<u8>),
    VLog(VLogPtr),
    Sty(SegmentId, u32),
    Delete,
}
pub(super) fn leaf_to_src(lv: LeafValue) -> Result<RowSrc, DbError> {
    if lv.op_kind == ROW_OP_DELETE || lv.storage_tier == STORAGE_TIER_TOMBSTONE {
        Ok(RowSrc::Delete)
    } else if lv.storage_tier == STORAGE_TIER_STY_SEG {
        Ok(RowSrc::Sty(lv.segment_id, lv.row_ordinal))
    } else if lv.storage_tier == STORAGE_TIER_VLOG_INLINE {
        Ok(RowSrc::VLog(
            lv.vlog_ptr
                .ok_or(DbError::CorruptIndex("missing VLogPtr"))?,
        ))
    } else {
        Err(DbError::CorruptIndex("unknown LeafValue tier"))
    }
}

pub(crate) struct StyDeltaPlan {
    pub shadowed_by_seg: BTreeMap<SegmentId, Vec<u32>>,
    pub mem_live: Vec<(Vec<u8>, RowSrc)>,
}

pub(super) struct PublishedView {
    pub(super) pub_seq: CommitSeq,
    pub(super) roots: CowRoots,
    pub(super) page_size_exp: u8,
    pub(super) next_table_id: TableId,
    pub(super) next_index_id: IndexId,
    #[cfg(feature = "query-core")]
    pub(super) live_rows: u64,
    pub(super) index_cache: Arc<IdxPageCache>,
    pub(super) idx_epoch: Arc<IdxHotEpoch>,
    pub(super) mem_layers: Vec<Arc<BTreeMap<Vec<u8>, MemEntry>>>,
    pub(super) mem_sec_layers: Vec<Arc<BTreeMap<Vec<u8>, Vec<u8>>>>,
    pub(super) mem_search: BTreeMap<IndexId, Arc<MemSearchDelta>>,
    pub(super) mem_search_seq: CommitSeq,
    pub(super) tables: BTreeMap<TableId, Versioned<TableDef>>,
    pub(super) tables_list: Box<[Versioned<TableDef>]>,
    pub(super) indexes: BTreeMap<IndexId, Versioned<IndexDef>>,
    pub(super) segments: BTreeMap<SegmentId, StySegmentMeta>,
    pub(super) sidx_segments: BTreeMap<SegmentId, SidxSegmentMeta>,
    pub(super) sty_readers: BTreeMap<SegmentId, StyEntry>,
    pub(super) sty_list: Box<[(SegmentId, StyEntry)]>,
    pub(super) sidx_readers: BTreeMap<SegmentId, Arc<SidxReader>>,
    pub(super) vlog_readers: BTreeMap<SegmentId, Arc<dyn ReadAt>>,
    pub(super) vlog_tables: BTreeSet<TableId>,
    pub(super) vlog_tables_unknown: bool,
}

impl PublishedView {
    pub(super) fn ctx<'a>(&'a self, vfs: &'a dyn StoreVfs) -> StoreRead<'a> {
        StoreRead {
            vfs,
            idx: self.index_cache.as_ref(),
            idx_epoch: Some(self.idx_epoch.as_ref()),
            exp: self.page_size_exp,
            roots: self.roots,
            sty: &self.sty_readers,
            vlogs: &self.vlog_readers,
        }
    }
    #[inline]
    pub(super) fn table_by_name(&self, name: &str, seq: CommitSeq) -> Option<&TableDef> {
        for vt in &self.tables_list {
            if vt.visible_at(seq) && vt.def.name == name {
                return Some(&vt.def);
            }
        }
        None
    }
    #[inline]
    pub(super) fn get_sty_cached(&self, sid: SegmentId) -> Option<&StyEntry> {
        let list = &self.sty_list;
        if list.len() == 1 {
            let e = &list[0];
            return (e.0 == sid).then_some(&e.1);
        }
        list.binary_search_by_key(&sid, |&(id, _)| id)
            .ok()
            .map(|i| &list[i].1)
    }
    #[inline]
    pub(super) fn table_may_have_vlogs(&self, tid: TableId) -> bool {
        !self.vlog_readers.is_empty()
            && (self.vlog_tables_unknown || self.vlog_tables.contains(&tid))
    }
    fn table_has_mem_entries(&self, tid: TableId, read_seq: CommitSeq) -> bool {
        self.mem_layers.iter().any(|l| {
            prefix_range(l, &tid.to_be_bytes())
                .any(|(mk, _)| split_mvcc_key(mk).is_ok_and(|(_, s)| s <= read_seq))
        })
    }
    fn single_clean_sty(&self, tid: TableId, read_seq: CommitSeq) -> Option<&StySegmentMeta> {
        if self.mem_search_seq != read_seq
            || self.table_may_have_vlogs(tid)
            || self.table_has_mem_entries(tid, read_seq)
        {
            return None;
        }
        let mut it = self.segments.values().filter(|s| s.table_id == tid);
        let seg = it.next()?;
        (it.next().is_none()
            && seg.max_seq <= read_seq
            && seg.deleted_bitmap.iter().all(|&b| b == 0))
        .then_some(seg)
    }
    fn can_stream_sty_delta(&self, tid: TableId, read_seq: CommitSeq) -> bool {
        if self.mem_search_seq != read_seq || self.table_may_have_vlogs(tid) {
            return false;
        }
        let mut any = false;
        for s in self.segments.values().filter(|s| s.table_id == tid) {
            if s.max_seq > read_seq {
                return false;
            }
            any = true;
        }
        any
    }
    fn collect_sty_delta(
        &self,
        tid: TableId,
        read_seq: CommitSeq,
        cancel: &dyn CancelToken,
    ) -> Result<StyDeltaPlan, DbError> {
        let mut latest = BTreeMap::new();
        merge_mem_layers(
            &mut latest,
            self.mem_layers.iter().map(Arc::as_ref),
            &tid.to_be_bytes(),
            read_seq,
            cancel,
            MemEntry::to_row_src,
        )?;
        let (mut shadowed_by_seg, mut mem_live) =
            (BTreeMap::<SegmentId, Vec<u32>>::new(), Vec::new());
        let pk_root = self.roots.root(PageDomain::Pk.root_index());
        for (uk, (_, src)) in latest {
            ensure!(!cancel.is_cancelled(), DbError::Cancelled);
            if pk_root.0 != 0
                && let Some((_, raw)) = seek_mvcc_cached(
                    self.index_cache.as_ref(),
                    PageDomain::Pk,
                    pk_root,
                    &uk,
                    read_seq,
                )?
                && let RowSrc::Sty(sid, ord) = leaf_to_src(LeafValue::decode(&raw)?)?
            {
                shadowed_by_seg.entry(sid).or_default().push(ord);
            }
            if !matches!(src, RowSrc::Delete) {
                mem_live.push((uk, src));
            }
        }
        Ok(StyDeltaPlan {
            shadowed_by_seg,
            mem_live,
        })
    }
    fn visible_sources(
        &self,
        vfs: &dyn StoreVfs,
        tid: TableId,
        seq: CommitSeq,
        cancel: &dyn CancelToken,
    ) -> Result<BTreeMap<Vec<u8>, (CommitSeq, RowSrc)>, DbError> {
        self.ctx(vfs).merge_prefix(
            PageDomain::Pk,
            self.mem_layers.iter().map(Arc::as_ref),
            &tid.to_be_bytes(),
            seq,
            cancel,
            |v| leaf_to_src(LeafValue::decode(&v)?),
            MemEntry::to_row_src,
        )
    }
    fn materialize_batches(
        &self,
        vfs: &dyn StoreVfs,
        def: &TableDef,
        surviving: Vec<(Vec<u8>, RowSrc)>,
        proj: &[usize],
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        if surviving.is_empty() {
            return Ok(Vec::new());
        }
        let rows: Vec<_> = self
            .ctx(vfs)
            .materialize_sources(def, surviving, proj, cancel)?
            .into_iter()
            .map(|(_, r)| r)
            .collect();
        let schema: Vec<_> = proj
            .iter()
            .map(|&c| def.columns[c].logical_type.clone())
            .collect();
        rows_to_batches(&rows, &schema)
    }
    pub(super) fn collect_visible_rows_with_pks(
        &self,
        vfs: &dyn StoreVfs,
        def: &TableDef,
        read_seq: CommitSeq,
        projection: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<PkRow>, DbError> {
        self.ctx(vfs).collect_rows(
            self.mem_layers.iter().map(Arc::as_ref),
            def,
            read_seq,
            projection,
            cancel,
        )
    }
}

/// Ranked full-text search hit returned by [`ReadTx::search`].
#[derive(Debug, Clone, PartialEq)]
pub struct SearchHit {
    /// Primary-key scalar values of the matched row.
    pub pk: Vec<ScalarValue>,
    /// Full row values in table column order.
    pub row: Vec<ScalarValue>,
    /// BM25F relevance score (`> 0.0`).
    pub score: f64,
}

fn make_search_hit(def: &TableDef, row: Vec<ScalarValue>, score: f64) -> SearchHit {
    SearchHit {
        pk: def.pk_cols.iter().map(|&c| row[c].clone()).collect(),
        row,
        score,
    }
}

fn sidx_avg_fl(sr: &SidxReader, fc: usize) -> Result<Vec<f64>, DbError> {
    let avg_dls = sr.avg_dl_x16()?;
    ensure!(
        avg_dls.len() == fc,
        DbError::CorruptSearch("sidx field_count mismatch")
    );
    Ok(avg_dls.into_iter().map(|a| f64::from(a) / 16.0).collect())
}

/// Iterator over visible rows returned by [`ReadTx::scan_rows`] in primary-key order.
pub struct RowIter {
    rows: alloc::vec::IntoIter<Vec<ScalarValue>>,
}
impl RowIter {
    /// Returns the remaining number of rows in this iterator.
    #[inline]
    #[must_use]
    pub fn len(&self) -> usize {
        self.rows.len()
    }
    /// Returns `true` if no rows remain.
    #[inline]
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.rows.len() == 0
    }
}
impl Iterator for RowIter {
    type Item = Vec<ScalarValue>;
    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        self.rows.next()
    }
    #[inline]
    fn size_hint(&self) -> (usize, Option<usize>) {
        self.rows.size_hint()
    }
}
impl ExactSizeIterator for RowIter {}

#[cfg(feature = "query-core")]
pub(crate) enum SearchFilterOp {
    Trigram(TrigramQuery),
    FullText {
        query: String,
        col_name: Option<String>,
    },
}
#[cfg(feature = "query-core")]
impl SearchFilterOp {
    fn eval_sidx(&self, sr: &SidxReader) -> Result<CandidateDocs, DbError> {
        Ok(match self {
            Self::Trigram(tq) => sr.eval_trigram(tq)?,
            Self::FullText { query, col_name } => {
                CandidateDocs::Docs(sr.eval_col_fulltext_and(query, col_name.as_deref())?)
            }
        })
    }
    fn eval_mem(&self, d: &MemSearchDelta) -> MemTrigramResult {
        match self {
            Self::Trigram(tq) => d.eval_trigram(tq),
            Self::FullText { query, .. } => MemTrigramResult::Keys(
                d.eval_terms(&tokenize_unique(query), true)
                    .into_iter()
                    .map(|c| c.key)
                    .collect(),
            ),
        }
    }
}

/// Lock-free Snapshot Isolation read transaction pinned at a fixed [`CommitSeq`].
pub struct ReadTx {
    engine: Arc<DbEngine>,
    slot_idx: usize,
    read_seq: CommitSeq,
    view: Arc<PublishedView>,
}
impl ReadTx {
    /// Returns the MVCC commit sequence pinned by this snapshot.
    #[must_use]
    pub const fn read_seq(&self) -> CommitSeq {
        self.read_seq
    }
    /// Alias for [`Self::read_seq`].
    #[must_use]
    pub const fn snapshot_seq(&self) -> CommitSeq {
        self.read_seq
    }
    /// Looks up a table schema visible at this snapshot's commit sequence.
    #[must_use]
    pub fn table_def(&self, name: &str) -> Option<TableDef> {
        self.view.table_by_name(name, self.read_seq).cloned()
    }
    /// Lists all tables visible at this snapshot's commit sequence.
    #[must_use]
    pub fn tables(&self) -> Vec<TableDef> {
        vis(&self.view.tables, self.read_seq).cloned().collect()
    }
    /// Lists all secondary and search indexes visible at this snapshot's commit sequence.
    #[must_use]
    pub fn indexes(&self) -> Vec<IndexDef> {
        vis(&self.view.indexes, self.read_seq).cloned().collect()
    }
    /// Lists all indexes belonging to `table_id` visible at this snapshot's commit sequence.
    #[must_use]
    pub fn table_indexes(&self, table_id: TableId) -> Vec<IndexDef> {
        vis(&self.view.indexes, self.read_seq)
            .filter(|i| i.table_id == table_id)
            .cloned()
            .collect()
    }
    #[inline]
    fn table_req(&self, name: &str) -> Result<&TableDef, DbError> {
        self.view
            .table_by_name(name, self.read_seq)
            .ok_or_else(|| table_not_found(name))
    }
    fn index_req(&self, table_id: TableId, name: &str) -> Result<&IndexDef, DbError> {
        vis(&self.view.indexes, self.read_seq)
            .find(|i| i.name == name && i.table_id == table_id)
            .ok_or_else(|| DbError::NotFound(String::from(name)))
    }

    /// Point-fetches a single row by primary key at this snapshot's commit sequence.
    pub fn get(
        &self,
        table: &str,
        pk: &[ScalarValue],
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        self.get_projected(table, pk, None)
    }
    /// Resolves all visible rows in `table` matching `key_vals` on secondary index `index_name`.
    pub fn get_by_index(
        &self,
        table: &str,
        index_name: &str,
        key_vals: &[ScalarValue],
    ) -> Result<Vec<Vec<ScalarValue>>, DbError> {
        self.get_by_index_projected(table, index_name, key_vals, None)
    }
    pub(crate) fn get_by_index_projected(
        &self,
        table: &str,
        index_name: &str,
        key_vals: &[ScalarValue],
        proj: Option<&[usize]>,
    ) -> Result<Vec<Vec<ScalarValue>>, DbError> {
        let def = self.table_req(table)?;
        let idx = self.index_req(def.table_id, index_name)?;
        ensure!(
            matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary),
            DbError::InvalidArgument("get_by_index requires Unique or Secondary index")
        );
        ensure!(
            key_vals.len() == idx.cols.len(),
            DbError::SchemaMismatch(format!(
                "index key len {} != {}",
                key_vals.len(),
                idx.cols.len()
            ))
        );
        for (&ci, val) in idx.cols.iter().zip(key_vals) {
            validate_scalar_against_col(val, &def.columns[ci], false)?;
        }
        if idx.kind == IndexKind::Unique && key_vals.iter().any(ScalarValue::is_null_or_absent) {
            return Ok(Vec::new());
        }
        let mut pfx = Vec::new();
        encode_pk_key(idx.index_id, key_vals, &mut pfx)?;
        let ctx = self.view.ctx(self.engine.vfs.as_ref());
        let pks: Vec<Vec<u8>> = if idx.kind == IndexKind::Unique {
            ctx.resolve_sec_unique(&self.view.mem_sec_layers, &pfx, self.read_seq)?
                .into_iter()
                .collect()
        } else {
            ctx.merge_prefix(
                PageDomain::SecIdx,
                self.view.mem_sec_layers.iter().map(Arc::as_ref),
                &pfx,
                self.read_seq,
                &NeverCancel,
                Ok,
                Clone::clone,
            )?
            .into_values()
            .filter_map(|(_, v)| {
                decode_sec_leaf(&v)
                    .map(|o| o.map(<[u8]>::to_vec))
                    .transpose()
            })
            .collect::<Result<_, _>>()?
        };
        if pks.is_empty() {
            return Ok(Vec::new());
        }
        if pks.len() == 1 {
            return Ok(ctx
                .get_row(
                    &self.view.mem_layers,
                    &def.columns,
                    &pks[0],
                    self.read_seq,
                    proj,
                )?
                .into_iter()
                .collect());
        }
        let mut surviving = Vec::with_capacity(pks.len());
        for pk in pks {
            let m = lookup_mvcc_layers(&self.view.mem_layers, &pk, self.read_seq)?;
            if let Some(src) = ctx.resolve_pk(m, &pk, self.read_seq)?
                && !matches!(src, RowSrc::Delete)
            {
                surviving.push((pk, src));
            }
        }
        if proj.is_some_and(<[usize]>::is_empty) {
            return Ok(vec![Vec::new(); surviving.len()]);
        }
        let proj_vec = resolve_proj(def, proj)?;
        Ok(ctx
            .materialize_sources(def, surviving, &proj_vec, &NeverCancel)?
            .into_iter()
            .map(|(_, r)| r)
            .collect())
    }
    /// Point-fetches selected columns of a single row by primary key at this snapshot's commit sequence.
    #[inline]
    pub fn get_projected(
        &self,
        table: &str,
        pk: &[ScalarValue],
        proj: Option<&[usize]>,
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        let def = self.table_req(table)?;
        if pk.len() != def.pk_cols.len() {
            return Err(pk_len_mismatch(pk.len(), def.pk_cols.len()));
        }
        if let [ScalarValue::Int64(v)] = *pk
            && *def.columns[def.pk_cols[0]].logical_type.unwrap_dict() == LogicalType::Int64
        {
            let probe = encode_i64_pk_probe(def.table_id, v, self.read_seq);
            return self.get_by_encoded_pk(def, &probe[..13], &probe, proj);
        }
        for (&ci, val) in def.pk_cols.iter().zip(pk) {
            validate_scalar_against_col(val, &def.columns[ci], false)?;
        }
        self.get_projected_general(def, pk, proj)
    }

    #[inline(never)]
    fn get_projected_general(
        &self,
        def: &TableDef,
        pk: &[ScalarValue],
        proj: Option<&[usize]>,
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        let mut stack_buf = [0u8; 72];
        if let Some(uk_len) =
            encode_pk_probe_inline(def.table_id, pk, self.read_seq, &mut stack_buf)?
        {
            return self.get_by_encoded_pk(
                def,
                &stack_buf[..uk_len],
                &stack_buf[..uk_len + 8],
                proj,
            );
        }
        let mut heap_uk = Vec::new();
        encode_pk_key(def.table_id, pk, &mut heap_uk)?;
        let heap_probe = mvcc_key(&heap_uk, self.read_seq)?;
        self.get_by_encoded_pk(def, &heap_uk, &heap_probe, proj)
    }

    #[inline]
    fn get_by_encoded_pk(
        &self,
        def: &TableDef,
        uk: &[u8],
        probe: &[u8],
        proj: Option<&[usize]>,
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        if self.view.mem_layers.is_empty() {
            let root = self.view.roots.root(PageDomain::Pk.root_index());
            if root.0 == 0 {
                return Ok(None);
            }
            let Some((_, lv)) = seek_mvcc_pk_cached_probe(
                self.view.index_cache.as_ref(),
                Some(self.view.idx_epoch.as_ref()),
                root,
                uk,
                probe,
                self.read_seq,
            )?
            else {
                return Ok(None);
            };
            return self.decode_leaf_value(def, uk, lv, proj);
        }
        self.get_with_mem_layers(def, uk, probe, proj)
    }

    #[inline]
    fn decode_leaf_value(
        &self,
        def: &TableDef,
        uk: &[u8],
        lv: LeafValue,
        proj: Option<&[usize]>,
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        if lv.op_kind == ROW_OP_DELETE || lv.storage_tier == STORAGE_TIER_TOMBSTONE {
            return Ok(None);
        }
        if proj.is_some_and(<[usize]>::is_empty) {
            return Ok(Some(Vec::new()));
        }
        if lv.storage_tier == STORAGE_TIER_STY_SEG
            && let Some(entry) = self.view.get_sty_cached(lv.segment_id)
        {
            return Ok(Some(entry.fetch_single_row(
                u64::from(lv.row_ordinal),
                proj,
                def.columns.len(),
            )?));
        }
        self.decode_leaf_value_slow(def, uk, lv, proj)
    }

    #[inline(never)]
    fn decode_leaf_value_slow(
        &self,
        def: &TableDef,
        uk: &[u8],
        lv: LeafValue,
        proj: Option<&[usize]>,
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        let src = leaf_to_src(lv)?;
        self.view
            .ctx(self.engine.vfs.as_ref())
            .decode_row_src(&def.columns, uk, src, proj)
    }

    #[inline(never)]
    fn get_with_mem_layers(
        &self,
        def: &TableDef,
        uk: &[u8],
        probe: &[u8],
        proj: Option<&[usize]>,
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        let m = lookup_mvcc_layers_probe(&self.view.mem_layers, probe, uk, self.read_seq);
        let root = self.view.roots.root(PageDomain::Pk.root_index());
        let b = if root.0 == 0 {
            None
        } else {
            seek_mvcc_pk_cached_probe(
                self.view.index_cache.as_ref(),
                Some(self.view.idx_epoch.as_ref()),
                root,
                uk,
                probe,
                self.read_seq,
            )?
        };
        match (m, b) {
            (Some((ms, mv)), Some((bs, _))) if ms >= bs => {
                self.decode_mem_entry_ref(def, uk, mv, proj)
            }
            (Some((_, mv)), None) => self.decode_mem_entry_ref(def, uk, mv, proj),
            (_, Some((_, lv))) => self.decode_leaf_value(def, uk, lv, proj),
            (None, None) => Ok(None),
        }
    }

    fn decode_mem_entry_ref(
        &self,
        def: &TableDef,
        uk: &[u8],
        entry: &MemEntry,
        proj: Option<&[usize]>,
    ) -> Result<Option<Vec<ScalarValue>>, DbError> {
        match entry {
            MemEntry::Delete => Ok(None),
            MemEntry::PutInline(bytes) => {
                if proj.is_some_and(<[usize]>::is_empty) {
                    return Ok(Some(Vec::new()));
                }
                let full = decode_row_payload(bytes, &def.columns)?;
                Ok(Some(match proj {
                    Some(p) => p.iter().map(|&c| full[c].clone()).collect(),
                    None => full,
                }))
            }
            MemEntry::PutVLog(ptr) => self.view.ctx(self.engine.vfs.as_ref()).decode_row_src(
                &def.columns,
                uk,
                RowSrc::VLog(*ptr),
                proj,
            ),
        }
    }
    pub(crate) fn count_visible_rows(
        &self,
        table: &str,
        cancel: &dyn CancelToken,
    ) -> Result<u64, DbError> {
        let def = self.table_req(table)?;
        if self.view.can_stream_sty_delta(def.table_id, self.read_seq) {
            let plan = self
                .view
                .collect_sty_delta(def.table_id, self.read_seq, cancel)?;
            let mut total = plan.mem_live.len() as u64;
            for sm in self
                .view
                .segments
                .values()
                .filter(|s| s.table_id == def.table_id)
            {
                let mut live = sm.row_count.saturating_sub(bitmap_ones(&sm.deleted_bitmap));
                if let Some(mut ords) = plan.shadowed_by_seg.get(&sm.seg_id).cloned() {
                    ords.sort_unstable();
                    ords.dedup();
                    for ord in ords {
                        if u64::from(ord) < sm.row_count
                            && !bitmap_get(&sm.deleted_bitmap, ord as usize)
                        {
                            live = live.saturating_sub(1);
                        }
                    }
                }
                total = total.saturating_add(live);
            }
            return Ok(total);
        }
        Ok(self
            .view
            .visible_sources(
                self.engine.vfs.as_ref(),
                def.table_id,
                self.read_seq,
                cancel,
            )?
            .into_values()
            .filter(|(_, src)| !matches!(src, RowSrc::Delete))
            .count() as u64)
    }
    /// Scans all visible rows of `table` at this snapshot's commit sequence into columnar batches.
    pub fn scan_table(
        &self,
        table: &str,
        proj: Option<&[usize]>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        let def = self.table_req(table)?;
        if let Some(&[]) = proj {
            let mut rem = self.count_visible_rows(table, cancel)? as usize;
            let (mut out, mut seq) = (Vec::new(), 0u64);
            while rem > 0 {
                let take = rem.min(BATCH_SIZE);
                out.push(VectorBatch::dense(Vec::new(), take, seq));
                (rem, seq) = (rem - take, seq + 1);
            }
            return Ok(out);
        }
        let proj_vec = resolve_proj(def, proj)?;
        let vfs = self.engine.vfs.as_ref();
        let surviving: Vec<_> = self
            .view
            .visible_sources(vfs, def.table_id, self.read_seq, cancel)?
            .into_iter()
            .filter_map(|(uk, (_, src))| (!matches!(src, RowSrc::Delete)).then_some((uk, src)))
            .collect();
        self.view
            .materialize_batches(vfs, def, surviving, &proj_vec, cancel)
    }
}

fn encode_key_prefix(id: u32, vals: &[ScalarValue]) -> Result<Vec<u8>, DbError> {
    if vals.is_empty() {
        return Ok(id.to_be_bytes().to_vec());
    }
    let mut out = Vec::new();
    encode_pk_key(id, vals, &mut out)?;
    Ok(out)
}

type ByteRange = (Vec<u8>, Option<Vec<u8>>);

fn compute_byte_bounds(
    id: u32,
    lo: Bound<&[ScalarValue]>,
    hi: Bound<&[ScalarValue]>,
) -> Result<Option<ByteRange>, DbError> {
    let id_be = id.to_be_bytes();
    let raw_lo = match lo {
        Bound::Unbounded => id_be.to_vec(),
        Bound::Included(vals) => encode_key_prefix(id, vals)?,
        Bound::Excluded(vals) => {
            let enc = encode_key_prefix(id, vals)?;
            let Some(u) = prefix_upper_bound(&enc) else {
                return Ok(None);
            };
            u
        }
    };
    let domain_hi = prefix_upper_bound(&id_be);
    let raw_hi = match hi {
        Bound::Unbounded => domain_hi,
        Bound::Excluded(vals) => {
            let enc = encode_key_prefix(id, vals)?;
            Some(match domain_hi {
                Some(dh) if enc > dh => dh,
                _ => enc,
            })
        }
        Bound::Included(vals) => {
            let enc = encode_key_prefix(id, vals)?;
            match prefix_upper_bound(&enc) {
                Some(u) => Some(match domain_hi {
                    Some(dh) if u > dh => dh,
                    _ => u,
                }),
                None => domain_hi,
            }
        }
    };
    if raw_hi.as_deref().is_some_and(|e| e <= raw_lo.as_slice()) {
        return Ok(None);
    }
    Ok(Some((raw_lo, raw_hi)))
}

struct MvccMergeCursor<V> {
    bt: Option<BTreeRangeCursor>,
    bt_next: Option<(Vec<u8>, Vec<u8>)>,
    layers: Vec<Arc<BTreeMap<Vec<u8>, V>>>,
    layer_next: Vec<Option<(Vec<u8>, V)>>,
    lo: Vec<u8>,
    hi: Option<Vec<u8>>,
    read_seq: CommitSeq,
    started: bool,
    target_uk: Vec<u8>,
}

impl<V: Clone> MvccMergeCursor<V> {
    fn new(
        view: &PublishedView,
        domain: PageDomain,
        layers: Vec<Arc<BTreeMap<Vec<u8>, V>>>,
        lo: Vec<u8>,
        hi: Option<Vec<u8>>,
        read_seq: CommitSeq,
    ) -> Result<Self, DbError> {
        let root = view.roots.root(domain.root_index());
        let bt = (root.0 != 0)
            .then(|| {
                BTreeRangeCursor::new(
                    Arc::clone(&view.index_cache) as Arc<dyn ReadAt>,
                    view.page_size_exp,
                    domain,
                    root,
                    lo.clone(),
                    hi.clone(),
                )
            })
            .transpose()?;
        let n = layers.len();
        Ok(Self {
            bt,
            bt_next: None,
            layers,
            layer_next: vec![None; n],
            lo,
            hi,
            read_seq,
            started: false,
            target_uk: Vec::new(),
        })
    }

    fn init_if_needed(&mut self) -> Result<(), DbError> {
        if self.started {
            return Ok(());
        }
        self.started = true;
        if let Some(bt) = self.bt.as_mut() {
            self.bt_next = bt.next_entry()?;
        }
        let hi_b = self.hi.as_deref().map_or(Bound::Unbounded, Bound::Excluded);
        for (i, layer) in self.layers.iter().enumerate() {
            self.layer_next[i] = layer
                .range::<[u8], _>((Bound::Included(self.lo.as_slice()), hi_b))
                .next()
                .map(|(k, v)| (k.clone(), v.clone()));
        }
        Ok(())
    }

    fn advance_layer(&mut self, i: usize, prev: &[u8]) {
        let hi_b = self.hi.as_deref().map_or(Bound::Unbounded, Bound::Excluded);
        self.layer_next[i] = self.layers[i]
            .range::<[u8], _>((Bound::Excluded(prev), hi_b))
            .next()
            .map(|(k, v)| (k.clone(), v.clone()));
    }

    fn next_visible<R>(
        &mut self,
        mut from_bt: impl FnMut(Vec<u8>) -> Result<R, DbError>,
        mut from_mem: impl FnMut(V) -> R,
    ) -> Result<Option<(Vec<u8>, R)>, DbError> {
        self.init_if_needed()?;
        loop {
            let mut has_min = false;
            if let Some((mk, _)) = self.bt_next.as_ref() {
                let (uk, _) = split_mvcc_key(mk)?;
                self.target_uk.clear();
                self.target_uk.extend_from_slice(uk);
                has_min = true;
            }
            for entry in &self.layer_next {
                if let Some((mk, _)) = entry.as_ref() {
                    let (uk, _) = split_mvcc_key(mk)?;
                    if !has_min || uk < self.target_uk.as_slice() {
                        self.target_uk.clear();
                        self.target_uk.extend_from_slice(uk);
                        has_min = true;
                    }
                }
            }
            if !has_min {
                return Ok(None);
            }
            let mut best_bt: Option<(CommitSeq, R)> = None;
            while let Some((mk, _)) = self.bt_next.as_ref() {
                let (uk, s) = split_mvcc_key(mk)?;
                if uk != self.target_uk.as_slice() {
                    break;
                }
                let (_, val) = self.bt_next.take().unwrap();
                if let Some(bt) = self.bt.as_mut() {
                    self.bt_next = bt.next_entry()?;
                }
                if s <= self.read_seq && best_bt.as_ref().is_none_or(|(cs, _)| *cs < s) {
                    best_bt = Some((s, from_bt(val)?));
                }
            }
            let mut best_mem: Option<(CommitSeq, R)> = None;
            for i in 0..self.layers.len() {
                while let Some((mk, val)) = self.layer_next[i].take() {
                    let (uk, s) = split_mvcc_key(&mk)?;
                    if uk != self.target_uk.as_slice() {
                        self.layer_next[i] = Some((mk, val));
                        break;
                    }
                    if s <= self.read_seq && best_mem.as_ref().is_none_or(|(cs, _)| *cs < s) {
                        best_mem = Some((s, from_mem(val)));
                    }
                    self.advance_layer(i, &mk);
                }
            }
            let winner = match (best_mem, best_bt) {
                (Some((ms, mv)), Some((bs, _))) if ms >= bs => Some(mv),
                (Some((_, mv)), None) => Some(mv),
                (_, Some((_, bv))) => Some(bv),
                (None, None) => None,
            };
            if let Some(val) = winner {
                return Ok(Some((self.target_uk.clone(), val)));
            }
        }
    }
}

enum MvccRowCursor {
    Pk(MvccMergeCursor<MemEntry>),
    SecIdx(MvccMergeCursor<Vec<u8>>),
}

impl MvccRowCursor {
    fn next_live(
        &mut self,
        view: &PublishedView,
        ctx: &StoreRead<'_>,
        read_seq: CommitSeq,
    ) -> Result<Option<(Vec<u8>, RowSrc)>, DbError> {
        loop {
            match self {
                Self::Pk(cursor) => {
                    let Some((uk, src)) = cursor.next_visible(
                        |v| leaf_to_src(LeafValue::decode(&v)?),
                        |m| m.to_row_src(),
                    )?
                    else {
                        return Ok(None);
                    };
                    if !matches!(src, RowSrc::Delete) {
                        return Ok(Some((uk, src)));
                    }
                }
                Self::SecIdx(cursor) => {
                    let Some((_, raw_val)) = cursor.next_visible(Ok, |v| v)? else {
                        return Ok(None);
                    };
                    let Some(pk_ref) = decode_sec_leaf(&raw_val)? else {
                        continue;
                    };
                    let m = lookup_mvcc_layers(&view.mem_layers, pk_ref, read_seq)?;
                    if let Some(src) = ctx.resolve_pk(m, pk_ref, read_seq)?
                        && !matches!(src, RowSrc::Delete)
                    {
                        return Ok(Some((pk_ref.to_vec(), src)));
                    }
                }
            }
        }
    }
}

impl ReadTx {
    fn drain_mvcc_range(
        &self,
        def: &TableDef,
        mut cursor: MvccRowCursor,
        proj_vec: &[usize],
        limit: Option<usize>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        let vfs = self.engine.vfs.as_ref();
        let ctx = self.view.ctx(vfs);
        let mut out = Vec::new();
        let mut chunk = Vec::with_capacity(BATCH_SIZE);
        let mut remaining = limit;
        let mut batch_seq = 0u64;
        loop {
            ensure!(!cancel.is_cancelled(), DbError::Cancelled);
            chunk.clear();
            let take = remaining.map_or(BATCH_SIZE, |r| r.min(BATCH_SIZE));
            while chunk.len() < take {
                ensure!(!cancel.is_cancelled(), DbError::Cancelled);
                let Some(entry) = cursor.next_live(&self.view, &ctx, self.read_seq)? else {
                    break;
                };
                chunk.push(entry);
            }
            if chunk.is_empty() {
                break;
            }
            let cnt = chunk.len();
            if proj_vec.is_empty() {
                out.push(VectorBatch::dense(Vec::new(), cnt, batch_seq));
                batch_seq += 1;
            } else {
                let mut batches = self.view.materialize_batches(
                    vfs,
                    def,
                    core::mem::take(&mut chunk),
                    proj_vec,
                    cancel,
                )?;
                for b in &mut batches {
                    b.batch_seq = batch_seq;
                    batch_seq += 1;
                }
                out.extend(batches);
            }
            if let Some(rem) = remaining.as_mut() {
                *rem = rem.saturating_sub(cnt);
                if *rem == 0 {
                    break;
                }
            }
        }
        Ok(out)
    }

    /// Scans visible rows in `table` whose primary key (or leading prefix) falls within `[lo, hi]`.
    pub fn scan_pk_range(
        &self,
        table: &str,
        lo: Bound<&[ScalarValue]>,
        hi: Bound<&[ScalarValue]>,
        proj: Option<&[usize]>,
        limit: Option<usize>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        let def = self.table_req(table)?;
        self.validate_bound_slice(def, &def.pk_cols, lo)?;
        self.validate_bound_slice(def, &def.pk_cols, hi)?;
        if limit == Some(0) {
            return Ok(Vec::new());
        }
        let Some((raw_lo, raw_hi)) = compute_byte_bounds(def.table_id, lo, hi)? else {
            return Ok(Vec::new());
        };
        let proj_vec = resolve_proj(def, proj)?;
        let cursor = MvccMergeCursor::new(
            &self.view,
            PageDomain::Pk,
            self.view.mem_layers.clone(),
            raw_lo,
            raw_hi,
            self.read_seq,
        )?;
        self.drain_mvcc_range(def, MvccRowCursor::Pk(cursor), &proj_vec, limit, cancel)
    }

    /// Scans visible rows in `table` via `Unique` or `Secondary` index `index_name` whose key
    /// (or leading prefix) falls within `[lo, hi]`.
    #[allow(clippy::too_many_arguments)]
    pub fn scan_index_range(
        &self,
        table: &str,
        index_name: &str,
        lo: Bound<&[ScalarValue]>,
        hi: Bound<&[ScalarValue]>,
        proj: Option<&[usize]>,
        limit: Option<usize>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        let def = self.table_req(table)?;
        let idx = self.index_req(def.table_id, index_name)?;
        ensure!(
            matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary),
            DbError::InvalidArgument("scan_index_range requires Unique or Secondary index")
        );
        self.validate_bound_slice(def, &idx.cols, lo)?;
        self.validate_bound_slice(def, &idx.cols, hi)?;
        if limit == Some(0) {
            return Ok(Vec::new());
        }
        let Some((raw_lo, raw_hi)) = compute_byte_bounds(idx.index_id, lo, hi)? else {
            return Ok(Vec::new());
        };
        let proj_vec = resolve_proj(def, proj)?;
        let cursor = MvccMergeCursor::new(
            &self.view,
            PageDomain::SecIdx,
            self.view.mem_sec_layers.clone(),
            raw_lo,
            raw_hi,
            self.read_seq,
        )?;
        self.drain_mvcc_range(def, MvccRowCursor::SecIdx(cursor), &proj_vec, limit, cancel)
    }

    fn validate_bound_slice(
        &self,
        def: &TableDef,
        cols: &[usize],
        b: Bound<&[ScalarValue]>,
    ) -> Result<(), DbError> {
        let (Bound::Included(vals) | Bound::Excluded(vals)) = b else {
            return Ok(());
        };
        ensure!(
            vals.len() <= cols.len(),
            DbError::SchemaMismatch(format!("range key len {} > {}", vals.len(), cols.len()))
        );
        for (&ci, val) in cols.iter().zip(vals) {
            validate_scalar_against_col(val, &def.columns[ci], false)?;
        }
        Ok(())
    }

    #[cfg_attr(not(feature = "query-core"), allow(dead_code))]
    pub(crate) fn lookup_pk_batch(
        &self,
        table: &str,
        keys: &[Vec<ScalarValue>],
        proj: &[usize],
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        let def = self.table_req(table)?;
        let vfs = self.engine.vfs.as_ref();
        let ctx = self.view.ctx(vfs);
        let mut seen_pks = BTreeSet::<Vec<u8>>::new();
        let mut surviving = Vec::with_capacity(keys.len());
        let mut pk_uk = Vec::new();
        for pk in keys {
            ensure!(!cancel.is_cancelled(), DbError::Cancelled);
            if pk.len() != def.pk_cols.len() {
                return Err(pk_len_mismatch(pk.len(), def.pk_cols.len()));
            }
            for (&ci, val) in def.pk_cols.iter().zip(pk) {
                validate_scalar_against_col(val, &def.columns[ci], false)?;
            }
            pk_uk.clear();
            encode_pk_key(def.table_id, pk, &mut pk_uk)?;
            if !seen_pks.insert(pk_uk.clone()) {
                continue;
            }
            let m = lookup_mvcc_layers(&self.view.mem_layers, &pk_uk, self.read_seq)?;
            if let Some(src) = ctx.resolve_pk(m, &pk_uk, self.read_seq)?
                && !matches!(src, RowSrc::Delete)
            {
                surviving.push((pk_uk.clone(), src));
            }
        }
        if proj.is_empty() {
            return Ok(if surviving.is_empty() {
                Vec::new()
            } else {
                vec![VectorBatch::dense(Vec::new(), surviving.len(), 0)]
            });
        }
        self.view
            .materialize_batches(vfs, def, surviving, proj, cancel)
    }

    #[cfg_attr(not(feature = "query-core"), allow(dead_code))]
    pub(crate) fn lookup_index_batch(
        &self,
        table: &str,
        index_name: &str,
        keys: &[Vec<ScalarValue>],
        proj: &[usize],
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        let def = self.table_req(table)?;
        let idx = self.index_req(def.table_id, index_name)?;
        ensure!(
            matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary),
            DbError::InvalidArgument("lookup_index_batch requires Unique or Secondary index")
        );
        let vfs = self.engine.vfs.as_ref();
        let ctx = self.view.ctx(vfs);
        let is_unique = idx.kind == IndexKind::Unique;
        let mut seen_pks = BTreeSet::<Vec<u8>>::new();
        let mut surviving = Vec::new();
        let mut pfx = Vec::new();
        for key_vals in keys {
            ensure!(!cancel.is_cancelled(), DbError::Cancelled);
            ensure!(
                key_vals.len() == idx.cols.len(),
                DbError::SchemaMismatch(format!(
                    "index key len {} != {}",
                    key_vals.len(),
                    idx.cols.len()
                ))
            );
            for (&ci, val) in idx.cols.iter().zip(key_vals) {
                validate_scalar_against_col(val, &def.columns[ci], false)?;
            }
            if is_unique && key_vals.iter().any(ScalarValue::is_null_or_absent) {
                continue;
            }
            pfx.clear();
            encode_pk_key(idx.index_id, key_vals, &mut pfx)?;
            let pks: Vec<Vec<u8>> = if is_unique {
                ctx.resolve_sec_unique(&self.view.mem_sec_layers, &pfx, self.read_seq)?
                    .into_iter()
                    .collect()
            } else {
                ctx.merge_prefix(
                    PageDomain::SecIdx,
                    self.view.mem_sec_layers.iter().map(Arc::as_ref),
                    &pfx,
                    self.read_seq,
                    cancel,
                    Ok,
                    Clone::clone,
                )?
                .into_values()
                .filter_map(|(_, v)| {
                    decode_sec_leaf(&v)
                        .map(|o| o.map(<[u8]>::to_vec))
                        .transpose()
                })
                .collect::<Result<_, _>>()?
            };
            for pk in pks {
                if !seen_pks.insert(pk.clone()) {
                    continue;
                }
                let m = lookup_mvcc_layers(&self.view.mem_layers, &pk, self.read_seq)?;
                if let Some(src) = ctx.resolve_pk(m, &pk, self.read_seq)?
                    && !matches!(src, RowSrc::Delete)
                {
                    surviving.push((pk, src));
                }
            }
        }
        if proj.is_empty() {
            return Ok(if surviving.is_empty() {
                Vec::new()
            } else {
                vec![VectorBatch::dense(Vec::new(), surviving.len(), 0)]
            });
        }
        self.view
            .materialize_batches(vfs, def, surviving, proj, cancel)
    }

    /// Scans all visible rows of `table` in primary-key order as a [`RowIter`].
    pub fn scan_rows(&self, table: &str) -> Result<RowIter, DbError> {
        let def = self.table_req(table)?;
        let rows: Vec<_> = self
            .view
            .collect_visible_rows_with_pks(
                self.engine.vfs.as_ref(),
                def,
                self.read_seq,
                None,
                &NeverCancel,
            )?
            .into_iter()
            .map(|(_, r)| r)
            .collect();
        Ok(RowIter {
            rows: rows.into_iter(),
        })
    }

    /// Runs a BM25F full-text query against search index `index_name` on `table` at this
    /// snapshot's commit sequence, returning hits ranked by `(score DESC, pk ASC)`.
    pub fn search(
        &self,
        table: &str,
        index_name: &str,
        query: &str,
        opts: &SearchOptions,
    ) -> Result<Vec<SearchHit>, DbError> {
        let def = self.table_req(table)?;
        let idx = self.index_req(def.table_id, index_name)?;
        ensure!(
            idx.kind == IndexKind::Search,
            DbError::InvalidArgument("search requires Search index")
        );
        let toks = tokenize_unique(query);
        if toks.is_empty() {
            return Ok(Vec::new());
        }
        let eff_owned = (opts.field_weights.is_empty() && !idx.col_weights.is_empty()).then(|| {
            let mut eff = opts.clone();
            eff.field_weights = idx
                .col_weights
                .iter()
                .map(|&w| f64::from(w) / 16.0)
                .collect();
            eff
        });
        let eff = eff_owned.as_ref().unwrap_or(opts);
        let fnames: Vec<&str> = idx
            .cols
            .iter()
            .map(|&c| def.columns[c].name.as_str())
            .collect();
        let fc = idx.cols.len();
        let vfs = self.engine.vfs.as_ref();

        // SingleCleanSty fast path: zero B+Tree scan and zero intermediate BTreeMap when one
        // clean `.sty` + bound `.sidx` covers all rows.
        if let Some(seg) = self.view.single_clean_sty(def.table_id, self.read_seq)
            && let Some(sr) = self
                .view
                .sidx_segments
                .values()
                .find(|s| {
                    s.bound_sty_id == seg.seg_id
                        && s.index_id == idx.index_id
                        && s.table_id == def.table_id
                })
                .and_then(|s| self.view.sidx_readers.get(&s.sidx_id))
        {
            let scored = sr.search_bm25f(&toks, &fnames, eff)?;
            if scored.is_empty() {
                return Ok(Vec::new());
            }
            let ords: Vec<u64> = scored.iter().map(|sd| u64::from(sd.key)).collect();
            let rows = if let Some(entry) = self.view.get_sty_cached(seg.seg_id) {
                entry.fetch_many_rows(&ords, def.columns.len())?
            } else {
                self.view
                    .ctx(vfs)
                    .get_sty(seg.seg_id)?
                    .fetch_many_rows(&ords, def.columns.len())?
            };
            return Ok(scored
                .into_iter()
                .zip(rows)
                .map(|(sd, row)| make_search_hit(def, row, sd.score))
                .collect());
        }

        let sidx_by_sty: BTreeMap<SegmentId, Arc<SidxReader>> = self
            .view
            .sidx_segments
            .values()
            .filter(|s| s.index_id == idx.index_id && s.table_id == def.table_id)
            .filter_map(|s| {
                self.view
                    .sidx_readers
                    .get(&s.sidx_id)
                    .map(|r| (s.bound_sty_id, Arc::clone(r)))
            })
            .collect();

        let vis_map = self
            .view
            .visible_sources(vfs, def.table_id, self.read_seq, &NeverCancel)?;
        let delta = (self.read_seq == self.view.mem_search_seq)
            .then(|| self.view.mem_search.get(&idx.index_id))
            .flatten();

        let (mut total_docs, mut srcs, mut sty_live) = (
            0u64,
            BTreeMap::<Vec<u8>, RowSrc>::new(),
            BTreeMap::<SegmentId, BTreeMap<u32, Vec<u8>>>::new(),
        );
        let (mut mem_live, mut fb_list) = (BTreeSet::<Vec<u8>>::new(), Vec::new());
        for (uk, (_, src)) in vis_map {
            if matches!(src, RowSrc::Delete) {
                continue;
            }
            total_docs += 1;
            match &src {
                RowSrc::Sty(sid, ord) if sidx_by_sty.contains_key(sid) => {
                    sty_live.entry(*sid).or_default().insert(*ord, uk.clone());
                }
                _ if delta.is_some_and(|d| d.contains_doc(&uk)) => {
                    mem_live.insert(uk.clone());
                }
                _ => fb_list.push((uk.clone(), src.clone())),
            }
            srcs.insert(uk, src);
        }
        if total_docs == 0 {
            return Ok(Vec::new());
        }

        let (mut fl_sums, mut term_dfs, mut cands) =
            (vec![0.0f64; fc], vec![0u64; toks.len()], Vec::new());
        let mut seen_t = vec![false; toks.len()];
        for (sid, ords) in &sty_live {
            let sr = &sidx_by_sty[sid];
            let (dc, clean) = (
                sr.header().doc_count,
                ords.len() == sr.header().doc_count as usize,
            );
            let (sdfs, scands) =
                sr.collect_bm25f_candidates(&toks, &fnames, clean && eff.require_all_terms)?;
            if clean {
                for (sum, avg) in fl_sums.iter_mut().zip(sidx_avg_fl(sr, fc)?) {
                    *sum += avg * f64::from(dc);
                }
                for (d, sd) in term_dfs.iter_mut().zip(sdfs) {
                    *d += sd;
                }
            } else {
                sr.sum_doc_lens(ords.keys().copied(), &mut fl_sums)?;
            }
            for c in scands {
                if let Some(uk) = ords.get(&c.key) {
                    if !clean {
                        seen_t.fill(false);
                        for &(ti, _, _) in &c.term_field_tfs {
                            if !core::mem::replace(&mut seen_t[ti], true) {
                                term_dfs[ti] += 1;
                            }
                        }
                    }
                    cands.push(Bm25fDocInput {
                        key: uk.clone(),
                        field_lens: c.field_lens,
                        term_field_tfs: c.term_field_tfs,
                    });
                }
            }
        }
        if let Some(d) = delta
            && !mem_live.is_empty()
        {
            for (sum, &s) in fl_sums.iter_mut().zip(d.field_len_sums()) {
                *sum += s as f64;
            }
            for (df, tok) in term_dfs.iter_mut().zip(&toks) {
                *df += d.term_df(tok);
            }
            cands.extend(
                d.eval_terms(&toks, eff.require_all_terms)
                    .into_iter()
                    .filter(|c| mem_live.contains(&c.key)),
            );
        }
        if !fb_list.is_empty() {
            let (mut tbuf, mut tfm) = (Vec::new(), BTreeMap::<usize, u32>::new());
            for (uk, vals) in
                self.view
                    .ctx(vfs)
                    .materialize_sources(def, fb_list, &idx.cols, &NeverCancel)?
            {
                let (mut flens, mut tfs) = (vec![0.0f64; fc], Vec::new());
                seen_t.fill(false);
                for (fi, val) in vals.iter().enumerate() {
                    tbuf.clear();
                    tokenize_utf8(scalar_as_search_str(val), &mut tbuf);
                    flens[fi] = tbuf.len() as f64;
                    fl_sums[fi] += flens[fi];
                    tfm.clear();
                    for tok in tbuf.drain(..) {
                        if let Ok(ti) = toks.binary_search(&tok) {
                            *tfm.entry(ti).or_insert(0) += 1;
                        }
                    }
                    for (&ti, &tf) in &tfm {
                        if !core::mem::replace(&mut seen_t[ti], true) {
                            term_dfs[ti] += 1;
                        }
                        tfs.push((ti, fi, tf));
                    }
                }
                if !tfs.is_empty() {
                    crate::model::sort_by_cold(&mut tfs, &mut |a, b| (a.0, a.1).cmp(&(b.0, b.1)));
                    cands.push(Bm25fDocInput {
                        key: uk,
                        field_lens: flens,
                        term_field_tfs: tfs,
                    });
                }
            }
        }
        if cands.is_empty() {
            return Ok(Vec::new());
        }

        let avg_fl: Vec<f64> = fl_sums
            .into_iter()
            .map(|s| s / (total_docs as f64))
            .collect();
        let scored = bm25f_merge_hits(total_docs, &term_dfs, &avg_fl, cands, eff);
        if scored.is_empty() {
            return Ok(Vec::new());
        }
        let proj: Vec<usize> = (0..def.columns.len()).collect();
        let hit_srcs: Vec<_> = scored
            .iter()
            .map(|sd| (sd.key.clone(), srcs.remove(&sd.key).unwrap()))
            .collect();
        let mat = self
            .view
            .ctx(vfs)
            .materialize_sources(def, hit_srcs, &proj, &NeverCancel)?;
        Ok(scored
            .into_iter()
            .zip(mat)
            .map(|(sd, (_, row))| make_search_hit(def, row, sd.score))
            .collect())
    }

    #[cfg(feature = "query-core")]
    pub(crate) fn eval_seg_text_filters(
        &self,
        sty_id: SegmentId,
        filters: &[(IndexId, SearchFilterOp)],
    ) -> Result<Option<CandidateDocs>, DbError> {
        let mut acc: Option<CandidateDocs> = None;
        for (iid, op) in filters {
            let sr = self
                .view
                .sidx_segments
                .values()
                .find(|s| s.bound_sty_id == sty_id && s.index_id == *iid)
                .and_then(|s| self.view.sidx_readers.get(&s.sidx_id));
            if let Some(sr) = sr {
                let c = op.eval_sidx(sr)?;
                acc = Some(acc.map_or(c.clone(), |p| p.intersect(c)));
                if acc.as_ref().is_some_and(CandidateDocs::is_empty) {
                    break;
                }
            }
        }
        Ok(acc)
    }

    #[cfg(feature = "query-core")]
    pub(crate) fn fetch_sty_ordinals(
        &self,
        sty_id: SegmentId,
        ords: &[u32],
        proj: &[usize],
        budget: Option<Arc<dyn BudgetAccount>>,
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        if ords.is_empty() {
            return Ok(Vec::new());
        }
        let entry = self.view.ctx(self.engine.vfs.as_ref()).get_sty(sty_id)?;
        let ropts = StyReadOptions {
            budget,
            ..Default::default()
        };
        let ords64: Vec<u64> = ords.iter().map(|&o| u64::from(o)).collect();
        ords64
            .chunks(BATCH_SIZE)
            .enumerate()
            .map(|(bi, ch)| {
                ensure!(!cancel.is_cancelled(), DbError::Cancelled);
                let mut b = entry.reader().fetch_rows(ch, Some(proj), &ropts, cancel)?;
                b.batch_seq = bi as u64;
                Ok(b)
            })
            .filter(|r| !matches!(r, Ok(b) if b.is_empty()))
            .collect()
    }

    #[cfg(feature = "query-core")]
    pub(crate) fn scan_table_text_prefiltered(
        &self,
        table: &str,
        proj: &[usize],
        filters: &[(IndexId, SearchFilterOp)],
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        let (def, vfs) = (self.table_req(table)?, self.engine.vfs.as_ref());
        let vis_map = self
            .view
            .visible_sources(vfs, def.table_id, self.read_seq, cancel)?;
        let mut mem_keep: BTreeMap<IndexId, Option<BTreeSet<Vec<u8>>>> = BTreeMap::new();
        if self.read_seq == self.view.mem_search_seq {
            for (iid, op) in filters {
                if let Some(d) = self.view.mem_search.get(iid)
                    && let MemTrigramResult::Keys(ks) = op.eval_mem(d)
                {
                    let e = mem_keep.entry(*iid).or_insert(None);
                    *e = Some(
                        e.take()
                            .map_or(ks.clone(), |p| p.intersection(&ks).cloned().collect()),
                    );
                }
            }
        }
        let (mut seg_cands, mut surviving) = (
            BTreeMap::<SegmentId, Option<CandidateDocs>>::new(),
            Vec::new(),
        );
        for (uk, (_, src)) in vis_map {
            let keep = match &src {
                RowSrc::Delete => false,
                RowSrc::Sty(sid, ord) => {
                    let cands = match seg_cands.entry(*sid) {
                        Entry::Occupied(e) => e.into_mut(),
                        Entry::Vacant(e) => e.insert(self.eval_seg_text_filters(*sid, filters)?),
                    };
                    !matches!(cands, Some(CandidateDocs::All(0)))
                        && !matches!(cands, Some(CandidateDocs::Docs(v)) if v.binary_search(ord).is_err())
                }
                _ => {
                    self.read_seq != self.view.mem_search_seq
                        || !mem_keep.iter().any(|(iid, ks)| {
                            self.view
                                .mem_search
                                .get(iid)
                                .is_some_and(|d| d.contains_doc(&uk))
                                && ks.as_ref().is_some_and(|s| !s.contains(&uk))
                        })
                }
            };
            if keep {
                surviving.push((uk, src));
            }
        }
        self.view
            .materialize_batches(vfs, def, surviving, proj, cancel)
    }

    #[cfg(feature = "query-core")]
    pub(crate) fn can_stream_sty_delta(&self, tid: TableId) -> bool {
        self.view.can_stream_sty_delta(tid, self.read_seq)
    }
    #[cfg(all(test, feature = "query-core"))]
    pub(crate) fn can_stream_sty_delta_at_seq(&self, tid: TableId, seq: CommitSeq) -> bool {
        self.view.can_stream_sty_delta(tid, seq)
    }
    #[cfg(feature = "query-core")]
    pub(crate) fn collect_sty_delta(
        &self,
        tid: TableId,
        cancel: &dyn CancelToken,
    ) -> Result<StyDeltaPlan, DbError> {
        self.view.collect_sty_delta(tid, self.read_seq, cancel)
    }
    #[cfg(feature = "query-core")]
    pub(crate) fn materialize_mem_delta_batches(
        &self,
        def: &TableDef,
        mem_live: Vec<(Vec<u8>, RowSrc)>,
        proj: &[usize],
        cancel: &dyn CancelToken,
    ) -> Result<Vec<OwnedBatch>, DbError> {
        self.view
            .materialize_batches(self.engine.vfs.as_ref(), def, mem_live, proj, cancel)
    }

    #[cfg(feature = "query-core")]
    pub(crate) fn table_cached_segments(
        &self,
        tid: TableId,
    ) -> Result<Vec<CachedSegTuple>, DbError> {
        self.view
            .segments
            .values()
            .filter(|s| s.table_id == tid)
            .map(|sm| {
                let entry = self.view.ctx(self.engine.vfs.as_ref()).get_sty(sm.seg_id)?;
                Ok((
                    sm.clone(),
                    Arc::clone(entry.ra()),
                    entry.reader().meta_arc(),
                ))
            })
            .collect()
    }
    #[cfg(feature = "query-core")]
    #[allow(clippy::too_many_arguments)]
    fn make_range_stream(
        self: &Arc<Self>,
        def: TableDef,
        cursor: MvccRowCursor,
        proj: &[usize],
        predicates: Vec<crate::model::columnar::ScanPredicate>,
        dynamic_filter: Option<Arc<crate::model::columnar::DynamicFilterSlot>>,
        limit: Option<usize>,
    ) -> MvccMergedMorselSource {
        let schema: Vec<_> = proj
            .iter()
            .map(|&c| def.columns[c].logical_type.clone())
            .collect();
        MvccMergedMorselSource {
            tx: Arc::clone(self),
            def,
            proj: proj.to_vec(),
            schema,
            predicates,
            dynamic_filter,
            limit,
            state: SyncLock::new(MvccStreamState {
                cursor,
                emitted: 0,
                next_seq: 0,
                done: limit == Some(0),
                overflow: alloc::collections::VecDeque::new(),
            }),
        }
    }

    #[cfg(feature = "query-core")]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn open_pk_range_stream(
        self: &Arc<Self>,
        table: &str,
        lo: Bound<&[ScalarValue]>,
        hi: Bound<&[ScalarValue]>,
        proj: &[usize],
        predicates: Vec<crate::model::columnar::ScanPredicate>,
        dynamic_filter: Option<Arc<crate::model::columnar::DynamicFilterSlot>>,
        limit: Option<usize>,
    ) -> Result<Option<MvccMergedMorselSource>, DbError> {
        let def = self.table_req(table)?.clone();
        self.validate_bound_slice(&def, &def.pk_cols, lo)?;
        self.validate_bound_slice(&def, &def.pk_cols, hi)?;
        let Some((raw_lo, raw_hi)) = compute_byte_bounds(def.table_id, lo, hi)? else {
            return Ok(None);
        };
        let cursor = MvccMergeCursor::new(
            &self.view,
            PageDomain::Pk,
            self.view.mem_layers.clone(),
            raw_lo,
            raw_hi,
            self.read_seq,
        )?;
        Ok(Some(self.make_range_stream(
            def,
            MvccRowCursor::Pk(cursor),
            proj,
            predicates,
            dynamic_filter,
            limit,
        )))
    }

    #[cfg(feature = "query-core")]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn open_index_range_stream(
        self: &Arc<Self>,
        table: &str,
        index_name: &str,
        lo: Bound<&[ScalarValue]>,
        hi: Bound<&[ScalarValue]>,
        proj: &[usize],
        predicates: Vec<crate::model::columnar::ScanPredicate>,
        dynamic_filter: Option<Arc<crate::model::columnar::DynamicFilterSlot>>,
        limit: Option<usize>,
    ) -> Result<Option<MvccMergedMorselSource>, DbError> {
        let def = self.table_req(table)?.clone();
        let idx = self.index_req(def.table_id, index_name)?;
        ensure!(
            matches!(idx.kind, IndexKind::Unique | IndexKind::Secondary),
            DbError::InvalidArgument("open_index_range_stream requires Unique or Secondary index")
        );
        self.validate_bound_slice(&def, &idx.cols, lo)?;
        self.validate_bound_slice(&def, &idx.cols, hi)?;
        let Some((raw_lo, raw_hi)) = compute_byte_bounds(idx.index_id, lo, hi)? else {
            return Ok(None);
        };
        let cursor = MvccMergeCursor::new(
            &self.view,
            PageDomain::SecIdx,
            self.view.mem_sec_layers.clone(),
            raw_lo,
            raw_hi,
            self.read_seq,
        )?;
        Ok(Some(self.make_range_stream(
            def,
            MvccRowCursor::SecIdx(cursor),
            proj,
            predicates,
            dynamic_filter,
            limit,
        )))
    }

    #[cfg(feature = "query-core")]
    pub(crate) fn table_clean_info(&self, tid: TableId) -> (bool, bool, bool, u64) {
        (
            self.view.table_has_mem_entries(tid, self.read_seq),
            self.view.table_may_have_vlogs(tid),
            self.view.mem_search_seq == self.read_seq,
            self.view.live_rows,
        )
    }
}

#[cfg(feature = "query-core")]
type RowSrcEntry = (Vec<u8>, RowSrc);

#[cfg(feature = "query-core")]
struct MvccStreamState {
    cursor: MvccRowCursor,
    emitted: usize,
    next_seq: u64,
    done: bool,
    overflow: alloc::collections::VecDeque<OwnedBatch>,
}

/// Streaming single-cursor [`crate::engine::DynMorselSource`] reading visible MVCC rows in
/// bounded `BATCH_SIZE` chunks without materializing the entire table into memory.
#[cfg(feature = "query-core")]
pub(crate) struct MvccMergedMorselSource {
    tx: Arc<ReadTx>,
    def: TableDef,
    proj: Vec<usize>,
    schema: Vec<LogicalType>,
    predicates: Vec<crate::model::columnar::ScanPredicate>,
    dynamic_filter: Option<Arc<crate::model::columnar::DynamicFilterSlot>>,
    limit: Option<usize>,
    state: SyncLock<MvccStreamState>,
}

#[cfg(feature = "query-core")]
struct MvccStreamCursor<'a> {
    src: &'a MvccMergedMorselSource,
    sel: Vec<u32>,
    dyn_gen: u64,
    dyn_filters: Option<Arc<[Arc<crate::model::columnar::DynamicFilter>]>>,
    dyn_pred: Option<Arc<crate::model::columnar::ColumnPredicate>>,
    dyn_gates: Vec<crate::model::columnar::SelectivityGate>,
}

#[cfg(feature = "query-core")]
impl MvccStreamCursor<'_> {
    fn apply_post_filters_and_limit(&mut self, batch: &mut OwnedBatch) -> bool {
        crate::model::columnar::apply_scan_predicates(&self.src.predicates, batch, &mut self.sel);
        if batch.is_empty() {
            return false;
        }
        if let Some(slot) = self.src.dynamic_filter.as_deref() {
            if slot.is_always_false() {
                return false;
            }
            let g = slot.generation();
            if g != 0 {
                if g != self.dyn_gen {
                    (self.dyn_filters, self.dyn_pred, self.dyn_gen) =
                        (slot.filters_snapshot(), slot.snapshot(), g);
                    self.dyn_gates.clear();
                }
                if let Some(ref filters) = self.dyn_filters {
                    crate::model::columnar::apply_dynamic_filters_to_batch(
                        filters,
                        batch,
                        &mut self.sel,
                        &mut self.dyn_gates,
                    );
                } else if let Some(ref pred) = self.dyn_pred {
                    crate::model::columnar::apply_scan_predicates(
                        pred.predicates(),
                        batch,
                        &mut self.sel,
                    );
                }
            }
            if batch.is_empty() {
                return false;
            }
        }
        if let Some(limit) = self.src.limit {
            let keep_opt = self.src.state.with(|st| {
                if st.emitted >= limit {
                    st.done = true;
                    st.overflow.clear();
                    return Some(0usize);
                }
                let rem = limit - st.emitted;
                let blen = batch.len();
                if blen > rem {
                    st.emitted = limit;
                    st.done = true;
                    st.overflow.clear();
                    Some(rem)
                } else {
                    st.emitted += blen;
                    if st.emitted >= limit {
                        st.done = true;
                        st.overflow.clear();
                    }
                    None
                }
            });
            if let Some(keep) = keep_opt {
                if keep == 0 {
                    return false;
                }
                let sel: Vec<u32> = match batch.sel.as_deref() {
                    Some(s) => s[..keep].to_vec(),
                    None => (0..keep as u32).collect(),
                };
                batch.apply_selection(sel);
            }
        }
        !batch.is_empty()
    }
}

#[cfg(feature = "query-core")]
impl crate::model::columnar::DynMorselCursor<'static> for MvccStreamCursor<'_> {
    fn next_batch(
        &mut self,
        out: &mut VectorBatch<'static>,
        cancel: &dyn CancelToken,
    ) -> Result<bool, crate::model::SourceError> {
        let map_err = |e: DbError| {
            crate::model::SourceError::new(
                "dbsty",
                match &e {
                    DbError::Cancelled => crate::model::SourceErrorKind::Cancelled,
                    DbError::Io(io) => crate::model::SourceErrorKind::Io(*io),
                    DbError::OutOfMemory => crate::model::SourceErrorKind::OutOfMemory,
                    _ => crate::model::SourceErrorKind::Corrupt,
                },
                format!("{e}"),
            )
        };
        if self
            .src
            .dynamic_filter
            .as_ref()
            .is_some_and(|s| s.is_always_false())
        {
            return Ok(false);
        }
        loop {
            if cancel.is_cancelled() {
                return Err(map_err(DbError::Cancelled));
            }
            if let Some(mut buffered) = self.src.state.with(|st| st.overflow.pop_front()) {
                if self.apply_post_filters_and_limit(&mut buffered) {
                    *out = buffered;
                    return Ok(true);
                }
                continue;
            }
            let (mut chunk, seq) = self
                .src
                .state
                .with(|st| -> Result<(Vec<RowSrcEntry>, u64), DbError> {
                    if st.done {
                        return Ok((Vec::new(), st.next_seq));
                    }
                    let vfs = self.src.tx.engine.vfs.as_ref();
                    let ctx = self.src.tx.view.ctx(vfs);
                    let take =
                        if self.src.predicates.is_empty() && self.src.dynamic_filter.is_none() {
                            self.src.limit.map_or(BATCH_SIZE, |l| {
                                l.saturating_sub(st.emitted).min(BATCH_SIZE)
                            })
                        } else {
                            BATCH_SIZE
                        };
                    if take == 0 {
                        st.done = true;
                        return Ok((Vec::new(), st.next_seq));
                    }
                    let mut buf = Vec::with_capacity(take);
                    while buf.len() < take {
                        ensure!(!cancel.is_cancelled(), DbError::Cancelled);
                        let Some(entry) =
                            st.cursor
                                .next_live(&self.src.tx.view, &ctx, self.src.tx.read_seq)?
                        else {
                            st.done = true;
                            break;
                        };
                        buf.push(entry);
                    }
                    if buf.is_empty() {
                        st.done = true;
                        return Ok((buf, st.next_seq));
                    }
                    let s = st.next_seq;
                    st.next_seq += 1;
                    Ok((buf, s))
                })
                .map_err(map_err)?;
            if chunk.is_empty() {
                return Ok(false);
            }
            let mut batch = if self.src.proj.is_empty() {
                VectorBatch::dense(Vec::new(), chunk.len(), seq)
            } else {
                let bs = self
                    .src
                    .tx
                    .view
                    .materialize_batches(
                        self.src.tx.engine.vfs.as_ref(),
                        &self.src.def,
                        core::mem::take(&mut chunk),
                        &self.src.proj,
                        cancel,
                    )
                    .map_err(map_err)?;
                if bs.is_empty() {
                    continue;
                }
                let mut it = bs.into_iter();
                let mut first = it.next().unwrap();
                first.batch_seq = seq;
                let rest: Vec<_> = it.collect();
                if !rest.is_empty() {
                    self.src.state.with(|st| {
                        for mut b in rest {
                            b.batch_seq = st.next_seq;
                            st.next_seq += 1;
                            st.overflow.push_back(b);
                        }
                    });
                }
                first
            };
            if self.apply_post_filters_and_limit(&mut batch) {
                *out = batch;
                return Ok(true);
            }
            if self
                .src
                .dynamic_filter
                .as_ref()
                .is_some_and(|s| s.is_always_false())
            {
                return Ok(false);
            }
        }
    }
}

#[cfg(feature = "query-core")]
impl crate::engine::DynMorselSource<'static> for MvccMergedMorselSource {
    fn schema(&self) -> &[LogicalType] {
        &self.schema
    }
    fn suggested_parallelism(&self) -> usize {
        1
    }
    fn new_cursor<'a>(&'a self) -> Box<dyn crate::model::columnar::DynMorselCursor<'static> + 'a>
    where
        'static: 'a,
    {
        Box::new(MvccStreamCursor {
            src: self,
            sel: Vec::new(),
            dyn_gen: 0,
            dyn_filters: None,
            dyn_pred: None,
            dyn_gates: Vec::new(),
        })
    }
}
impl Drop for ReadTx {
    fn drop(&mut self) {
        self.engine.snapshots.unpin(self.slot_idx);
    }
}

#[cold]
#[inline(never)]
fn table_not_found(name: &str) -> DbError {
    DbError::NotFound(String::from(name))
}

#[cold]
#[inline(never)]
fn pk_len_mismatch(got: usize, exp: usize) -> DbError {
    DbError::SchemaMismatch(format!("PK length {got} != {exp}"))
}

impl DbEngine {
    /// Pins a snapshot sequence and clones a matching [`PublishedView`] so `read_seq` and `view`
    /// never straddle a concurrent commit or `refresh()`.
    pub(super) fn pin_consistent_view(
        &self,
    ) -> Result<(usize, CommitSeq, Arc<PublishedView>), DbError> {
        loop {
            let (slot_idx, pinned_seq) = self.snapshots.pin(&self.published_commit_seq)?;
            let view = self.published.with(|v| Arc::clone(v));
            if view.pub_seq == pinned_seq {
                return Ok((slot_idx, pinned_seq, view));
            }
            self.snapshots.unpin(slot_idx);
            core::hint::spin_loop();
        }
    }

    /// Begins a lock-free Snapshot Isolation read transaction pinned in `SnapshotTracker`.
    pub fn begin_read(self: &Arc<Self>) -> Result<ReadTx, DbError> {
        self.check_state(false).map_err(tx_err_to_db)?;
        let (slot_idx, read_seq, view) = self.pin_consistent_view()?;
        Ok(ReadTx {
            engine: Arc::clone(self),
            slot_idx,
            read_seq,
            view,
        })
    }
}
