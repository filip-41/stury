//! Zero-DOM `DemandSink` streaming over structured `logfmt` and Apache/Nginx CLF access logs.
//!
//! Run with: `cargo run --example logfmt_stream`

use stury::formats::logfmt::{LogfmtOptions, stream_logfmt_zero_dom};
use stury::model::{DemandSink, NodeKind, NodeRole, SinkAction};

struct StatusCounter<'a> {
    src: &'a [u8],
    records: usize,
    errors_5xx: usize,
    in_status_value: bool,
}

impl StatusCounter<'_> {
    fn check_status(&mut self, bytes: &[u8]) {
        if self.in_status_value {
            if let Ok(s) = core::str::from_utf8(bytes)
                && let Ok(code) = s.parse::<u16>()
                && code >= 500
            {
                self.errors_5xx += 1;
            }
            self.in_status_value = false;
        }
    }
}

impl DemandSink for StatusCounter<'_> {
    const CAN_SKIP: bool = false;
    type Regs = ();

    fn init_regs(&mut self) {}
    fn finish_regs(&mut self, (): ()) {}

    fn on_open(&mut self, (): (), _lo: u64, kind: NodeKind, _role: NodeRole) -> ((), SinkAction) {
        if kind == NodeKind::Object {
            self.records += 1;
        }
        ((), SinkAction::Continue)
    }

    fn on_close(&mut self, (): (), _close_offset: u64, _kind: NodeKind) -> ((), SinkAction) {
        self.in_status_value = false;
        ((), SinkAction::Continue)
    }

    fn on_scalar(
        &mut self,
        (): (),
        lo: u64,
        len: u32,
        kind: NodeKind,
        role: NodeRole,
        _flags: u16,
    ) -> ((), SinkAction) {
        let slice = &self.src[lo as usize..lo as usize + len as usize];
        match role {
            NodeRole::Key => self.in_status_value = slice == b"status",
            NodeRole::Value if kind == NodeKind::Number => self.check_status(slice),
            _ => self.in_status_value = false,
        }
        ((), SinkAction::Continue)
    }

    fn on_scalar_bytes(
        &mut self,
        (): (),
        bytes: &[u8],
        kind: NodeKind,
        role: NodeRole,
        _flags: u16,
    ) -> ((), SinkAction) {
        match role {
            NodeRole::Key => self.in_status_value = bytes == b"status",
            NodeRole::Value if kind == NodeKind::Number => self.check_status(bytes),
            _ => self.in_status_value = false,
        }
        ((), SinkAction::Continue)
    }

    fn on_typed_scalar(
        &mut self,
        (): (),
        payload: u64,
        _meta: u32,
        kind: NodeKind,
        role: NodeRole,
        _flags: u16,
    ) -> ((), SinkAction) {
        if role == NodeRole::Value && self.in_status_value {
            let code = match kind {
                NodeKind::Int => payload as i64,
                NodeKind::Uint => payload as i64,
                _ => 0,
            };
            if code >= 500 {
                self.errors_5xx += 1;
            }
            self.in_status_value = false;
        }
        ((), SinkAction::Continue)
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let logs = concat!(
        "ts=2026-12-28T00:00:01Z level=info status=200 msg=\"ok\"\n",
        "ts=2026-12-28T00:00:02Z level=error status=502 msg=\"upstream timeout\"\n",
        "127.0.0.1 - ada [28/Dec/2026:00:00:03 +0000] \"GET /api HTTP/1.1\" 503 512\n",
        "127.0.0.1 - bob [28/Dec/2026:00:00:04 +0000] \"GET /health HTTP/1.1\" 200 15\n",
    );
    let mut counter = StatusCounter {
        src: logs.as_bytes(),
        records: 0,
        errors_5xx: 0,
        in_status_value: false,
    };
    let consumed = stream_logfmt_zero_dom(logs.as_bytes(), LogfmtOptions::default(), &mut counter)?;
    println!(
        "streamed {consumed} bytes: {} records, {} with status >= 500",
        counter.records, counter.errors_5xx
    );
    assert_eq!(counter.records, 4);
    assert_eq!(counter.errors_5xx, 2);
    Ok(())
}
