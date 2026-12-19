use std::collections::VecDeque;
use std::ops::Range;
use std::sync::{Arc, Mutex};

/// A control's value as the view last rendered it, and the native edits sent since.
///
/// Every edit is sent with the sequence number of its event. A rendered tree carries
/// the sequence of the last event drained to the view before it was rendered: edits up
/// to it have been seen, and the rendered value is the view's answer to them (taken,
/// refused or rewritten). Edits after it haven't, so the rendered value is older than
/// the control's and the control keeps its own.
pub struct ControlledBinding<T> {
    pub event: Option<String>,
    confirmed_value: T,
    /// Values sent with their event sequence, oldest first.
    pending_values: VecDeque<(T, u64)>,
}

impl<T> ControlledBinding<T>
where
    T: Clone + PartialEq,
{
    pub fn new(event: Option<String>, value: T) -> Self {
        Self {
            event,
            confirmed_value: value,
            pending_values: VecDeque::new(),
        }
    }

    /// Records an edit sent to the view as the event numbered `sequence`.
    pub fn push_pending(&mut self, value: T, sequence: u64) {
        self.pending_values.push_back((value, sequence));
    }

    /// Whether `value` is the view's own: no edit is waiting for it and it is the value
    /// it rendered last. A control setting it reports a change that isn't the user's.
    pub fn is_confirmed(&self, value: &T) -> bool {
        self.pending_values.is_empty() && value == &self.confirmed_value
    }

    /// The value the view was last told of: the newest edit sent, else the value it
    /// rendered last.
    pub fn reported(&self) -> &T {
        self.pending_values
            .back()
            .map_or(&self.confirmed_value, |(value, _sequence)| value)
    }

    /// Takes a rendered `value`, drawn after the view saw the events up to
    /// `acknowledged`. Returns whether it is authoritative: the control must show it.
    pub fn reconcile(&mut self, value: &T, acknowledged: u64) -> bool {
        while self
            .pending_values
            .front()
            .is_some_and(|(_value, sequence)| *sequence <= acknowledged)
        {
            self.pending_values.pop_front();
        }
        if !self.pending_values.is_empty() {
            return false;
        }
        self.confirmed_value = value.clone();
        true
    }
}

pub type SharedBinding<T> = Arc<Mutex<ControlledBinding<T>>>;

/// The smallest edit turning `old` into `new`: the byte range of `old` to replace, the
/// text to put there, and `selection` (byte offsets into `old`) carried over to `new`.
/// Text before the edit keeps its offsets and text after it moves with it. An offset
/// inside it stays put when the replacement is as long (a rewrite, say of case), else
/// goes to the replacement's end (new text).
pub fn text_edit<'a>(
    old: &str,
    new: &'a str,
    selection: Range<usize>,
) -> (Range<usize>, &'a str, Range<usize>) {
    let prefix = old
        .char_indices()
        .zip(new.chars())
        .find(|((_offset, old), new)| old != new)
        .map_or_else(|| old.len().min(new.len()), |((offset, _old), _new)| offset);
    let suffix = old[prefix..]
        .chars()
        .rev()
        .zip(new[prefix..].chars().rev())
        .take_while(|(old, new)| old == new)
        .map(|(old, _new)| old.len_utf8())
        .sum::<usize>();
    let replaced = prefix..old.len() - suffix;
    let replacement = &new[prefix..new.len() - suffix];
    let carry = |offset: usize| {
        if offset <= replaced.start {
            offset
        } else if offset >= replaced.end {
            offset - replaced.end + replaced.start + replacement.len()
        } else if replacement.len() == replaced.len() {
            let mut offset = offset;
            while !new.is_char_boundary(offset) {
                offset -= 1;
            }
            offset
        } else {
            replaced.start + replacement.len()
        }
    };
    let selection = carry(selection.start)..carry(selection.end);
    (replaced, replacement, selection)
}

/// `text` with each line break (a CRLF as one) a space; `None` when it has none.
pub fn line_breaks_as_spaces(text: &str) -> Option<String> {
    text.contains(['\n', '\r'])
        .then(|| text.replace("\r\n", " ").replace(['\n', '\r'], " "))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn renders_older_than_an_edit_keep_it_until_the_view_has_seen_it() {
        let mut binding = ControlledBinding::new(Some("change".into()), String::new());
        binding.push_pending("a".into(), 1);
        binding.push_pending("ab".into(), 2);
        // Drawn before the view had either edit, then after it had only the first.
        assert!(!binding.reconcile(&String::new(), 0));
        assert!(!binding.reconcile(&"a".into(), 1));
        assert!(binding.reconcile(&"ab".into(), 2));
        assert!(binding.is_confirmed(&"ab".into()));
    }

    #[test]
    fn the_view_answering_an_edit_with_its_previous_value_is_authoritative() {
        let mut binding = ControlledBinding::new(Some("change".into()), "X".to_string());
        binding.push_pending("X\n".into(), 5);
        assert!(binding.reconcile(&"X".into(), 5));
        assert!(binding.is_confirmed(&"X".into()));
        assert!(!binding.is_confirmed(&"X\n".into()));
    }

    #[test]
    fn a_value_the_view_sets_wins_once_every_edit_is_seen() {
        let mut binding = ControlledBinding::new(Some("change".into()), 0.0);
        binding.push_pending(1.0, 3);
        assert!(!binding.reconcile(&9.0, 2));
        assert!(binding.reconcile(&9.0, 7));
        assert!(binding.reconcile(&9.0, 7));
    }

    #[test]
    fn text_edit_replaces_only_what_changed() {
        assert_eq!(
            text_edit("Hydro bill\n", "Hydro bill", 11..11),
            (10..11, "", 10..10)
        );
        assert_eq!(text_edit("hydro", "HYDRO", 3..3), (0..5, "HYDRO", 3..3));
        assert_eq!(text_edit("XAda", "Grace", 1..1), (0..4, "Grace", 5..5));
        assert_eq!(text_edit("a bc", "abc", 3..3), (1..2, "", 2..2));
        assert_eq!(text_edit("abc", "xabc", 1..2), (0..0, "x", 2..3));
        assert_eq!(text_edit("same", "same", 2..2), (4..4, "", 2..2));
        assert_eq!(text_edit("long text", "lo", 9..9), (2..9, "", 2..2));
    }

    #[test]
    fn line_breaks_become_single_spaces() {
        assert_eq!(line_breaks_as_spaces("Rent"), None);
        assert_eq!(
            line_breaks_as_spaces("Rent\r\nnote\nfor\rMarch").as_deref(),
            Some("Rent note for March")
        );
    }

    #[test]
    fn text_edit_keeps_offsets_on_character_boundaries() {
        // "é" and "ü" are two bytes: a caret kept inside a rewrite must not split one.
        assert_eq!(text_edit("éa", "éb", 3..3), (2..3, "b", 3..3));
        let (replaced, replacement, selection) = text_edit("ab", "ü", 1..1);
        assert_eq!((replaced, replacement), (0..2, "ü"));
        assert_eq!(selection, 0..0);
        let (_replaced, _replacement, selection) = text_edit("abcd", "üa", 1..1);
        assert_eq!(selection, 3..3);
    }
}
