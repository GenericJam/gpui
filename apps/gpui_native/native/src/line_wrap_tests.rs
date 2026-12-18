//! Line breaking in the patched gpui (`compat/gpui`, `LineWrapper::is_wrap_opportunity`),
//! through both wrappers: `LineWrapper::wrap_line` and the shaped text `<text>` draws
//! (`WindowTextSystem::shape_text`). gpui's own unit tests don't build in the patched copy
//! (they read fonts it leaves out), so these run here, on gpui's no-op text system, where
//! every character is 6 px wide at a 10 px font size.

use crate::gpui::{
    font, px, LineFragment, NoopTextSystem, SharedString, TextRun, TextSystem, WindowTextSystem,
};
use std::sync::Arc;

const FONT_SIZE: f32 = 10.;
const CHAR_WIDTH: f32 = 6.;

type Wrap = fn(&str, usize) -> Vec<String>;

const WRAPPERS: [(&str, Wrap); 2] = [("wrap_line", wrap_line), ("shape_text", shape_text)];

fn text_system() -> Arc<TextSystem> {
    Arc::new(TextSystem::new(Arc::new(NoopTextSystem::new())))
}

/// The lines `LineWrapper::wrap_line` makes of `text`, `chars` characters wide.
fn wrap_line(text: &str, chars: usize) -> Vec<String> {
    let mut wrapper = text_system().line_wrapper(font("Test"), px(FONT_SIZE));
    let boundaries: Vec<usize> = wrapper
        .wrap_line(&[LineFragment::text(text)], px(CHAR_WIDTH * chars as f32))
        .map(|boundary| boundary.ix)
        .collect();
    lines(text, &boundaries)
}

/// The lines shaped text makes of `text`, `chars` characters wide.
fn shape_text(text: &str, chars: usize) -> Vec<String> {
    let system = WindowTextSystem::new(text_system());
    let run = TextRun {
        len: text.len(),
        font: font("Test"),
        ..Default::default()
    };
    let shaped = system
        .shape_text(
            SharedString::from(text.to_string()),
            px(FONT_SIZE),
            &[run],
            Some(px(CHAR_WIDTH * chars as f32)),
            None,
        )
        .expect("shaped");
    let line = &shaped[0];
    let boundaries: Vec<usize> = line
        .wrap_boundaries
        .iter()
        .map(|boundary| line.unwrapped_layout.runs[boundary.run_ix].glyphs[boundary.glyph_ix].index)
        .collect();
    lines(text, &boundaries)
}

/// `text` split before each boundary, without the spaces a line ends with.
fn lines(text: &str, boundaries: &[usize]) -> Vec<String> {
    let mut starts = vec![0];
    starts.extend_from_slice(boundaries);
    starts.push(text.len());
    starts
        .windows(2)
        .map(|range| text[range[0]..range[1]].trim_end_matches(' ').to_string())
        .collect()
}

const GLUE: [char; 3] = ['\u{00A0}', '\u{202F}', '\u{2060}'];
const SEPARATORS: [char; 4] = ['·', '•', '–', '—'];

/// Asserts that no line of `text`, wrapped at each width in `widths`, breaks next to
/// no-break glue or starts with a separator. The narrowest width fits the longest
/// unbreakable part with its space, so no break is forced inside a word.
fn assert_no_bad_breaks(text: &str, widths: std::ops::RangeInclusive<usize>) {
    for (name, wrap) in WRAPPERS {
        for chars in widths.clone() {
            let lines = wrap(text, chars);
            for (ix, line) in lines.iter().enumerate() {
                let next_starts_with_glue =
                    lines.get(ix + 1).is_some_and(|next| next.starts_with(GLUE));
                assert!(
                    !line.starts_with(GLUE)
                        && !line.ends_with(GLUE)
                        && !next_starts_with_glue
                        && !line.starts_with(SEPARATORS)
                        && !line.starts_with(['[', '(']),
                    "{name} broke {text:?} badly at {chars} characters: {lines:?}"
                );
            }
        }
    }
}

#[test]
fn separators_glued_with_no_break_spaces_stay_together() {
    let status = "Saved to Documents\u{00A0}·\u{00A0}ready for the next one\u{00A0}·\u{00A0}Undo";

    for (name, wrap) in WRAPPERS {
        // 150 px, as in a `w-[150px]` status line: it used to break before the first `·`.
        assert_eq!(
            wrap(status, 25),
            [
                "Saved to",
                "Documents\u{00A0}·\u{00A0}ready for",
                "the next one\u{00A0}·\u{00A0}Undo"
            ],
            "{name}"
        );
    }

    assert_no_bad_breaks(status, 18..=60);
}

#[test]
fn no_break_before_or_after_no_break_glue() {
    // Each glue character between a word and punctuation, which may otherwise start a line.
    for glue in GLUE {
        assert_no_bad_breaks(
            &format!("Footnote{glue}[1] and page{glue}(12) or{glue}·{glue}not"),
            13..=40,
        );
    }
}

#[test]
fn separators_do_not_start_a_line() {
    for (name, wrap) in WRAPPERS {
        // The line breaks after the separator's space instead of before the separator.
        assert_eq!(
            wrap("one two · three", 9),
            ["one", "two ·", "three"],
            "{name}"
        );
    }

    assert_no_bad_breaks(
        "Saved · ready • next – then — done · undo • redo – close — open",
        8..=40,
    );
}

#[test]
fn a_dash_between_words_breaks_after_it() {
    for (name, wrap) in WRAPPERS {
        assert_eq!(wrap("pages 120–135", 9), ["pages", "120–135"], "{name}");
        assert_eq!(wrap("pages 120–135", 10), ["pages 120–", "135"], "{name}");
        assert_eq!(wrap("pages120–135", 10), ["pages120–", "135"], "{name}");
    }
}

#[test]
fn cjk_and_latin_text_wrap_as_before() {
    for (name, wrap) in WRAPPERS {
        assert_eq!(
            wrap("Hello world你好世界你好世界", 8),
            ["Hello", "world你好世", "界你好世界"],
            "{name}"
        );
        assert_eq!(
            wrap("你好世界你好世界", 3),
            ["你好世", "界你好", "世界"],
            "{name}"
        );
        assert_eq!(
            wrap("aa bbb cccc ddddd", 7),
            ["aa bbb", "cccc", "ddddd"],
            "{name}"
        );
    }
}
