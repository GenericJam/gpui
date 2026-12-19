//! A window as the operating system's accessibility API shows it to screen readers, for
//! `GPUI.Inspector.os_a11y/2`, on macOS (`src/os_accessibility.rs` is the other
//! platforms').
//!
//! The tree is read in-process, on the main thread, through the NSAccessibility protocol:
//! from the NSWindow's content view down `accessibilityChildren`, the object graph
//! AccessKit's `SubclassingAdapter` (which subclasses that view; GPUI's view is inside it)
//! hands the accessibility server and through it VoiceOver. Reading it from another
//! process (`AXUIElementCreateApplication`) would need the Accessibility (TCC) permission
//! for the process asking, which CI runners and agents don't have; in-process it needs
//! none, and headless windows, real `NSWindow`s that are never shown, read the same.
//!
//! Activation is a screen reader's: the content view's first `accessibilityChildren`
//! activates the adapter, which gets GPUI's placeholder tree (the window alone) and has
//! the window draw again. The frame that sees accessibility on only turns GPUI's flag on;
//! the one after it sends the real tree, so the tree is read once that frame is drawn.
//! Accessibility then stays on for the life of the window, as it does once a screen reader
//! has looked.

use crate::gpui;
use crate::nif::{encode_command_result, execute_window_command_with_timeout};
use crate::runtime::RuntimeResource;
use crate::window::WindowCommand;
use objc::{
    class, msg_send,
    runtime::{Object, Sel, BOOL, NO},
    sel, sel_impl,
};
use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use rustler::{Env, NifMap, NifResult, NifUntaggedEnum, ResourceArc, Term};
use std::ffi::CStr;
use std::os::raw::c_char;
use std::time::Duration;

/// One element as NSAccessibility exposes it, in tree order (each after its parent); the
/// window itself first. `GPUI.Inspector.OSA11y.AX` reads it.
#[derive(Debug, Default, NifMap)]
pub(crate) struct OsNode {
    /// The position of its parent in the list; none for the window itself.
    parent: Option<u32>,
    role: Option<String>,
    subrole: Option<String>,
    role_description: Option<String>,
    identifier: Option<String>,
    label: Option<String>,
    title: Option<String>,
    value: Option<OsValue>,
    help: Option<String>,
    placeholder: Option<String>,
    enabled: bool,
    focused: bool,
    /// `isAccessibilitySelected`, where the element exposes it.
    selected: Option<bool>,
    /// `isAccessibilityExpanded`, where the element exposes it.
    expanded: Option<bool>,
    /// `AXARIALive`, where the element exposes it.
    live: Option<String>,
    /// `[x, y, width, height]` in window points from the content's top-left corner.
    rect: Option<Vec<f64>>,
}

/// An `accessibilityValue`: a checkable control's state, a number or text.
#[derive(Debug, NifUntaggedEnum)]
pub(crate) enum OsValue {
    Bool(bool),
    Number(f64),
    Text(String),
}

/// The window's accessibility tree as NSAccessibility exposes it.
#[derive(Debug, NifMap)]
pub(crate) struct OsTree {
    platform: String,
    api: String,
    /// Whether the window is the key window: AX reports keyboard focus in it only.
    foreground: bool,
    nodes: Vec<OsNode>,
}

/// One look at the window on the GPUI thread.
pub(crate) enum Step {
    /// The tree isn't the window's yet: wait for a frame after `generation` and look
    /// again. `activated` when this look turned accessibility on.
    Wait {
        generation: u64,
        activated: bool,
    },
    Tree(OsTree),
}

/// How many frames a read waits for at most.
const MAX_LOOKS: usize = 6;
/// Deeper than any window's tree; guards against a cycle.
const MAX_DEPTH: usize = 256;

/// The `os_accessibility` NIF: `{:ok, tree}` or `{:error, reason}`.
pub(crate) fn os_accessibility_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
) -> NifResult<Term<'a>> {
    encode_command_result(env, read(&runtime, window_id))
}

fn read(runtime: &ResourceArc<RuntimeResource>, window_id: u64) -> Result<OsTree, String> {
    // The completed frame generation the tree is the window's from, once activated.
    let mut ready_after = None;
    for _ in 0..MAX_LOOKS {
        let (reply, receiver) = std::sync::mpsc::sync_channel(1);
        let command = WindowCommand::OsAccessibilityStep {
            runtime_id: runtime.id,
            window_id,
            ready_after,
            reply,
        };
        match execute_window_command_with_timeout(
            runtime,
            command,
            receiver,
            Duration::from_secs(5),
        )? {
            Step::Tree(tree) => return Ok(tree),
            Step::Wait {
                generation,
                activated,
            } => {
                if activated {
                    ready_after = Some(generation + 2);
                }
                let (reply, receiver) = std::sync::mpsc::sync_channel(1);
                let command = WindowCommand::AwaitFrameAfter {
                    runtime_id: runtime.id,
                    window_id,
                    generation,
                    timeout: Duration::from_secs(2),
                    reply,
                };
                execute_window_command_with_timeout(
                    runtime,
                    command,
                    receiver,
                    Duration::from_secs(2),
                )?;
            }
        }
    }
    Err(format!(
        "os_accessibility_failed: the window drew no frame with accessibility on in {MAX_LOOKS} frames"
    ))
}

