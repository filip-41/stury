//! Markup & config format library benchmarks (YAML, TOML, XML, HTML5, HCL, INI, Dotenv,
//! Properties, Lua, streaming HTML5 rewrite, and cross-format validated typed models) comparing
//! `stury` against `saphyr`, `serde_yaml_ng`, `toml`, `roxmltree`, `quick-xml`, and `lol_html`.

use std::fs;
use std::path::Path;

use saphyr::LoadableYamlNode as _;
use serde::Deserialize;
use stury::formats::{html, toml as stury_toml, xml as stury_xml, yaml as stury_yaml};
use stury::model::typed_model::{IssueList, ValidationIssue};
use stury::ops::html_rewrite::{HtmlRewriter, RewriterConfig};
use stury::{FormatId, SturyDecode, SturyModel};

use crate::model::CaseRecord;
use crate::timing::{BenchConfig, ProbeOutcome, check_case_parity, measure_lib};

fn validate_services(cfg: &ServiceConfig, issues: &mut IssueList) {
    for (i, s) in cfg.services.iter().enumerate() {
        let mut sub: Vec<ValidationIssue> = Vec::new();
        s.validate_into(&format!("/services/{i}"), &mut sub);
        for iss in sub {
            issues.push(iss);
        }
    }
}

#[derive(Debug, Deserialize, SturyDecode, SturyModel)]
#[stury(after = "validate_services")]
struct ServiceConfig {
    #[stury(min_length = 2)]
    cluster: String,
    #[stury(minimum = 1, maximum = 1000)]
    replicas: i64,
    services: Vec<ServiceEntry>,
}

#[derive(Debug, Deserialize, SturyDecode, SturyModel)]
struct ServiceEntry {
    #[stury(minimum = 0)]
    id: i64,
    #[stury(min_length = 3, max_length = 64)]
    name: String,
    #[stury(min_length = 2)]
    region: String,
    #[stury(minimum = 1, maximum = 65535)]
    port: i64,
    #[stury(minimum = 1, maximum = 100)]
    replicas: i64,
    tls: bool,
}

fn validate_and_digest_service_config(cfg: &ServiceConfig) -> u64 {
    assert!(cfg.cluster.len() >= 2);
    assert!((1..=1000).contains(&cfg.replicas));
    let mut sum = (cfg.cluster.len() as u64)
        .wrapping_add(cfg.replicas as u64)
        .wrapping_add(cfg.services.len() as u64);
    for s in &cfg.services {
        assert!(s.id >= 0);
        assert!((3..=64).contains(&s.name.len()));
        assert!(s.region.len() >= 2);
        assert!((1..=65535).contains(&s.port));
        assert!((1..=100).contains(&s.replicas));
        sum = sum
            .wrapping_add(s.id as u64)
            .wrapping_add(s.name.len() as u64)
            .wrapping_add(s.region.len() as u64)
            .wrapping_add(s.port as u64)
            .wrapping_add(s.replicas as u64)
            .wrapping_add(u64::from(s.tls));
    }
    sum
}

fn digest_service_config(cfg: &ServiceConfig) -> u64 {
    let mut sum = (cfg.cluster.len() as u64)
        .wrapping_add(cfg.replicas as u64)
        .wrapping_add(cfg.services.len() as u64);
    for s in &cfg.services {
        sum = sum
            .wrapping_add(s.id as u64)
            .wrapping_add(s.name.len() as u64)
            .wrapping_add(s.region.len() as u64)
            .wrapping_add(s.port as u64)
            .wrapping_add(s.replicas as u64)
            .wrapping_add(u64::from(s.tls));
    }
    sum
}

