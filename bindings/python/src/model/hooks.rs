//! Immutable generation-bundled `_CompiledModel` and GC-safe `_ModelBase`.
//!
//! **CRITICAL leaf-lock invariant:** `Mutex` guards on `slots`, `extra`, `compiled`, and hook
//! tables are strictly leaf locks! Inside each lock, code may only read, clone a `Py` reference, or
//! swap values — displaced `Py<PyAny>`/`PyDict` objects MUST be dropped **after** releasing the
//! lock so Python `__del__` / cyclic GC re-entry can never deadlock or skip edges on `3.13t`/`3.14t`.

use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

use pyo3::exceptions::PyAttributeError;
use pyo3::prelude::*;
use pyo3::pyclass::{PyTraverseError, PyVisit};
use pyo3::types::PyDict;

use super::input::CompiledField;
use super::plan::ModelPlan;
use super::spec::HookTables;

/// Immutable single-generation bundle stored on a compiled `Model` class or `TypeAdapter`.
///
/// Swapping this ONE reference on `model_rebuild()` guarantees every `hook_id`/`enum_id`/
/// `class_id`/`default_id` inside `plan` ALWAYS matches the immutable callback tables.
#[pyclass(frozen, module = "stury")]
pub struct _CompiledModel {
    pub(crate) plan: Arc<ModelPlan>,
    validators: Mutex<Vec<Py<PyAny>>>,
    serializers: Mutex<Vec<Py<PyAny>>>,
    computed: Mutex<Vec<Py<PyAny>>>,
    enum_classes: Mutex<Vec<Py<PyAny>>>,
    default_values: Mutex<Vec<Py<PyAny>>>,
    default_factories: Mutex<Vec<Py<PyAny>>>,
    model_classes: Mutex<Vec<Py<PyAny>>>,
    field_keys: Box<[CompiledField]>,
}

impl _CompiledModel {
    pub fn new(plan: Arc<ModelPlan>, hooks: HookTables) -> Self {
        Self {
            plan,
            validators: Mutex::new(hooks.validators),
            serializers: Mutex::new(hooks.serializers),
            computed: Mutex::new(hooks.computed),
            enum_classes: Mutex::new(hooks.enum_classes),
            default_values: Mutex::new(hooks.default_values),
            default_factories: Mutex::new(hooks.default_factories),
            model_classes: Mutex::new(hooks.model_classes),
            field_keys: hooks.field_keys.into_boxed_slice(),
        }
    }

    #[inline]
    pub fn compiled_field(&self, id: u32) -> Option<&CompiledField> {
        self.field_keys.get(id as usize)
    }

    #[inline]
    pub fn plan(&self) -> &Arc<ModelPlan> {
        &self.plan
    }

    pub fn validator(&self, py: Python<'_>, id: u32) -> Option<Py<PyAny>> {
        self.validators
            .lock()
            .ok()
            .and_then(|v| v.get(id as usize).map(|o| o.clone_ref(py)))
    }

    pub fn serializer(&self, py: Python<'_>, id: u32) -> Option<Py<PyAny>> {
        self.serializers
            .lock()
            .ok()
            .and_then(|v| v.get(id as usize).map(|o| o.clone_ref(py)))
    }

    pub fn computed_fn(&self, py: Python<'_>, id: u32) -> Option<Py<PyAny>> {
        self.computed
            .lock()
            .ok()
            .and_then(|v| v.get(id as usize).map(|o| o.clone_ref(py)))
    }

    pub fn enum_class(&self, py: Python<'_>, id: u32) -> Option<Py<PyAny>> {
        self.enum_classes
            .lock()
            .ok()
            .and_then(|v| v.get(id as usize).map(|o| o.clone_ref(py)))
    }

    pub fn default_value(&self, py: Python<'_>, id: u32) -> Option<Py<PyAny>> {
        self.default_values
            .lock()
            .ok()
            .and_then(|v| v.get(id as usize).map(|o| o.clone_ref(py)))
    }

    pub fn default_factory(&self, py: Python<'_>, id: u32) -> Option<Py<PyAny>> {
        self.default_factories
            .lock()
            .ok()
            .and_then(|v| v.get(id as usize).map(|o| o.clone_ref(py)))
    }

