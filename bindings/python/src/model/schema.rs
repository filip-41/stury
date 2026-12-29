//! Draft 2020-12 JSON Schema emitter generated from pure-Rust [`ModelPlan`].

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use super::plan::{ModelPlan, PlanNode, PlanNodeId, StructPlan, StructPlanId};
use super::spec::{DefaultKind, ExtraMode, LiteralValue};

/// Escapes and quotes a UTF-8 string as an RFC 8259 JSON string literal.
pub fn write_json_str(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

/// Returns the cached Draft 2020-12 JSON Schema string for `plan`.
pub fn model_json_schema(plan: &ModelPlan) -> Arc<str> {
    if let Some(cached) = plan.json_schema.get() {
        return Arc::clone(cached);
    }
    let mut emitter = SchemaEmitter {
        plan,
        defs: Vec::new(),
        def_names: HashMap::new(),
        used_names: HashSet::new(),
        emitted_defs: HashSet::new(),
        in_progress: HashSet::new(),
    };
    let mut body = String::new();
    match plan.node(plan.root) {
        PlanNode::Struct(sid) => {
            emitter.emit_struct_inline(*sid, &mut body, true);
        }
        _ => {
            emitter.emit_node(plan.root, &mut body);
        }
    }

    let mut out = String::with_capacity(body.len() + 128);
    if let Some(inner) = body.strip_prefix('{') {
        out.push_str("{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\"");
        if !emitter.defs.is_empty() {
            out.push_str(",\"$defs\":{");
            for (i, (name, def_json)) in emitter.defs.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json_str(name, &mut out);
                out.push(':');
                out.push_str(def_json);
            }
            out.push('}');
        }
        if inner != "}" {
            out.push(',');
            out.push_str(inner);
        } else {
            out.push('}');
        }
    } else {
        out.push_str(&body);
    }

    let arc: Arc<str> = Arc::from(out);
    let _ = plan.json_schema.set(Arc::clone(&arc));
    arc
}

struct SchemaEmitter<'a> {
    plan: &'a ModelPlan,
    defs: Vec<(String, String)>,
    def_names: HashMap<StructPlanId, String>,
    used_names: HashSet<String>,
    emitted_defs: HashSet<StructPlanId>,
    in_progress: HashSet<StructPlanId>,
}

impl<'a> SchemaEmitter<'a> {
    fn unique_def_name(&mut self, sid: StructPlanId, base: &str) -> String {
        if let Some(existing) = self.def_names.get(&sid) {
            return existing.clone();
        }
        let name = if self.used_names.insert(base.to_owned()) {
            base.to_owned()
        } else {
            let mut suffix = 2usize;
            loop {
                let candidate = format!("{base}_{suffix}");
                if self.used_names.insert(candidate.clone()) {
                    break candidate;
                }
                suffix += 1;
            }
        };
        self.def_names.insert(sid, name.clone());
        name
    }

    fn emit_struct_ref(&mut self, sid: StructPlanId, out: &mut String) {
        // Root recursive reference uses RFC 6901 root pointer `"#"` so no dangling `$defs` entry is emitted.
        if matches!(self.plan.node(self.plan.root), PlanNode::Struct(root_sid) if *root_sid == sid)
            && self.in_progress.contains(&sid)
            && !self.emitted_defs.contains(&sid)
        {
            out.push_str("{\"$ref\":\"#\"}");
            return;
        }
        let base_name = self.plan.struct_plan(sid).name.as_ref().to_owned();
        let name = self.unique_def_name(sid, &base_name);
        if !self.emitted_defs.contains(&sid) && !self.in_progress.contains(&sid) {
            self.in_progress.insert(sid);
            let mut def = String::new();
            self.emit_struct_inline(sid, &mut def, false);
            self.in_progress.remove(&sid);
            self.emitted_defs.insert(sid);
            self.defs.push((name.clone(), def));
        }
        let mut ptr = String::from("#/$defs/");
        for ch in name.chars() {
            match ch {
                '~' => ptr.push_str("~0"),
                '/' => ptr.push_str("~1"),
                c => ptr.push(c),
            }
        }
        out.push_str("{\"$ref\":");
        write_json_str(&ptr, out);
        out.push('}');
    }