/// Looks at the window on the GPUI thread: turns accessibility on and asks for a frame
/// while the tree isn't the window's yet (`generation` is its last completed frame),
/// else reads it.
pub(crate) fn step(
    window: &mut gpui::Window,
    generation: u64,
    ready_after: Option<u64>,
) -> Result<Step, String> {
    let RawWindowHandle::AppKit(handle) = HasWindowHandle::window_handle(&*window)
        .map_err(|error| format!("os_accessibility_unsupported: {error}"))?
        .as_raw()
    else {
        return Err("os_accessibility_unsupported: the window has no NSView to read".to_string());
    };
    let view = handle.ns_view.as_ptr() as *mut Object;

    objc::rc::autoreleasepool(|| {
        // SAFETY: on the main thread with the window borrowed, its view and NSWindow are
        // alive; the elements are used inside this autorelease pool only.
        unsafe {
            let ns_window: *mut Object = msg_send![view, window];
            let content_view: *mut Object = if ns_window.is_null() {
                std::ptr::null_mut()
            } else {
                msg_send![ns_window, contentView]
            };
            if content_view.is_null() {
                return Err(
                    "os_accessibility_unsupported: the window has no content view".to_string(),
                );
            }
            if !window.is_a11y_active() {
                // What VoiceOver does first: ask for the view's children.
                let _: *mut Object = msg_send![content_view, accessibilityChildren];
                window.refresh();
                return Ok(Step::Wait {
                    generation,
                    activated: true,
                });
            }
            if ready_after.is_some_and(|ready| generation < ready) {
                window.refresh();
                return Ok(Step::Wait {
                    generation,
                    activated: false,
                });
            }
            Ok(Step::Tree(tree(ns_window, view, content_view)))
        }
    })
}

unsafe fn tree(ns_window: *mut Object, view: *mut Object, content_view: *mut Object) -> OsTree {
    let content = content_origin(ns_window, view);
    let key: BOOL = msg_send![ns_window, isKeyWindow];
    let title: *mut Object = msg_send![ns_window, title];
    let mut nodes = vec![OsNode {
        role: Some("AXWindow".to_string()),
        title: text(title).filter(|title| !title.is_empty()),
        enabled: true,
        ..OsNode::default()
    }];

    let mut roots = children(content_view);
    // AccessKit's root is GPUI's window node, an untitled AXGroup: the NSWindow already
    // is the window, so its children are the window's.
    if let [root] = roots[..] {
        if is_window_root(root) {
            roots = children(root);
        }
    }
    for root in roots {
        walk(root, 0, content, 0, &mut nodes);
    }

    OsTree {
        platform: "macos".to_string(),
        api: "ax".to_string(),
        foreground: key != NO,
        nodes,
    }
}

unsafe fn walk(
    element: *mut Object,
    parent: u32,
    content: (f64, f64),
    depth: usize,
    nodes: &mut Vec<OsNode>,
) {
    let index = nodes.len() as u32;
    nodes.push(node(element, parent, content));
    if depth < MAX_DEPTH {
        for child in children(element) {
            walk(child, index, content, depth + 1, nodes);
        }
    }
}

/// The content's top-left corner on screen, in Cocoa screen coordinates (origin at the
/// bottom left of the main display).
unsafe fn content_origin(ns_window: *mut Object, view: *mut Object) -> (f64, f64) {
    let bounds: NSRect = msg_send![view, bounds];
    let null: *mut Object = std::ptr::null_mut();
    let in_window: NSRect = msg_send![view, convertRect: bounds toView: null];
    let on_screen: NSRect = msg_send![ns_window, convertRectToScreen: in_window];
    (
        on_screen.origin.x,
        on_screen.origin.y + on_screen.size.height,
    )
}

unsafe fn is_window_root(element: *mut Object) -> bool {
    string(element, sel!(accessibilityRole)).as_deref() == Some("AXGroup")
        && string(element, sel!(accessibilitySubrole)).as_deref() == Some("AXUnknown")
        && string(element, sel!(accessibilityTitle)).is_none()
        && string(element, sel!(accessibilityIdentifier)).is_none()
}

unsafe fn node(element: *mut Object, parent: u32, content: (f64, f64)) -> OsNode {
    OsNode {
        parent: Some(parent),
        role: string(element, sel!(accessibilityRole)),
        subrole: string(element, sel!(accessibilitySubrole)),
        role_description: string(element, sel!(accessibilityRoleDescription)),
        identifier: string(element, sel!(accessibilityIdentifier)),
        label: string(element, sel!(accessibilityLabel)),
        title: string(element, sel!(accessibilityTitle)),
        value: value(element),
        help: string(element, sel!(accessibilityHelp)),
        placeholder: string(element, sel!(accessibilityPlaceholderValue)),
        enabled: flag(element, sel!(isAccessibilityEnabled)).unwrap_or(true),
        focused: flag(element, sel!(isAccessibilityFocused)).unwrap_or(false),
        selected: flag(element, sel!(isAccessibilitySelected)),
        expanded: flag(element, sel!(isAccessibilityExpanded)),
        live: attribute(element, "AXARIALive")
            .and_then(|value| text(value))
            .filter(|live| !live.is_empty()),
        rect: frame(element, content),
    }
}