    pub fn model_class(&self, py: Python<'_>, id: u32) -> Option<Py<PyAny>> {
        self.model_classes
            .lock()
            .ok()
            .and_then(|v| v.get(id as usize).map(|o| o.clone_ref(py)))
    }
}

#[pymethods]
impl _CompiledModel {
    fn json_schema(&self) -> String {
        super::schema::model_json_schema(&self.plan).to_string()
    }

    fn __traverse__(&self, visit: PyVisit<'_>) -> Result<(), PyTraverseError> {
        for tbl in [
            &self.validators,
            &self.serializers,
            &self.computed,
            &self.enum_classes,
            &self.default_values,
            &self.default_factories,
            &self.model_classes,
        ] {
            if let Ok(guard) = tbl.try_lock() {
                for item in guard.iter() {
                    visit.call(item)?;
                }
            }
        }
        Ok(())
    }

    fn __clear__(&self) {
        let old_v = self
            .validators
            .lock()
            .ok()
            .map(|mut g| std::mem::take(&mut *g));
        let old_s = self
            .serializers
            .lock()
            .ok()
            .map(|mut g| std::mem::take(&mut *g));
        let old_c = self
            .computed
            .lock()
            .ok()
            .map(|mut g| std::mem::take(&mut *g));
        let old_e = self
            .enum_classes
            .lock()
            .ok()
            .map(|mut g| std::mem::take(&mut *g));
        let old_dv = self
            .default_values
            .lock()
            .ok()
            .map(|mut g| std::mem::take(&mut *g));
        let old_df = self
            .default_factories
            .lock()
            .ok()
            .map(|mut g| std::mem::take(&mut *g));
        let old_mc = self
            .model_classes
            .lock()
            .ok()
            .map(|mut g| std::mem::take(&mut *g));
        // Drop displaced Python references strictly AFTER releasing all leaf locks.
        drop((old_v, old_s, old_c, old_e, old_dv, old_df, old_mc));
    }
}

/// Rust-backed base class for `stury.Model` subclasses.
///
/// Declared `#[pyclass(frozen, subclass, module = "stury")]` so PyO3 eliminates `PyCell` borrow
/// contention on free-threaded Python (`3.13t`/`3.14t`). Logical mutability (`frozen=False`
/// default vs `frozen=True`) is enforced by `is_frozen` in field mutation helpers.
#[pyclass(frozen, subclass, module = "stury")]
pub struct _ModelBase {
    slots: Mutex<Vec<Py<PyAny>>>,
    fields_set: AtomicU64,
    fields_set_ovf: Mutex<Option<Vec<u64>>>,
    extra: Mutex<Option<Py<PyDict>>>,
    is_frozen: bool,
    compiled: Mutex<Option<Py<_CompiledModel>>>,
}

impl _ModelBase {
    /// Initializes internal model slots on a freshly allocated `_ModelBase` subclass instance.
    pub fn populate(
        &self,
        slots: Vec<Py<PyAny>>,
        fields_set_lo: u64,
        fields_set_ovf: Option<Vec<u64>>,
        extra: Option<Py<PyDict>>,
        compiled: Py<_CompiledModel>,
    ) {
        let old_slots = self
            .slots
            .lock()
            .ok()
            .map(|mut g| std::mem::replace(&mut *g, slots));
        self.fields_set.store(fields_set_lo, Ordering::Release);
        if let Ok(mut ovf) = self.fields_set_ovf.lock() {
            *ovf = fields_set_ovf;
        }
        let old_extra = self
            .extra
            .lock()
            .ok()
            .and_then(|mut g| std::mem::replace(&mut *g, extra));
        let old_compiled = self
            .compiled
            .lock()
            .ok()
            .and_then(|mut g| g.replace(compiled));
        // Drop displaced Python references strictly AFTER releasing all leaf locks.
        drop((old_slots, old_extra, old_compiled));
    }

    pub fn get_slot(&self, py: Python<'_>, idx: usize) -> Option<Py<PyAny>> {
        self.slots
            .lock()
            .ok()
            .and_then(|g| g.get(idx).map(|o| o.clone_ref(py)))
    }

