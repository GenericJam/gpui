// GPUI-ELIXIR PATCH: AccessKit TextRun children and TextSelection for text inputs (#108).
use gpui::{A11ySubtreeBuilder, Role, accesskit};

/// One logical paragraph of a text input, ready to emit as an AccessKit
/// [`Role::TextRun`] child.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct A11yTextRun {
    pub value: String,
    /// UTF-8 byte length of each character in `value`, as required by AccessKit.
    /// CRLF (`\r\n`) is counted as a single 2-byte character per AccessKit's contract.
    pub character_lengths: Vec<u8>,
}

/// Snapshot of a text input's [`Role::TextRun`] children and optional
/// [`accesskit::TextSelection`], built only while accessibility is active.
///
/// `character_positions`, `character_widths`, and `word_starts` are omitted:
/// AccessKit documents positions and widths as optional, and `InputState::last_layout`
/// only holds visible lines from the previous paint without per-character width arrays.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InputA11yText {
    pub runs: Vec<A11yTextRun>,
    /// `((anchor_run, anchor_char), (focus_run, focus_char))`.
    pub selection: Option<((usize, usize), (usize, usize))>,
}

impl InputA11yText {
    /// Emits each run as a synthetic `Role::TextRun` child with a node id derived
    /// stably from the parent input's node id, sets `text_selection` on the
    /// parent node, and returns the emitted run node ids in paragraph order.
    pub fn write_to(self, builder: &mut A11ySubtreeBuilder) -> Vec<accesskit::NodeId> {
        let mut run_ids = Vec::with_capacity(self.runs.len());
        for (index, run_data) in self.runs.into_iter().enumerate() {
            let run_id = builder.synthetic_node_id(("text-run", index));
            let mut run = accesskit::Node::new(Role::TextRun);
            run.set_value(run_data.value);
            run.set_character_lengths(run_data.character_lengths);
            builder.push_child(run_id, run);
            run_ids.push(run_id);
        }

        if let Some(((anchor_run, anchor_char), (focus_run, focus_char))) = self.selection {
            if let (Some(&anchor_id), Some(&focus_id)) =
                (run_ids.get(anchor_run), run_ids.get(focus_run))
            {
                builder
                    .parent_node()
                    .set_text_selection(accesskit::TextSelection {
                        anchor: accesskit::TextPosition {
                            node: anchor_id,
                            character_index: anchor_char,
                        },
                        focus: accesskit::TextPosition {
                            node: focus_id,
                            character_index: focus_char,
                        },
                    });
            }
        }
        run_ids
    }
}

/// Whether `role` is a text input role whose text content should be exposed via
/// AccessKit [`Role::TextRun`] children. Excludes [`Role::PasswordInput`] (so
/// secret text is never exposed) and non-input roles such as
/// [`Role::GenericContainer`].
pub fn is_exposed_text_input_role(role: Role) -> bool {
    matches!(
        role,
        Role::TextInput
            | Role::MultilineTextInput
            | Role::SearchInput
            | Role::DateInput
            | Role::DateTimeInput
            | Role::WeekInput
            | Role::MonthInput
            | Role::TimeInput
            | Role::EmailInput
            | Role::NumberInput
            | Role::PhoneNumberInput
            | Role::UrlInput
            | Role::EditableComboBox
            | Role::SpinButton
    )
}

/// Splits `text` into paragraph `TextRun`s (keeping trailing LF/CRLF on each
/// line and always emitting at least one run, including for empty text or a
/// trailing newline) and maps an optional `(anchor_byte, focus_byte)` selection
/// into `(run_index, character_index)` positions.
pub fn build_text_runs(text: &str, selection: Option<(usize, usize)>) -> InputA11yText {
    let (runs, line_starts) = split_text_runs(text);

    let selection = selection.map(|(anchor, focus)| {
        (
            byte_offset_to_position(&runs, &line_starts, anchor),
            byte_offset_to_position(&runs, &line_starts, focus),
        )
    });

    InputA11yText { runs, selection }
}

/// Converts a `(run_index, character_index)` AccessKit text position back into a
/// UTF-8 byte offset in `text`, clamping out-of-range run or character indices so
/// the offset always lands on a valid character boundary (never splitting CRLF).
pub fn position_to_byte_offset(text: &str, run_index: usize, character_index: usize) -> usize {
    let (runs, line_starts) = split_text_runs(text);
    position_to_byte_offset_in_runs(&runs, &line_starts, run_index, character_index)
}

/// Converts an AccessKit [`accesskit::TextSelection`] whose positions reference
/// `run_ids` into `(anchor_byte, focus_byte)` offsets in `text`, preserving
/// selection direction. Returns `None` if either endpoint's node id is unknown.
pub fn text_selection_to_byte_offsets(
    text: &str,
    run_ids: &[accesskit::NodeId],
    selection: &accesskit::TextSelection,
) -> Option<(usize, usize)> {
    let anchor_run = run_ids.iter().position(|&id| id == selection.anchor.node)?;
    let focus_run = run_ids.iter().position(|&id| id == selection.focus.node)?;
    let (runs, line_starts) = split_text_runs(text);
    Some((
        position_to_byte_offset_in_runs(
            &runs,
            &line_starts,
            anchor_run,
            selection.anchor.character_index,
        ),
        position_to_byte_offset_in_runs(
            &runs,
            &line_starts,
            focus_run,
            selection.focus.character_index,
        ),
    ))
}