    fn emit_struct_inline(&mut self, sid: StructPlanId, out: &mut String, is_root: bool) {
        let sp: &StructPlan = self.plan.struct_plan(sid);
        if is_root {
            self.in_progress.insert(sid);
        }
        out.push_str("{\"type\":\"object\",\"title\":");
        write_json_str(sp.config.title.as_deref().unwrap_or(&sp.name), out);
        if let Some(ref desc) = sp.config.description {
            out.push_str(",\"description\":");
            write_json_str(desc, out);
        }

        out.push_str(",\"properties\":{");
        let mut required: Vec<&str> = Vec::new();
        for (i, fp) in sp.fields.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            let prop_name = fp
                .alias_display
                .as_deref()
                .or(fp.serialization_alias.as_deref())
                .unwrap_or(&fp.name);
            write_json_str(prop_name, out);
            out.push(':');
            let mut prop = String::new();
            self.emit_node(fp.node, &mut prop);
            if (fp.title.is_some() || fp.description.is_some())
                && let Some(stripped) = prop.strip_suffix('}')
            {
                let mut augmented = stripped.to_owned();
                let needs_comma = augmented.len() > 1;
                if let Some(ref t) = fp.title {
                    if needs_comma {
                        augmented.push(',');
                    }
                    augmented.push_str("\"title\":");
                    write_json_str(t, &mut augmented);
                }
                if let Some(ref d) = fp.description {
                    if needs_comma || fp.title.is_some() {
                        augmented.push(',');
                    }
                    augmented.push_str("\"description\":");
                    write_json_str(d, &mut augmented);
                }
                augmented.push('}');
                out.push_str(&augmented);
            } else {
                out.push_str(&prop);
            }
            if matches!(fp.default, DefaultKind::Required) {
                required.push(prop_name);
            }
        }
        out.push('}');