    pub fn snapshot_slots(&self, py: Python<'_>) -> Vec<Py<PyAny>> {
        self.slots
            .lock()
            .ok()
            .map(|g| g.iter().map(|o| o.clone_ref(py)).collect())
            .unwrap_or_default()
    }

    pub fn set_slot_unchecked(&self, idx: usize, val: Py<PyAny>) -> bool {
        let mut displaced = None;
        let ok = if let Ok(mut g) = self.slots.lock() {
            if let Some(slot) = g.get_mut(idx) {
                displaced = Some(std::mem::replace(slot, val));
                true
            } else {
                false
            }
        } else {
            false
        };
        // Drop displaced ref strictly AFTER releasing leaf lock.
        drop(displaced);
        if ok {
            self.mark_field_set(idx);
        }
        ok
    }

    pub fn mark_field_set(&self, idx: usize) {
        if idx < 64 {
            self.fields_set.fetch_or(1u64 << idx, Ordering::Release);
        } else {
            let word = (idx - 64) / 64;
            let bit = (idx - 64) % 64;
            if let Ok(mut ovf) = self.fields_set_ovf.lock() {
                let vec = ovf.get_or_insert_with(Vec::new);
                if vec.len() <= word {
                    vec.resize(word + 1, 0);
                }
                vec[word] |= 1u64 << bit;
            }
        }
    }

    pub fn is_field_set(&self, idx: usize) -> bool {
        if idx < 64 {
            (self.fields_set.load(Ordering::Acquire) & (1u64 << idx)) != 0
        } else {
            let word = (idx - 64) / 64;
            let bit = (idx - 64) % 64;
            self.fields_set_ovf
                .lock()
                .ok()
                .and_then(|ovf| ovf.as_ref()?.get(word).copied())
                .is_some_and(|w| (w & (1u64 << bit)) != 0)
        }
    }

    pub fn fields_set_count(&self) -> usize {
        let mut count = self.fields_set.load(Ordering::Acquire).count_ones() as usize;
        if let Ok(ovf) = self.fields_set_ovf.lock()
            && let Some(words) = ovf.as_ref()
        {
            for &w in words {
                count += w.count_ones() as usize;
            }
        }
        count
    }

    pub fn extra_clone(&self, py: Python<'_>) -> Option<Py<PyDict>> {
        self.extra
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|d| d.clone_ref(py)))
    }

    pub fn get_or_init_extra(&self, py: Python<'_>) -> PyResult<Py<PyDict>> {
        if let Some(d) = self.extra_clone(py) {
            return Ok(d);
        }
        let fresh = PyDict::new(py).unbind();
        let mut displaced = None;
        let out = if let Ok(mut g) = self.extra.lock() {
            if let Some(existing) = g.as_ref() {
                displaced = Some(fresh);
                existing.clone_ref(py)
            } else {
                let ret = fresh.clone_ref(py);
                *g = Some(fresh);
                ret
            }
        } else {
            fresh
        };
        drop(displaced);
        Ok(out)
    }

    pub fn compiled_clone(&self, py: Python<'_>) -> Option<Py<_CompiledModel>> {
        self.compiled
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|c| c.clone_ref(py)))
    }
}

#[pymethods]
impl _ModelBase {
    #[new]
    #[pyo3(signature = (is_frozen=false, *_args, **_kwargs))]
    fn new(
        is_frozen: bool,
        _args: &Bound<'_, pyo3::types::PyTuple>,
        _kwargs: Option<&Bound<'_, pyo3::types::PyDict>>,
    ) -> Self {
        Self {
            slots: Mutex::new(Vec::new()),
            fields_set: AtomicU64::new(0),
            fields_set_ovf: Mutex::new(None),
            extra: Mutex::new(None),
            is_frozen,
            compiled: Mutex::new(None),
        }
    }

    fn _stury_get_slot(&self, py: Python<'_>, idx: usize) -> PyResult<Py<PyAny>> {
        self.get_slot(py, idx)
            .ok_or_else(|| PyAttributeError::new_err(format!("slot index {idx} out of range")))
    }

    fn _stury_set_slot(
        &self,
        _py: Python<'_>,
        idx: usize,
        val: Py<PyAny>,
        field_frozen: bool,
    ) -> PyResult<()> {
        if self.is_frozen || field_frozen {
            return Err(PyAttributeError::new_err("model instance is frozen"));
        }
        if !self.set_slot_unchecked(idx, val) {
            return Err(PyAttributeError::new_err(format!(
                "slot index {idx} out of range"
            )));
        }
        Ok(())
    }

