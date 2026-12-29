#![no_main]

use std::sync::Arc;

use libfuzzer_sys::fuzz_target;
use stury::formats::markdown::{
    MarkdownOptions, MarkdownTableOptions, MarkdownView, MarkdownWriteOptions, inspect_markdown,
    parse_markdown_with_options, parse_markdown_with_sink, read_markdown_table_batches,
    validate_markdown, write_markdown_at,
};
use stury::host::{InlineExecutor, NeverCancel, OwnedReadAt};
use stury::model::{DemandSink, NodeKind, NodeRole, SinkAction, ValidateSink};

const MAX_FUZZ_INPUT: usize = 32_768;

struct ScriptedSink {
    budget: usize,
    action_byte: u8,
}

impl DemandSink for ScriptedSink {
    const CAN_SKIP: bool = true;
    type Regs = ();

    fn init_regs(&mut self) -> Self::Regs {}

    fn finish_regs(&mut self, _regs: Self::Regs) {}

    fn on_open(
        &mut self,
        regs: Self::Regs,
        _lo: u64,
        _kind: NodeKind,
        _role: NodeRole,
    ) -> (Self::Regs, SinkAction) {
        (regs, self.next_action(true))
    }

    fn on_close(
        &mut self,
        regs: Self::Regs,
        _close_offset: u64,
        _kind: NodeKind,
    ) -> (Self::Regs, SinkAction) {
        (regs, self.next_action(false))
    }

    fn on_scalar(
        &mut self,
        regs: Self::Regs,
        _lo: u64,
        _len: u32,
        _kind: NodeKind,
        _role: NodeRole,
        _flags: u16,
    ) -> (Self::Regs, SinkAction) {
        (regs, self.next_action(false))
    }

    fn on_scalar_bytes(
        &mut self,
        regs: Self::Regs,
        _bytes: &[u8],
        _kind: NodeKind,
        _role: NodeRole,
        _flags: u16,
    ) -> (Self::Regs, SinkAction) {
        (regs, self.next_action(false))
    }
}

impl ScriptedSink {
    fn next_action(&mut self, is_open: bool) -> SinkAction {
        if self.budget == 0 {
            return SinkAction::Stop;
        }
        self.budget -= 1;
        match (self.action_byte.wrapping_add(self.budget as u8)) % 16 {
            0 if is_open => SinkAction::SkipSubtree,
            1 => SinkAction::SkipRestOfContainer,
            2 => SinkAction::Stop,
            _ => SinkAction::Continue,
        }
    }
}

fuzz_target!(|data: &[u8]| {
    if data.len() < 2 || data.len() > MAX_FUZZ_INPUT {
        return;
    }
    let flags = data[0];
    let action_byte = data[1];
    let bytes = &data[2..];

    let opts = MarkdownOptions {
        max_depth: 64,
        max_nodes: 16_384,
        ..Default::default()
    };

    // 1. Streaming zero-DOM validation and inspect.
    let val_res = validate_markdown(bytes, &opts, &NeverCancel);
    let _ = inspect_markdown(bytes);

    // 2. ValidateSink via parse_markdown_with_sink must agree with validate_markdown.
    let mut vsink = ValidateSink;
    let sink_val = parse_markdown_with_sink(bytes, &opts, &NeverCancel, &mut vsink);
    assert_eq!(
        val_res.is_ok(),
        sink_val.is_ok(),
        "validate_markdown vs ValidateSink disagreement"
    );

    // 3. Skipping/stopping DemandSink stress.
    let mut ss = ScriptedSink {
        budget: 1 + (action_byte as usize),
        action_byte,
    };
    let _ = parse_markdown_with_sink(bytes, &opts, &NeverCancel, &mut ss);

    // 4. Full TreeTape parse and Markdown serializer roundtrip.
    if let Ok((tape, facts)) = parse_markdown_with_options(bytes, &opts, &NeverCancel) {
        let mut out = Vec::new();
        let wopts = MarkdownWriteOptions {
            preserve_styles: (flags & 1) != 0,
            max_width: if (flags & 2) != 0 { Some(60) } else { None },
            ..Default::default()
        };
        let _ = write_markdown_at(&tape, 0, facts.as_ref(), &wopts, &mut out);
    }

    // 5. Relational SQL views (`Sections`, `Tables`, `Code`, `Links`).
    let view = match flags & 3 {
        0 => MarkdownView::Sections,
        1 => MarkdownView::Tables,
        2 => MarkdownView::Code,
        _ => MarkdownView::Links,
    };
    let topts = MarkdownTableOptions {
        view,
        all_sheets: (flags & 4) != 0,
        all_strings: (flags & 8) != 0,
        ..Default::default()
    };
    let ra = Arc::new(OwnedReadAt::from_vec(bytes.to_vec()));
    let _ = read_markdown_table_batches(ra, &opts, &topts, &InlineExecutor, &NeverCancel);
});
