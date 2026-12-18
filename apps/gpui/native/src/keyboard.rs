//! Keyboard behaviour shared by the native hosts' controls.

/// The option an arrow key checks in a radio group: Right/Down the next enabled option after
/// `current`, Left/Up the previous one, wrapping around and skipping disabled options. With
/// nothing checked an arrow checks the first enabled option.
pub fn radio_key_target(key: &str, current: Option<usize>, enabled: &[bool]) -> Option<usize> {
    let len = enabled.len();
    let forward = match key {
        "right" | "down" => true,
        "left" | "up" => false,
        _ => return None,
    };
    let Some(current) = current else {
        return enabled.iter().position(|enabled| *enabled);
    };
    (1..len)
        .map(|offset| {
            if forward {
                (current + offset) % len
            } else {
                (current + len - offset) % len
            }
        })
        .find(|&index| enabled[index])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn radio_arrows_wrap_and_skip_disabled_options() {
        let enabled = [true, false, true];
        assert_eq!(radio_key_target("right", Some(0), &enabled), Some(2));
        assert_eq!(radio_key_target("down", Some(2), &enabled), Some(0));
        assert_eq!(radio_key_target("left", Some(0), &enabled), Some(2));
        assert_eq!(radio_key_target("up", Some(2), &enabled), Some(0));
        assert_eq!(radio_key_target("right", None, &[false, true]), Some(1));
        assert_eq!(radio_key_target("right", Some(0), &[true, false]), None);
        assert_eq!(radio_key_target("left", None, &[]), None);
        assert_eq!(radio_key_target("space", Some(0), &enabled), None);
    }
}