    fn _stury_fields_set_indices(&self) -> Vec<usize> {
        let mut out = Vec::new();
        let mut lo = self.fields_set.load(Ordering::Acquire);
        while lo != 0 {
            let tz = lo.trailing_zeros() as usize;
            out.push(tz);
            lo &= lo - 1;
        }
        if let Ok(ovf) = self.fields_set_ovf.lock()
            && let Some(words) = ovf.as_ref()
        {
            for (wi, &word) in words.iter().enumerate() {
                let mut w = word;
                while w != 0 {
                    let tz = w.trailing_zeros() as usize;
                    out.push(64 + wi * 64 + tz);
                    w &= w - 1;
                }
            }
        }
        out
    }

    fn _stury_get_extra(&self, py: Python<'_>) -> Option<Py<PyDict>> {
        self.extra_clone(py)
    }

    fn _stury_set_extra_item(&self, py: Python<'_>, key: &str, val: Py<PyAny>) -> PyResult<()> {
        if self.is_frozen {
            return Err(PyAttributeError::new_err("model instance is frozen"));
        }
        let d = self.get_or_init_extra(py)?;
        d.bind(py).set_item(key, val)?;
        Ok(())
    }

    fn _stury_is_frozen(&self) -> bool {
        self.is_frozen
    }

    fn _stury_compiled(&self, py: Python<'_>) -> Option<Py<_CompiledModel>> {
        self.compiled_clone(py)
    }

    fn _stury_snapshot_slots(&self, py: Python<'_>) -> Vec<Py<PyAny>> {
        self.snapshot_slots(py)
    }

    fn _stury_restore_state(
        &self,
        slots: Vec<Py<PyAny>>,
        fields_set: Vec<usize>,
        extra: Option<Py<PyDict>>,
        compiled: Option<Py<_CompiledModel>>,
    ) {
        let old_slots = self
            .slots
            .lock()
            .ok()
            .map(|mut g| std::mem::replace(&mut *g, slots));
        let mut lo = 0u64;
        let mut ovf_vec: Option<Vec<u64>> = None;
        for idx in fields_set {
            if idx < 64 {
                lo |= 1u64 << idx;
            } else {
                let word = (idx - 64) / 64;
                let bit = (idx - 64) % 64;
                let v = ovf_vec.get_or_insert_with(Vec::new);
                if v.len() <= word {
                    v.resize(word + 1, 0);
                }
                v[word] |= 1u64 << bit;
            }
        }
        self.fields_set.store(lo, Ordering::Release);
        if let Ok(mut ovf) = self.fields_set_ovf.lock() {
            *ovf = ovf_vec;
        }
        let old_extra = self
            .extra
            .lock()
            .ok()
            .and_then(|mut g| std::mem::replace(&mut *g, extra));
        let old_compiled = if let Some(c) = compiled {
            self.compiled.lock().ok().and_then(|mut g| g.replace(c))
        } else {
            None
        };
        // Drop displaced Python references strictly AFTER releasing all leaf locks.
        drop((old_slots, old_extra, old_compiled));
    }

    fn __traverse__(&self, visit: PyVisit<'_>) -> Result<(), PyTraverseError> {
        if let Ok(slots) = self.slots.try_lock() {
            for slot in slots.iter() {
                visit.call(slot)?;
            }
        }
        if let Ok(extra) = self.extra.try_lock()
            && let Some(d) = extra.as_ref()
        {
            visit.call(d)?;
        }
        if let Ok(compiled) = self.compiled.try_lock()
            && let Some(c) = compiled.as_ref()
        {
            visit.call(c)?;
        }
        Ok(())
    }

    fn __clear__(&self) {
        let old_slots = self.slots.lock().ok().map(|mut s| std::mem::take(&mut *s));
        let old_extra = self.extra.lock().ok().and_then(|mut e| e.take());
        let old_compiled = self.compiled.lock().ok().and_then(|mut c| c.take());
        // Drop displaced refs strictly AFTER releasing leaf locks!
        drop((old_slots, old_extra, old_compiled));
    }
}