/// Whether the element answers `selector` as the accessibility server asks it: it
/// implements it and allows it (`isAccessibilitySelectorAllowed:`).
unsafe fn exposes(element: *mut Object, selector: Sel) -> bool {
    let responds: BOOL = msg_send![element, respondsToSelector: selector];
    if responds == NO {
        return false;
    }
    let checks: BOOL =
        msg_send![element, respondsToSelector: sel!(isAccessibilitySelectorAllowed:)];
    if checks == NO {
        return true;
    }
    let allowed: BOOL = msg_send![element, isAccessibilitySelectorAllowed: selector];
    allowed != NO
}

unsafe fn children(element: *mut Object) -> Vec<*mut Object> {
    if !exposes(element, sel!(accessibilityChildren)) {
        return Vec::new();
    }
    let array: *mut Object = msg_send![element, accessibilityChildren];
    if array.is_null() {
        return Vec::new();
    }
    let count: usize = msg_send![array, count];
    (0..count)
        .map(|index| msg_send![array, objectAtIndex: index])
        .filter(|child: &*mut Object| !child.is_null())
        .collect()
}

unsafe fn string(element: *mut Object, selector: Sel) -> Option<String> {
    if !exposes(element, selector) {
        return None;
    }
    let value: *mut Object = objc::__send_message(element, selector, ()).ok()?;
    text(value).filter(|text| !text.is_empty())
}

unsafe fn flag(element: *mut Object, selector: Sel) -> Option<bool> {
    if !exposes(element, selector) {
        return None;
    }
    let value: BOOL = objc::__send_message(element, selector, ()).ok()?;
    Some(value != NO)
}

/// A legacy attribute (`accessibilityAttributeValue:`), when the element exposes it.
unsafe fn attribute(element: *mut Object, name: &str) -> Option<*mut Object> {
    if !exposes(element, sel!(accessibilityAttributeValue:)) {
        return None;
    }
    let name = std::ffi::CString::new(name).ok()?;
    let key: *mut Object = msg_send![class!(NSString), stringWithUTF8String: name.as_ptr()];
    let value: *mut Object = msg_send![element, accessibilityAttributeValue: key];
    (!value.is_null()).then_some(value)
}

/// An NSString's or NSAttributedString's text.
unsafe fn text(value: *mut Object) -> Option<String> {
    if value.is_null() {
        return None;
    }
    let is_string: BOOL = msg_send![value, isKindOfClass: class!(NSString)];
    if is_string != NO {
        let utf8: *const c_char = msg_send![value, UTF8String];
        return (!utf8.is_null()).then(|| CStr::from_ptr(utf8).to_string_lossy().into_owned());
    }
    let is_attributed: BOOL = msg_send![value, isKindOfClass: class!(NSAttributedString)];
    if is_attributed != NO {
        let string: *mut Object = msg_send![value, string];
        return text(string);
    }
    None
}

unsafe fn value(element: *mut Object) -> Option<OsValue> {
    if !exposes(element, sel!(accessibilityValue)) {
        return None;
    }
    let value: *mut Object = msg_send![element, accessibilityValue];
    if value.is_null() {
        return None;
    }
    let is_number: BOOL = msg_send![value, isKindOfClass: class!(NSNumber)];
    if is_number != NO {
        // A checkable control's state is a boolean NSNumber (`objCType` "c").
        let kind: *const c_char = msg_send![value, objCType];
        if !kind.is_null() && CStr::from_ptr(kind).to_bytes() == b"c" {
            let checked: BOOL = msg_send![value, boolValue];
            return Some(OsValue::Bool(checked != NO));
        }
        let number: f64 = msg_send![value, doubleValue];
        return Some(OsValue::Number(number));
    }
    text(value).map(OsValue::Text)
}

/// The element's frame in window points from the content's top-left corner.
unsafe fn frame(element: *mut Object, (left, top): (f64, f64)) -> Option<Vec<f64>> {
    if !exposes(element, sel!(accessibilityFrame)) {
        return None;
    }
    let frame: NSRect = msg_send![element, accessibilityFrame];
    if frame.size.width == 0.0 && frame.size.height == 0.0 {
        return None;
    }
    Some(vec![
        frame.origin.x - left,
        top - (frame.origin.y + frame.size.height),
        frame.size.width,
        frame.size.height,
    ])
}

#[repr(C)]
#[derive(Clone, Copy)]
struct NSPoint {
    x: f64,
    y: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct NSSize {
    width: f64,
    height: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct NSRect {
    origin: NSPoint,
    size: NSSize,
}
