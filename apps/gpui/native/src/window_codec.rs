use std::collections::HashSet;

pub const MAX_WINDOW_COMMANDS: usize = 64;
pub const MAX_COMMAND_ID_BYTES: usize = 128;
pub const MAX_SHORTCUT_BYTES: usize = 64;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CommandValidationError {
    TooManyCommands,
    DuplicateId,
    DuplicateShortcut,
    InvalidCommand,
}

pub fn validate_commands(commands: &[(String, String)]) -> Result<(), CommandValidationError> {
    if commands.len() > MAX_WINDOW_COMMANDS {
        return Err(CommandValidationError::TooManyCommands);
    }

    let mut ids = HashSet::new();
    let mut shortcuts = HashSet::new();

    for (id, shortcut) in commands {
        if !ids.insert(id) {
            return Err(CommandValidationError::DuplicateId);
        }
        if !shortcuts.insert(shortcut) {
            return Err(CommandValidationError::DuplicateShortcut);
        }
        if !valid_command(id, shortcut) {
            return Err(CommandValidationError::InvalidCommand);
        }
    }

    Ok(())
}

pub fn valid_command(id: &str, shortcut: &str) -> bool {
    !id.is_empty() && id.len() <= MAX_COMMAND_ID_BYTES && valid_shortcut(shortcut)
}

pub const NAMED_SHORTCUT_KEYS: [&str; 25] = [
    "up",
    "down",
    "left",
    "right",
    "home",
    "end",
    "pageup",
    "pagedown",
    "delete",
    "backspace",
    "space",
    "enter",
    "escape",
    "f1",
    "f2",
    "f3",
    "f4",
    "f5",
    "f6",
    "f7",
    "f8",
    "f9",
    "f10",
    "f11",
    "f12",
];

pub fn valid_shortcut(shortcut: &str) -> bool {
    if shortcut.is_empty() || shortcut.len() > MAX_SHORTCUT_BYTES {
        return false;
    }

    let parts = shortcut.split('-').collect::<Vec<_>>();
    let Some((key, modifiers)) = parts.split_last() else {
        return false;
    };
    let valid_key = NAMED_SHORTCUT_KEYS.contains(key)
        || (key.len() == 1
            && key
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit()));
    let expected = ["primary", "ctrl", "alt", "shift"];
    let mut next_modifier = 0;

    for modifier in modifiers {
        let Some(index) = expected.iter().position(|expected| expected == modifier) else {
            return false;
        };
        if index < next_modifier {
            return false;
        }
        next_modifier = index + 1;
    }

    valid_key
}

/// Plain-key shortcuts carry no `primary`, `ctrl`, or `alt` modifier.
pub fn plain_key_shortcut(shortcut: &str) -> bool {
    shortcut
        .split('-')
        .rev()
        .skip(1)
        .all(|modifier| modifier == "shift")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_bounded_canonical_shortcuts() {
        assert!(valid_command("refresh", "primary-shift-r"));
        assert!(valid_command("rotate", "r"));
        assert!(valid_command("extend", "shift-down"));
        assert!(valid_command("delete", "delete"));
        assert!(!valid_command("refresh", "shift-primary-r"));
        assert!(!valid_command("refresh", "primary-R"));
        assert!(valid_command("scan", "space"));
        assert!(valid_command("save", "enter"));
        assert!(valid_command("leave", "escape"));
        assert!(valid_command("rename", "f2"));
        assert!(valid_command("close", "alt-f4"));
        assert!(!valid_command("rename", "f13"));
        assert!(!valid_command("refresh", "tab"));
        assert!(!valid_command("refresh", "shift-shift-r"));
    }

    #[test]
    fn classifies_plain_key_shortcuts() {
        assert!(plain_key_shortcut("r"));
        assert!(plain_key_shortcut("shift-down"));
        assert!(!plain_key_shortcut("primary-z"));
        assert!(!plain_key_shortcut("alt-shift-r"));
    }

    #[test]
    fn rejects_duplicate_commands() {
        let commands = vec![
            ("first".into(), "primary-a".into()),
            ("first".into(), "primary-b".into()),
        ];
        assert_eq!(
            validate_commands(&commands),
            Err(CommandValidationError::DuplicateId)
        );
    }
}