pub fn run(fixtures_dir: &Path, cfg: BenchConfig) -> Result<Vec<CaseRecord>, String> {
    let mut cases = Vec::new();
    let stury_ver = stury::VERSION;

    // 1. YAML parse: stury vs saphyr vs serde_yaml_ng
    {
        let data = fs::read(fixtures_dir.join("config.yaml"))
            .map_err(|e| format!("read config.yaml: {e}"))?;
        let text = std::str::from_utf8(&data).map_err(|e| format!("utf8 config.yaml: {e}"))?;
        let len = data.len() as u64;

        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let tape = stury_yaml::parse_yaml_to_tape(&data).expect("stury yaml tape");
            let top = tape.container_len(0).unwrap_or(0) as u64;
            ProbeOutcome::count(top)
        }));
        entries.push(measure_lib("saphyr", Some("0.3"), len, cfg, || {
            let docs = saphyr::Yaml::load_from_str(text).expect("saphyr yaml");
            let top = docs
                .first()
                .and_then(|d| d.as_mapping())
                .map(|m| m.len() as u64)
                .unwrap_or(0);
            ProbeOutcome::count(top)
        }));
        entries.push(measure_lib("serde_yaml_ng", Some("0.10"), len, cfg, || {
            let v: serde_yaml_ng::Value = serde_yaml_ng::from_slice(&data).expect("serde_yaml_ng");
            let top = v.as_mapping().map(|m| m.len() as u64).unwrap_or(0);
            ProbeOutcome::count(top)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "yaml_parse_1500".into(),
            description:
                "YAML 1.2 parse of 1,500 service entries (stury vs saphyr vs serde_yaml_ng)".into(),
            input_bytes: len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 2. TOML parse: stury vs `toml` crate
    {
        let data = fs::read(fixtures_dir.join("config.toml"))
            .map_err(|e| format!("read config.toml: {e}"))?;
        let text = std::str::from_utf8(&data).map_err(|e| format!("utf8 config.toml: {e}"))?;
        let len = data.len() as u64;

        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let tape = stury_toml::parse_toml_tape(&data).expect("stury toml tape");
            let top = tape.container_len(0).unwrap_or(0) as u64;
            ProbeOutcome::count(top)
        }));
        entries.push(measure_lib("toml", Some("0.8"), len, cfg, || {
            let v: toml::Value = toml::from_str(text).expect("toml parse");
            let top = v.as_table().map(|t| t.len() as u64).unwrap_or(0);
            ProbeOutcome::count(top)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "toml_parse_1500".into(),
            description: "TOML parse of 1,500 package tables (stury vs toml crate)".into(),
            input_bytes: len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 3. XML parse: stury vs roxmltree vs quick-xml
    {
        let data = fs::read(fixtures_dir.join("catalog.xml"))
            .map_err(|e| format!("read catalog.xml: {e}"))?;
        let text = std::str::from_utf8(&data).map_err(|e| format!("utf8 catalog.xml: {e}"))?;
        let len = data.len() as u64;

        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let (tape, _) = stury_xml::parse_xml_to_tape(&data).expect("stury xml tape");
            let mut elems = 0u64;
            for n in tape.nodes() {
                if n.kind() == Some(stury::model::NodeKind::Element) {
                    elems += 1;
                }
            }
            ProbeOutcome::count(elems)
        }));
        entries.push(measure_lib("roxmltree", Some("0.21"), len, cfg, || {
            let doc = roxmltree::Document::parse(text).expect("roxmltree");
            let elems = doc.descendants().filter(|n| n.is_element()).count() as u64;
            ProbeOutcome::count(elems)
        }));
        entries.push(measure_lib("quick-xml", Some("0.42"), len, cfg, || {
            let mut reader = quick_xml::Reader::from_reader(data.as_slice());
            let mut buf = Vec::with_capacity(256);
            let mut elems = 0u64;
            loop {
                match reader.read_event_into(&mut buf).expect("quick-xml event") {
                    quick_xml::events::Event::Start(_) | quick_xml::events::Event::Empty(_) => {
                        elems += 1;
                    }
                    quick_xml::events::Event::Eof => break,
                    _ => {}
                }
                buf.clear();
            }
            ProbeOutcome::count(elems)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "xml_parse_6000".into(),
            description:
                "XML 1.0 parse + element count over 6,000 records (stury vs roxmltree vs quick-xml)"
                    .into(),
            input_bytes: len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 4. HTML5 parse
    {
        let data =
            fs::read(fixtures_dir.join("page.html")).map_err(|e| format!("read page.html: {e}"))?;
        let len = data.len() as u64;
        let entries = vec![measure_lib("stury", Some(stury_ver), len, cfg, || {
            let (tape, _) = html::parse_html(&data).expect("stury html");
            ProbeOutcome::count(tape.nodes().len() as u64)
        })];
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "html_parse_3000".into(),
            description: "WHATWG HTML5 parse over 3,000 article cards".into(),
            input_bytes: len,
            parity: "ok".into(),
            extra_note: None,
            entries,
        });
    }

    // 5. HCL, INI, Dotenv, Properties, Lua, JSONC, JSON5 validation/parse
    let config_specs = [
        (
            "hcl_validate_1000",
            "infra.hcl",
            FormatId::Hcl,
            "HCL2 validation over 1,000 resources",
        ),
        (
            "ini_validate_1500",
            "settings.ini",
            FormatId::Ini,
            "INI validation over 1,500 sections",
        ),
        (
            "dotenv_validate_3000",
            "app.env",
            FormatId::Dotenv,
            "Dotenv validation over 3,000 entries",
        ),
        (
            "properties_validate_3000",
            "messages.properties",
            FormatId::Properties,
            "Java .properties validation over 3,000 entries",
        ),
        (
            "lua_validate_1200",
            "manifest.lua",
            FormatId::Lua,
            "Lua 5.4 data table validation over 1,200 entries",
        ),
        (
            "jsonc_validate_1200",
            "logs.jsonc",
            FormatId::Jsonc,
            "JSONC validation over 1,200 entries",
        ),
        (
            "json5_validate_1200",
            "logs.json5",
            FormatId::Json5,
            "JSON5 validation over 1,200 entries",
        ),
    ];

    for (case_id, file, fmt, desc) in config_specs {
        let data = fs::read(fixtures_dir.join(file)).map_err(|e| format!("read {file}: {e}"))?;
        let len = data.len() as u64;
        let entries = vec![measure_lib("stury", Some(stury_ver), len, cfg, || {
            stury::validate(&data, fmt).expect("stury validate");
            ProbeOutcome::count(len)
        })];
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: case_id.into(),
            description: desc.into(),
            input_bytes: len,
            parity: "ok".into(),
            extra_note: None,
            entries,
        });
    }

    // 6. Streaming HTML5 rewriter (4 KiB chunks): stury HtmlRewriter vs lol_html (pure Rust)
    {
        let data = fs::read(fixtures_dir.join("page_edit_500.html"))
            .map_err(|e| format!("read page_edit_500.html: {e}"))?;
        let len = data.len() as u64;

        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let mut out = Vec::with_capacity(data.len() + 16_384);
            let mut rw = HtmlRewriter::new(RewriterConfig::default(), &mut out);
            rw.on_element("section.panel", |el| {
                el.set_attribute("data-state", "updated");
                Ok(())
            })
            .expect("stury on_element section");
            rw.on_element("h2.title", |el| {
                el.set_attribute("data-seen", "1");
                Ok(())
            })
            .expect("stury on_element h2");
            for chunk in data.chunks(4096) {
                rw.write(chunk).expect("stury rewrite chunk");
            }
            let out = rw.end().expect("stury rewrite end");
            ProbeOutcome::checksum(fnv1a(out)).with_bytes(out.len() as u64)
        }));
        entries.push(measure_lib("lol_html", Some("3.0"), len, cfg, || {
            let mut out = Vec::with_capacity(data.len() + 16_384);
            let mut rw = lol_html::HtmlRewriter::new(
                lol_html::Settings::new()
                    .append_element_content_handler(lol_html::element!("section.panel", |el| {
                        el.set_attribute("data-state", "updated")
                            .expect("lol set_attr section");
                        Ok(())
                    }))
                    .append_element_content_handler(lol_html::element!("h2.title", |el| {
                        el.set_attribute("data-seen", "1").expect("lol set_attr h2");
                        Ok(())
                    })),
                |c: &[u8]| out.extend_from_slice(c),
            );
            for chunk in data.chunks(4096) {
                rw.write(chunk).expect("lol rewrite chunk");
            }
            rw.end().expect("lol rewrite end");
            ProbeOutcome::checksum(fnv1a(&out)).with_bytes(out.len() as u64)
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "html_rewrite_stream_500".into(),
            description: "Streaming HTML5 rewrite (4 KiB chunks, 2 CSS handlers) on 500-section page (stury HtmlRewriter vs lol_html)".into(),
            input_bytes: len,
            parity,
            extra_note: Some("Byte-exact FNV-1a parity across rewritten output".into()),
            entries,
        });
    }

    // 7. Validated Typed Model (`#[derive(SturyModel)]` + cross-format YAML `TapeDecode`)
    {
        let data = fs::read(fixtures_dir.join("config.yaml"))
            .map_err(|e| format!("read config.yaml: {e}"))?;
        let len = data.len() as u64;

        let mut entries = Vec::new();
        entries.push(measure_lib("stury", Some(stury_ver), len, cfg, || {
            let tape = stury_yaml::parse_yaml_to_tape(&data).expect("yaml tape");
            let model = ServiceConfig::load_validated_tape(&tape).expect("yaml validated model");
            ProbeOutcome::checksum(digest_service_config(&model))
        }));
        entries.push(measure_lib("serde_yaml_ng", Some("0.10"), len, cfg, || {
            let model: ServiceConfig =
                serde_yaml_ng::from_slice(&data).expect("serde_yaml_ng decode");
            ProbeOutcome::checksum(validate_and_digest_service_config(&model))
        }));
        let parity = check_case_parity(&entries);
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "typed_model_yaml_1500".into(),
            description: "Cross-format YAML TapeDecode + SturyModel validation (1,500 services) vs serde_yaml_ng + manual checks".into(),
            input_bytes: len,
            parity,
            extra_note: None,
            entries,
        });
    }

    // 8. Markdown parse (500 sections, YAML frontmatter + fenced code + links)
    {
        let data =
            fs::read(fixtures_dir.join("config.md")).map_err(|e| format!("read config.md: {e}"))?;
        let len = data.len() as u64;
        let entries = vec![measure_lib("stury", Some(stury_ver), len, cfg, || {
            let (tape, _facts) =
                stury::formats::markdown::parse_markdown(&data).expect("stury markdown");
            ProbeOutcome::count(tape.nodes().len() as u64)
        })];
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "markdown_parse_500".into(),
            description:
                "Markdown MARKUP_TREE parse of 500 sections with frontmatter & code fences".into(),
            input_bytes: len,
            parity: "ok".into(),
            extra_note: None,
            entries,
        });
    }

    // 9. Textproto parse (1,500 service messages)
    {
        let data = fs::read(fixtures_dir.join("config.textproto"))
            .map_err(|e| format!("read config.textproto: {e}"))?;
        let len = data.len() as u64;
        let entries = vec![measure_lib("stury", Some(stury_ver), len, cfg, || {
            let tape = stury::formats::protobuf::parse_textproto(&data).expect("stury textproto");
            ProbeOutcome::count(tape.nodes().len() as u64)
        })];
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "textproto_parse_1500".into(),
            description: "Protocol Buffers TextFormat parse of 1,500 service entries".into(),
            input_bytes: len,
            parity: "ok".into(),
            extra_note: None,
            entries,
        });
    }

    // 10. Protobuf typed wire decode (4,000 log records)
    {
        let proto_src = fs::read_to_string(fixtures_dir.join("service.proto"))
            .map_err(|e| format!("read service.proto: {e}"))?;
        let schema = stury::formats::protobuf::parse_proto(&proto_src)
            .map_err(|e| format!("parse service.proto: {e}"))?;
        let data =
            fs::read(fixtures_dir.join("logs.pb")).map_err(|e| format!("read logs.pb: {e}"))?;
        let len = data.len() as u64;
        let entries = vec![measure_lib("stury", Some(stury_ver), len, cfg, || {
            let tape = stury::formats::protobuf::parse_wire_typed(&data, &schema, "bench.LogBatch")
                .expect("stury protobuf wire");
            ProbeOutcome::count(tape.nodes().len() as u64)
        })];
        cases.push(CaseRecord {
            suite: "markup_config".into(),
            case_id: "protobuf_wire_4000".into(),
            description: "Typed Protocol Buffers wire binary decode of 4,000 records".into(),
            input_bytes: len,
            parity: "ok".into(),
            extra_note: None,
            entries,
        });
    }

    Ok(cases)
}

fn fnv1a(bytes: &[u8]) -> u64 {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}