        if !required.is_empty() {
            out.push_str(",\"required\":[");
            for (i, r) in required.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_json_str(r, out);
            }
            out.push(']');
        }

        match sp.config.extra {
            ExtraMode::Forbid => out.push_str(",\"additionalProperties\":false"),
            ExtraMode::Allow => out.push_str(",\"additionalProperties\":true"),
            ExtraMode::Ignore => {}
        }
        out.push('}');
        if is_root {
            self.in_progress.remove(&sid);
        }
    }

    fn emit_num_constraints(
        c: &super::spec::NumConstraints,
        out: &mut String,
        has_prev: &mut bool,
    ) {
        let mut push_num = |key: &str, v: f64| {
            if !v.is_finite() {
                return;
            }
            if *has_prev {
                out.push(',');
            }
            *has_prev = true;
            out.push('"');
            out.push_str(key);
            out.push_str("\":");
            out.push_str(&v.to_string());
        };
        if let Some(v) = c.gt {
            push_num("exclusiveMinimum", v);
        }
        if let Some(v) = c.ge {
            push_num("minimum", v);
        }
        if let Some(v) = c.lt {
            push_num("exclusiveMaximum", v);
        }
        if let Some(v) = c.le {
            push_num("maximum", v);
        }
        if let Some(v) = c.multiple_of
            && v > 0.0
        {
            push_num("multipleOf", v);
        }
    }

    fn emit_literal(val: &LiteralValue, out: &mut String) {
        match val {
            LiteralValue::Null => out.push_str("null"),
            LiteralValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            LiteralValue::Int(i) => out.push_str(&i.to_string()),
            LiteralValue::Str(s) => write_json_str(s, out),
            LiteralValue::Bytes(b) => write_json_str(&String::from_utf8_lossy(b), out),
        }
    }

    fn emit_node(&mut self, id: PlanNodeId, out: &mut String) {
        match self.plan.node(id) {
            PlanNode::Any => out.push_str("{}"),
            PlanNode::None => out.push_str("{\"type\":\"null\"}"),
            PlanNode::Bool { .. } => out.push_str("{\"type\":\"boolean\"}"),
            PlanNode::Int { constraints, .. } => {
                out.push_str("{\"type\":\"integer\"");
                let mut prev = true;
                Self::emit_num_constraints(constraints, out, &mut prev);
                out.push('}');
            }
            PlanNode::Float { constraints, .. } => {
                out.push_str("{\"type\":\"number\"");
                let mut prev = true;
                Self::emit_num_constraints(constraints, out, &mut prev);
                out.push('}');
            }
            PlanNode::Decimal { constraints, .. } => {
                out.push_str("{\"anyOf\":[{\"type\":\"number\"},{\"type\":\"string\"}]");
                let mut prev = true;
                Self::emit_num_constraints(constraints, out, &mut prev);
                out.push('}');
            }
            PlanNode::Str { constraints, .. } => {
                out.push_str("{\"type\":\"string\"");
                if let Some(n) = constraints.min_len {
                    out.push_str(&format!(",\"minLength\":{n}"));
                }
                if let Some(n) = constraints.max_len {
                    out.push_str(&format!(",\"maxLength\":{n}"));
                }
                if let Some(ref p) = constraints.pattern_src {
                    out.push_str(",\"pattern\":");
                    write_json_str(p, out);
                }
                if let Some(ref f) = constraints.format {
                    out.push_str(",\"format\":");
                    write_json_str(f, out);
                }
                out.push('}');
            }
            PlanNode::Bytes { constraints, .. } => {
                out.push_str("{\"type\":\"string\",\"format\":\"byte\"");
                if let Some(n) = constraints.min_len {
                    out.push_str(&format!(",\"minLength\":{n}"));
                }
                if let Some(n) = constraints.max_len {
                    out.push_str(&format!(",\"maxLength\":{n}"));
                }
                out.push('}');
            }
            PlanNode::Date { .. } => out.push_str("{\"type\":\"string\",\"format\":\"date\"}"),
            PlanNode::DateTime { .. } => {
                out.push_str("{\"type\":\"string\",\"format\":\"date-time\"}")
            }
            PlanNode::Time { .. } => out.push_str("{\"type\":\"string\",\"format\":\"time\"}"),
            PlanNode::TimeDelta { .. } => {
                out.push_str("{\"type\":\"string\",\"format\":\"duration\"}")
            }
            PlanNode::Uuid { .. } => out.push_str("{\"type\":\"string\",\"format\":\"uuid\"}"),
            PlanNode::Path { .. } => out.push_str("{\"type\":\"string\"}"),
            PlanNode::Literal(vals) => {
                if vals.len() == 1 {
                    out.push_str("{\"const\":");
                    Self::emit_literal(&vals[0], out);
                    out.push('}');
                } else {
                    out.push_str("{\"enum\":[");
                    for (i, v) in vals.iter().enumerate() {
                        if i > 0 {
                            out.push(',');
                        }
                        Self::emit_literal(v, out);
                    }
                    out.push_str("]}");
                }
            }
            PlanNode::Enum { values, .. } => {
                if values.is_empty() {
                    out.push_str("{}");
                } else {
                    out.push_str("{\"enum\":[");
                    for (i, v) in values.iter().enumerate() {
                        if i > 0 {
                            out.push(',');
                        }
                        Self::emit_literal(v, out);
                    }
                    out.push_str("]}");
                }
            }
            PlanNode::List { item, constraints } => {
                out.push_str("{\"type\":\"array\",\"items\":");
                self.emit_node(*item, out);
                if let Some(n) = constraints.min_len {
                    out.push_str(&format!(",\"minItems\":{n}"));
                }
                if let Some(n) = constraints.max_len {
                    out.push_str(&format!(",\"maxItems\":{n}"));
                }
                out.push('}');
            }
            PlanNode::Set { item, constraints } | PlanNode::FrozenSet { item, constraints } => {
                out.push_str("{\"type\":\"array\",\"uniqueItems\":true,\"items\":");
                self.emit_node(*item, out);
                if let Some(n) = constraints.min_len {
                    out.push_str(&format!(",\"minItems\":{n}"));
                }
                if let Some(n) = constraints.max_len {
                    out.push_str(&format!(",\"maxItems\":{n}"));
                }
                out.push('}');
            }
            PlanNode::Tuple {
                items,
                variadic,
                constraints,
            } => {
                out.push_str("{\"type\":\"array\"");
                if *variadic {
                    if let Some(&first) = items.first() {
                        out.push_str(",\"items\":");
                        self.emit_node(first, out);
                    }
                    if let Some(n) = constraints.min_len {
                        out.push_str(&format!(",\"minItems\":{n}"));
                    }
                    if let Some(n) = constraints.max_len {
                        out.push_str(&format!(",\"maxItems\":{n}"));
                    }
                } else {
                    out.push_str(",\"prefixItems\":[");
                    for (i, &it) in items.iter().enumerate() {
                        if i > 0 {
                            out.push(',');
                        }
                        self.emit_node(it, out);
                    }
                    let min_i = constraints.min_len.unwrap_or(items.len());
                    let max_i = constraints.max_len.unwrap_or(items.len());
                    out.push_str(&format!("],\"minItems\":{min_i},\"maxItems\":{max_i}"));
                }
                out.push('}');
            }
            PlanNode::Dict {
                value, constraints, ..
            } => {
                out.push_str("{\"type\":\"object\",\"additionalProperties\":");
                self.emit_node(*value, out);
                if let Some(n) = constraints.min_len {
                    out.push_str(&format!(",\"minProperties\":{n}"));
                }
                if let Some(n) = constraints.max_len {
                    out.push_str(&format!(",\"maxProperties\":{n}"));
                }
                out.push('}');
            }
            PlanNode::Union(arms) => {
                out.push_str("{\"anyOf\":[");
                for (i, &a) in arms.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    self.emit_node(a, out);
                }
                out.push_str("]}");
            }
            PlanNode::DiscriminatedUnion {
                discriminator,
                variants,
            } => {
                out.push_str("{\"oneOf\":[");
                for (i, (_, arm)) in variants.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    self.emit_node(*arm, out);
                }
                out.push_str("],\"discriminator\":{\"propertyName\":");
                write_json_str(discriminator, out);
                out.push_str("}}");
            }
            PlanNode::Struct(sid) => self.emit_struct_ref(*sid, out),
        }
    }
}