fn split_text_runs(text: &str) -> (Vec<A11yTextRun>, Vec<(usize, usize)>) {
    let mut runs = Vec::new();
    let mut line_starts = Vec::new();
    let mut start = 0usize;

    for (index, byte) in text.bytes().enumerate() {
        if byte == b'\n' {
            let end = index + 1;
            line_starts.push((start, end));
            runs.push(build_run(&text[start..end]));
            start = end;
        }
    }
    line_starts.push((start, text.len()));
    runs.push(build_run(&text[start..]));

    (runs, line_starts)
}

fn position_to_byte_offset_in_runs(
    runs: &[A11yTextRun],
    line_starts: &[(usize, usize)],
    run_index: usize,
    character_index: usize,
) -> usize {
    if let (Some(run), Some(&(start, _end))) = (runs.get(run_index), line_starts.get(run_index)) {
        let consumed: usize = run
            .character_lengths
            .iter()
            .take(character_index)
            .map(|&len| usize::from(len))
            .sum();
        start + consumed
    } else {
        line_starts.last().map_or(0, |&(_, end)| end)
    }
}

fn build_run(line: &str) -> A11yTextRun {
    let mut character_lengths = Vec::with_capacity(line.len());
    let mut chars = line.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\r' && chars.peek() == Some(&'\n') {
            chars.next();
            character_lengths.push(2);
        } else {
            character_lengths.push(ch.len_utf8() as u8);
        }
    }
    A11yTextRun {
        value: line.to_string(),
        character_lengths,
    }
}

fn byte_offset_to_position(
    runs: &[A11yTextRun],
    line_starts: &[(usize, usize)],
    byte_offset: usize,
) -> (usize, usize) {
    let last_idx = runs.len() - 1;
    for (run_idx, &(start, end)) in line_starts.iter().enumerate() {
        if byte_offset < end || run_idx == last_idx {
            let rel = byte_offset.saturating_sub(start);
            let mut consumed = 0usize;
            let mut char_idx = 0usize;
            for &len in &runs[run_idx].character_lengths {
                let next = consumed + usize::from(len);
                if rel < next {
                    return (run_idx, char_idx);
                }
                consumed = next;
                char_idx += 1;
            }
            return (run_idx, char_idx);
        }
    }
    (last_idx, runs[last_idx].character_lengths.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_text_produces_single_empty_run_and_zero_caret() {
        let built = build_text_runs("", Some((0, 0)));
        assert_eq!(
            built.runs,
            vec![A11yTextRun {
                value: String::new(),
                character_lengths: vec![],
            }]
        );
        assert_eq!(built.selection, Some(((0, 0), (0, 0))));
    }

    #[test]
    fn multibyte_utf8_character_lengths_and_selection() {
        let text = "héllo 😀";
        // h(1) é(2) l(1) l(1) o(1) ' '(1) 😀(4) = 11 bytes
        let built = build_text_runs(text, Some((3, text.len())));
        assert_eq!(built.runs.len(), 1);
        assert_eq!(built.runs[0].value, text);
        assert_eq!(built.runs[0].character_lengths, vec![1, 2, 1, 1, 1, 1, 4]);
        let total: usize = built.runs[0]
            .character_lengths
            .iter()
            .map(|&l| usize::from(l))
            .sum();
        assert_eq!(total, text.len());
        assert_eq!(built.selection, Some(((0, 2), (0, 7))));

        // Mid-character byte offsets clamp cleanly to the character's start index.
        let mid = build_text_runs(text, Some((2, 9)));
        assert_eq!(mid.selection, Some(((0, 1), (0, 6))));
    }

    #[test]
    fn multiline_lf_and_trailing_newline_and_reversed_selection() {
        let text = "a\né\n";
        let built = build_text_runs(text, Some((text.len(), 1)));
        assert_eq!(
            built.runs,
            vec![
                A11yTextRun {
                    value: "a\n".to_string(),
                    character_lengths: vec![1, 1],
                },
                A11yTextRun {
                    value: "é\n".to_string(),
                    character_lengths: vec![2, 1],
                },
                A11yTextRun {
                    value: String::new(),
                    character_lengths: vec![],
                },
            ]
        );
        // Byte 5 (end, after second '\n') is run 2 char 0; byte 1 is on the first '\n'.
        assert_eq!(built.selection, Some(((2, 0), (0, 1))));
    }

    #[test]
    fn crlf_counts_as_single_two_byte_character() {
        let text = "ab\r\nc";
        let built = build_text_runs(text, Some((2, 4)));
        assert_eq!(
            built.runs,
            vec![
                A11yTextRun {
                    value: "ab\r\n".to_string(),
                    character_lengths: vec![1, 1, 2],
                },
                A11yTextRun {
                    value: "c".to_string(),
                    character_lengths: vec![1],
                },
            ]
        );
        // Byte 2 is on CRLF (char index 2); byte 4 is at 'c' (run 1 char 0).
        assert_eq!(built.selection, Some(((0, 2), (1, 0))));

        // Byte 3 (between '\r' and '\n') clamps to the CRLF character index.
        let mid_crlf = build_text_runs(text, Some((3, 3)));
        assert_eq!(mid_crlf.selection, Some(((0, 2), (0, 2))));
    }

    #[test]
    fn password_and_generic_roles_are_not_exposed() {
        assert!(is_exposed_text_input_role(Role::TextInput));
        assert!(is_exposed_text_input_role(Role::MultilineTextInput));
        assert!(is_exposed_text_input_role(Role::EmailInput));
        assert!(is_exposed_text_input_role(Role::SearchInput));
        assert!(!is_exposed_text_input_role(Role::PasswordInput));
        assert!(!is_exposed_text_input_role(Role::GenericContainer));
        assert!(!is_exposed_text_input_role(Role::Button));
    }
}
