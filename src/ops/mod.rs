//! High-level document editing and query operations built on the lossless CST and columnar engine.

#![forbid(unsafe_code)]

#[cfg(all(feature = "cst", feature = "fmt-json"))]
pub mod anonymize;
#[cfg(feature = "cst")]
pub mod diff;
#[cfg(feature = "cst")]
pub mod edit;
#[cfg(all(feature = "fmt-html", feature = "query-nav"))]
pub mod html_rewrite;
pub mod inspect;
pub mod outline;
#[cfg(feature = "query-core")]
pub mod pipeline;
#[cfg(feature = "query-core")]
pub mod query;
#[cfg(feature = "schema-validate")]
pub mod schema;
#[cfg(feature = "dbsty")]
pub mod store;
#[cfg(feature = "schema-tools")]
pub mod synth;

/// Writes UTF-8 `s` as a double-quoted RFC 8259 JSON string into any [`crate::model::write::AsciiSink`]
/// (`String` or `Vec<u8>`).
#[inline]
pub(crate) fn push_json_str<S: crate::model::write::AsciiSink>(out: &mut S, s: &str) {
    crate::model::write::write_quoted_escaped_str_sink(s.as_bytes(), b'"', false, out);
}

#[cfg(feature = "cst")]
pub(crate) enum TreeStep<'a, S, T, K> {
    Scalar(T),
    Arr(&'a [S]),
    Obj(&'a [(K, S)]),
}

#[cfg(feature = "cst")]
#[allow(clippy::too_many_arguments)]
pub(crate) fn map_tree_iter<'a, S: 'a, T, K: 'a, K2, E>(
    root: &'a S,
    base_depth: usize,
    max_depth: Option<usize>,
    mut on_depth: impl FnMut() -> Result<T, E>,
    mut classify: impl FnMut(&'a S) -> Result<TreeStep<'a, S, T, K>, E>,
    mut map_key: impl FnMut(&K) -> K2,
    mk_arr: impl Fn(alloc::vec::Vec<T>) -> T,
    mk_obj: impl Fn(alloc::vec::Vec<(K2, T)>) -> T,
    fallback: impl Fn() -> T,
) -> Result<T, E> {
    use alloc::vec::Vec;

    enum Frame<'a, S, T, K, K2> {
        Arr(&'a [S], Vec<T>),
        Obj(&'a [(K, S)], Vec<(K2, T)>),
    }

    let (mut stack, mut next, mut done) = (Vec::<Frame<'a, S, T, K, K2>>::new(), Some(root), None);
    loop {
        if let Some(cur) = next.take() {
            let cur_depth = base_depth.saturating_add(stack.len());
            if max_depth.is_some_and(|lim| cur_depth >= lim) {
                done = Some(on_depth()?);
            } else {
                match classify(cur)? {
                    TreeStep::Scalar(v) => done = Some(v),
                    TreeStep::Arr([]) => done = Some(mk_arr(Vec::new())),
                    TreeStep::Arr(xs) => stack.push(Frame::Arr(xs, Vec::with_capacity(xs.len()))),
                    TreeStep::Obj([]) => done = Some(mk_obj(Vec::new())),
                    TreeStep::Obj(es) => stack.push(Frame::Obj(es, Vec::with_capacity(es.len()))),
                }
            }
            continue;
        }
        let child_depth = base_depth.saturating_add(stack.len());
        match stack.last_mut() {
            None => return Ok(done.unwrap_or_else(fallback)),
            Some(Frame::Arr(src, dst)) => {
                if let Some(v) = done.take() {
                    dst.push(v);
                }
                while dst.len() < src.len() {
                    if max_depth.is_some_and(|lim| child_depth >= lim) {
                        dst.push(on_depth()?);
                        continue;
                    }
                    let cur = &src[dst.len()];
                    match classify(cur)? {
                        TreeStep::Scalar(v) => dst.push(v),
                        _ => {
                            next = Some(cur);
                            break;
                        }
                    }
                }
                if next.is_none()
                    && let Some(Frame::Arr(_, dst)) = stack.pop()
                {
                    done = Some(mk_arr(dst));
                }
            }
            Some(Frame::Obj(src, dst)) => {
                if let Some(v) = done.take() {
                    dst.push((map_key(&src[dst.len()].0), v));
                }
                while dst.len() < src.len() {
                    let (k, cur) = &src[dst.len()];
                    if max_depth.is_some_and(|lim| child_depth >= lim) {
                        dst.push((map_key(k), on_depth()?));
                        continue;
                    }
                    match classify(cur)? {
                        TreeStep::Scalar(v) => dst.push((map_key(k), v)),
                        _ => {
                            next = Some(cur);
                            break;
                        }
                    }
                }
                if next.is_none()
                    && let Some(Frame::Obj(_, dst)) = stack.pop()
                {
                    done = Some(mk_obj(dst));
                }
            }
        }
    }
}

#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) enum ReadAllError {
    SizeLimitExceeded { actual: u64, limit: usize },
    OutOfMemory,
    Io(crate::host::IoError),
}

/// Materializes all bytes from `ra` with an optional `max_bytes` ceiling.
#[cfg(feature = "__columnar")]
#[allow(dead_code)]
pub(crate) fn read_all_bounded(
    ra: &dyn crate::host::ReadAt,
    max_bytes: Option<usize>,
) -> Result<alloc::vec::Vec<u8>, ReadAllError> {
    let total = ra.len();
    if let Some(limit) = max_bytes
        && total > limit as u64
    {
        return Err(ReadAllError::SizeLimitExceeded {
            actual: total,
            limit,
        });
    }
    if let Some(sl) = ra.as_slice() {
        return Ok(sl.to_vec());
    }
    let len = usize::try_from(total).map_err(|_| ReadAllError::OutOfMemory)?;
    let mut buf = alloc::vec::Vec::new();
    buf.try_reserve_exact(len)
        .map_err(|_| ReadAllError::OutOfMemory)?;
    buf.resize(len, 0);
    if len > 0 {
        ra.read_exact_at(0, &mut buf).map_err(ReadAllError::Io)?;
    }
    Ok(buf)
}

/// Formats a [`crate::model::columnar::LogicalType`] with bounded recursion depth.
///
/// `sql` selects uppercase SQL `DESCRIBE`/`typeof` labels; `verbose_struct` appends `" fields"`
/// inside `struct(...)` for `ops::inspect`.
#[cfg(feature = "__columnar")]
#[doc(hidden)]
pub fn format_logical_type(
    ty: &crate::model::columnar::LogicalType,
    sql: bool,
    verbose_struct: bool,
) -> alloc::string::String {
    use crate::model::columnar::LogicalType as LT;
    use alloc::format;
    use alloc::string::String;

    fn inner(t: &LT, depth: usize, sql: bool, verbose_struct: bool) -> String {
        if depth >= 32 {
            return String::from("...");
        }
        let t = if sql { t.unwrap_dict() } else { t };
        let prim = |lo: &str, hi: &str| String::from(if sql { hi } else { lo });
        match t {
            LT::Null => prim("null", "NULL"),
            LT::Bool => prim("bool", "BOOLEAN"),
            LT::Int32 => prim("int32", "INTEGER"),
            LT::Int64 => prim("int64", "BIGINT"),
            LT::UInt64 => prim("uint64", "UBIGINT"),
            LT::Float64 => prim("float64", "DOUBLE"),
            LT::Date32 => prim("date32", "DATE"),
            LT::Timestamp64 { .. } => prim("timestamp64", "TIMESTAMP"),
            LT::Utf8 => prim("utf8", "VARCHAR"),
            LT::Binary => prim("binary", "BLOB"),
            LT::Variant => prim("variant", "VARIANT"),
            LT::Decimal { precision, scale } => format!(
                "{}({precision},{scale})",
                if sql { "DECIMAL" } else { "decimal" }
            ),
            LT::Dict { value_type, .. } => {
                format!(
                    "dict({})",
                    inner(value_type, depth + 1, false, verbose_struct)
                )
            }
            LT::List(el) if sql => format!("{}[]", inner(el, depth + 1, true, false)),
            LT::List(el) => format!("list({})", inner(el, depth + 1, false, verbose_struct)),
            LT::Struct(_) if sql => String::from("STRUCT"),
            LT::Struct(fs) if verbose_struct => format!("struct({} fields)", fs.len()),
            LT::Struct(fs) => format!("struct({})", fs.len()),
        }
    }
    inner(ty, 0, sql, verbose_struct)
}
