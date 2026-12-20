//! A window as the operating system's accessibility API shows it to screen readers, for
//! `GPUI.Inspector.os_a11y/2`, which compares it with the inspector's own accessibility
//! tree.
//!
//! Windows: a UI Automation client in this process reads the control view (the elements
//! screen readers navigate) of the window's `HWND` the way Narrator or NVDA do: through
//! UI Automation core, `WM_GETOBJECT` and AccessKit's provider, merged with the window's
//! own proxy (its frame and title bar). It runs on a thread of its own in the
//! multithreaded apartment; the GPUI thread answers `WM_GETOBJECT` meanwhile. macOS has a
//! reader of its own (`src/os_accessibility_macos.rs`) and Linux has one of its own
//! (`src/os_accessibility_linux.rs`); other platforms answer
//! `os_accessibility_unsupported`.
//!
//! AccessKit's adapter starts on the first `WM_GETOBJECT`, and GPUI sends it the window's
//! real tree with its next frame (the first one only names the window). So a window whose
//! last frame was drawn with accessibility off is drawn again before it is read.
//! Accessibility then stays on for the life of the app, as it does once a screen reader
//! has looked.

use crate::nif::encode_command_result;
use crate::runtime::RuntimeResource;
use rustler::{Env, NifMap, NifResult, ResourceArc, Term};

/// What the GPUI thread knows of a window for the harness.
pub(crate) struct Target {
    /// The window's native handle (`HWND`), when it has one.
    pub(crate) handle: Option<isize>,
    /// Whether its last frame was drawn with accessibility on: the platform adapter has
    /// its tree.
    pub(crate) active: bool,
}

/// The window's handle and accessibility state. Runs on the GPUI thread. UI Automation
/// finds the window by its handle, not by its `title`.
pub(crate) fn target(window: &crate::gpui::Window, _title: &str, _generation: u64) -> Target {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let handle = match HasWindowHandle::window_handle(window).map(|handle| handle.as_raw()) {
        Ok(RawWindowHandle::Win32(handle)) => Some(handle.hwnd.get()),
        _ => None,
    };
    Target {
        handle,
        active: window.is_a11y_active(),
    }
}

/// One element of the window's accessibility tree as the platform exposes it, in tree
/// order (each after its parent).
#[derive(Debug, Default, NifMap)]
pub(crate) struct OsNode {
    /// The position of its parent in the list; none for the window itself.
    parent: Option<u32>,
    /// UI Automation's control type, without its `UIA_` and `ControlTypeId`: `Button`.
    control_type: String,
    localized_control_type: String,
    aria_role: String,
    name: String,
    automation_id: String,
    class_name: String,
    framework_id: String,
    help_text: String,
    full_description: String,
    enabled: bool,
    focusable: bool,
    focused: bool,
    offscreen: bool,
    /// `LiveSetting`: "off", "polite" or "assertive".
    live: String,
    /// The Toggle pattern's state: "on", "off" or "indeterminate"; none without it.
    toggle: Option<String>,
    /// The SelectionItem pattern's `IsSelected`; none without it.
    selected: Option<bool>,
    /// The ExpandCollapse pattern's state: "collapsed", "expanded", "partial" or "leaf";
    /// none without it.
    expand: Option<String>,
    /// The Value pattern's value; none without it.
    value: Option<String>,
    /// The RangeValue pattern's value; none without it.
    range_value: Option<f64>,
    /// `[x, y, width, height]` in window points from the content's top-left.
    rect: Vec<f64>,
}

/// The window's accessibility tree as the platform's API exposes it.
#[derive(Debug, NifMap)]
pub(crate) struct OsTree {
    platform: String,
    api: String,
    /// Whether the window is the foreground window: UI Automation reports keyboard focus
    /// in the foreground window only.
    foreground: bool,
    nodes: Vec<OsNode>,
}

/// How long a window may take to draw a frame with accessibility on once it is activated.
const ACTIVATION_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);
/// How often a window being activated is asked whether it has drawn that frame.
const ACTIVATION_POLL: std::time::Duration = std::time::Duration::from_millis(16);

/// The `os_accessibility` NIF: `{:ok, tree}` or `{:error, reason}`.
pub(crate) fn os_accessibility_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
) -> NifResult<Term<'a>> {
    encode_command_result(env, read(&runtime, window_id))
}

fn read(runtime: &ResourceArc<RuntimeResource>, window_id: u64) -> Result<OsTree, String> {
    platform::supported()?;
    let found = ask(runtime, window_id, false)?;
    let handle = found.handle.ok_or_else(|| {
        "os_accessibility_unsupported: the window has no native handle to read".to_string()
    })?;
    if !found.active {
        platform::activate(handle)?;
        // Bounded OS discovery: the frame drawn with accessibility on hands AccessKit the
        // window's tree. Each ask also requests that frame.
        let deadline = std::time::Instant::now() + ACTIVATION_TIMEOUT;
        while !ask(runtime, window_id, true)?.active {
            if std::time::Instant::now() > deadline {
                return Err(
                    "os_accessibility_failed: the window drew no frame with accessibility on \
                     within 10 s"
                        .to_string(),
                );
            }
            std::thread::sleep(ACTIVATION_POLL);
        }
    }
    platform::read(handle)
}

/// Asks the GPUI thread for the window's `Target`, with `redraw` drawing it again first.
fn ask(
    runtime: &ResourceArc<RuntimeResource>,
    window_id: u64,
    redraw: bool,
) -> Result<Target, String> {
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    crate::nif::execute_window_command_with_timeout(
        runtime,
        crate::WindowCommand::OsAccessibilityTarget {
            runtime_id: runtime.id,
            window_id,
            redraw,
            reply,
        },
        receiver,
        std::time::Duration::from_secs(5),
    )
}

#[cfg(windows)]
mod platform {
    use super::{OsNode, OsTree};
    use windows::core::{Interface, BSTR};
    use windows::Win32::{
        Foundation::{HWND, POINT, RECT},
        Graphics::Gdi::ClientToScreen,
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_MULTITHREADED,
        },
        UI::{Accessibility::*, HiDpi::GetDpiForWindow, WindowsAndMessaging::GetForegroundWindow},
    };

    /// The properties read of each element.
    const PROPERTIES: [UIA_PROPERTY_ID; 20] = [
        UIA_ControlTypePropertyId,
        UIA_LocalizedControlTypePropertyId,
        UIA_AriaRolePropertyId,
        UIA_NamePropertyId,
        UIA_AutomationIdPropertyId,
        UIA_ClassNamePropertyId,
        UIA_FrameworkIdPropertyId,
        UIA_HelpTextPropertyId,
        UIA_FullDescriptionPropertyId,
        UIA_IsEnabledPropertyId,
        UIA_IsKeyboardFocusablePropertyId,
        UIA_HasKeyboardFocusPropertyId,
        UIA_IsOffscreenPropertyId,
        UIA_LiveSettingPropertyId,
        UIA_BoundingRectanglePropertyId,
        UIA_ToggleToggleStatePropertyId,
        UIA_SelectionItemIsSelectedPropertyId,
        UIA_ExpandCollapseExpandCollapseStatePropertyId,
        UIA_ValueValuePropertyId,
        UIA_RangeValueValuePropertyId,
    ];

    /// The patterns whose state is read.
    const PATTERNS: [UIA_PATTERN_ID; 5] = [
        UIA_TogglePatternId,
        UIA_SelectionItemPatternId,
        UIA_ExpandCollapsePatternId,
        UIA_ValuePatternId,
        UIA_RangeValuePatternId,
    ];

    const CONTROL_TYPES: [(UIA_CONTROLTYPE_ID, &str); 41] = [
        (UIA_ButtonControlTypeId, "Button"),
        (UIA_CalendarControlTypeId, "Calendar"),
        (UIA_CheckBoxControlTypeId, "CheckBox"),
        (UIA_ComboBoxControlTypeId, "ComboBox"),
        (UIA_EditControlTypeId, "Edit"),
        (UIA_HyperlinkControlTypeId, "Hyperlink"),
        (UIA_ImageControlTypeId, "Image"),
        (UIA_ListItemControlTypeId, "ListItem"),
        (UIA_ListControlTypeId, "List"),
        (UIA_MenuControlTypeId, "Menu"),
        (UIA_MenuBarControlTypeId, "MenuBar"),
        (UIA_MenuItemControlTypeId, "MenuItem"),
        (UIA_ProgressBarControlTypeId, "ProgressBar"),
        (UIA_RadioButtonControlTypeId, "RadioButton"),
        (UIA_ScrollBarControlTypeId, "ScrollBar"),
        (UIA_SliderControlTypeId, "Slider"),
        (UIA_SpinnerControlTypeId, "Spinner"),
        (UIA_StatusBarControlTypeId, "StatusBar"),
        (UIA_TabControlTypeId, "Tab"),
        (UIA_TabItemControlTypeId, "TabItem"),
        (UIA_TextControlTypeId, "Text"),
        (UIA_ToolBarControlTypeId, "ToolBar"),
        (UIA_ToolTipControlTypeId, "ToolTip"),
        (UIA_TreeControlTypeId, "Tree"),
        (UIA_TreeItemControlTypeId, "TreeItem"),
        (UIA_CustomControlTypeId, "Custom"),
        (UIA_GroupControlTypeId, "Group"),
        (UIA_ThumbControlTypeId, "Thumb"),
        (UIA_DataGridControlTypeId, "DataGrid"),
        (UIA_DataItemControlTypeId, "DataItem"),
        (UIA_DocumentControlTypeId, "Document"),
        (UIA_SplitButtonControlTypeId, "SplitButton"),
        (UIA_WindowControlTypeId, "Window"),
        (UIA_PaneControlTypeId, "Pane"),
        (UIA_HeaderControlTypeId, "Header"),
        (UIA_HeaderItemControlTypeId, "HeaderItem"),
        (UIA_TableControlTypeId, "Table"),
        (UIA_TitleBarControlTypeId, "TitleBar"),
        (UIA_SeparatorControlTypeId, "Separator"),
        (UIA_SemanticZoomControlTypeId, "SemanticZoom"),
        (UIA_AppBarControlTypeId, "AppBar"),
    ];

    pub(super) fn supported() -> Result<(), String> {
        Ok(())
    }

    /// Has the window's accessibility adapter start: UI Automation asks the window for its
    /// provider, as a screen reader's first look does.
    pub(super) fn activate(handle: isize) -> Result<(), String> {
        with_client(move |uia| {
            unsafe { uia.ElementFromHandle(hwnd(handle)) }
                .map(|_element| ())
                .map_err(|error| format!("os_accessibility_failed: {error}"))
        })
    }

    /// Reads the window's control view.
    pub(super) fn read(handle: isize) -> Result<OsTree, String> {
        with_client(move |uia| {
            tree(uia, hwnd(handle)).map_err(|error| format!("os_accessibility_failed: {error}"))
        })
    }

    fn hwnd(handle: isize) -> HWND {
        HWND(handle as *mut std::ffi::c_void)
    }

    /// Runs `work` with a UI Automation client on a thread of its own in the
    /// multithreaded apartment, so neither the BEAM's scheduler threads nor the GPUI
    /// thread (which answers UI Automation's window messages) host it.
    fn with_client<T: Send + 'static>(
        work: impl FnOnce(&IUIAutomation) -> Result<T, String> + Send + 'static,
    ) -> Result<T, String> {
        std::thread::Builder::new()
            .name("gpui-uia-client".to_string())
            .spawn(move || {
                unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }
                    .ok()
                    .map_err(|error| format!("os_accessibility_failed: {error}"))?;
                let result =
                    unsafe { CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER) }
                        .map_err(|error| format!("os_accessibility_failed: {error}"))
                        .and_then(|uia| work(&uia));
                unsafe { CoUninitialize() };
                result
            })
            .map_err(|error| format!("os_accessibility_failed: {error}"))?
            .join()
            .map_err(|_panic| {
                "os_accessibility_failed: the UI Automation client panicked".to_string()
            })?
    }

    fn tree(uia: &IUIAutomation, hwnd: HWND) -> windows::core::Result<OsTree> {
        let request = unsafe { uia.CreateCacheRequest() }?;
        for property in PROPERTIES {
            unsafe { request.AddProperty(property) }?;
        }
        for pattern in PATTERNS {
            unsafe { request.AddPattern(pattern) }?;
        }
        unsafe {
            request.SetTreeScope(TreeScope_Subtree)?;
            request.SetTreeFilter(&uia.ControlViewCondition()?)?;
        }
        let root = unsafe { uia.ElementFromHandleBuildCache(hwnd, &request) }?;

        let mut origin = POINT { x: 0, y: 0 };
        let _ = unsafe { ClientToScreen(hwnd, &mut origin) };
        let scale = match unsafe { GetDpiForWindow(hwnd) } {
            0 => 1.0,
            dpi => f64::from(dpi) / 96.0,
        };
        let mut nodes = Vec::new();
        push(&root, None, (origin, scale), &mut nodes)?;
        Ok(OsTree {
            platform: "windows".to_string(),
            api: "uia".to_string(),
            foreground: unsafe { GetForegroundWindow() } == hwnd,
            nodes,
        })
    }

    fn push(
        element: &IUIAutomationElement,
        parent: Option<u32>,
        place: (POINT, f64),
        nodes: &mut Vec<OsNode>,
    ) -> windows::core::Result<()> {
        let index = nodes.len() as u32;
        nodes.push(node(element, parent, place)?);
        // No cached children: the array is null.
        if let Ok(children) = unsafe { element.GetCachedChildren() } {
            for position in 0..unsafe { children.Length() }? {
                let child = unsafe { children.GetElement(position) }?;
                push(&child, Some(index), place, nodes)?;
            }
        }
        Ok(())
    }

    fn node(
        element: &IUIAutomationElement,
        parent: Option<u32>,
        (origin, scale): (POINT, f64),
    ) -> windows::core::Result<OsNode> {
        let text = |value: windows::core::Result<BSTR>| -> String {
            value.map(|value| value.to_string()).unwrap_or_default()
        };
        let control_type = unsafe { element.CachedControlType() }?;
        let rect = unsafe { element.CachedBoundingRectangle() }.unwrap_or(RECT::default());
        let live = match element.cast::<IUIAutomationElement2>() {
            Ok(element) => unsafe { element.CachedLiveSetting() }.unwrap_or(Off),
            Err(_error) => Off,
        };
        let full_description = match element.cast::<IUIAutomationElement6>() {
            Ok(element) => text(unsafe { element.CachedFullDescription() }),
            Err(_error) => String::new(),
        };

        unsafe {
            Ok(OsNode {
                parent,
                control_type: named(control_type, &CONTROL_TYPES, "Unknown"),
                localized_control_type: text(element.CachedLocalizedControlType()),
                aria_role: text(element.CachedAriaRole()),
                name: text(element.CachedName()),
                automation_id: text(element.CachedAutomationId()),
                class_name: text(element.CachedClassName()),
                framework_id: text(element.CachedFrameworkId()),
                help_text: text(element.CachedHelpText()),
                full_description,
                enabled: element.CachedIsEnabled().is_ok_and(|value| value.as_bool()),
                focusable: element
                    .CachedIsKeyboardFocusable()
                    .is_ok_and(|value| value.as_bool()),
                focused: element
                    .CachedHasKeyboardFocus()
                    .is_ok_and(|value| value.as_bool()),
                offscreen: element
                    .CachedIsOffscreen()
                    .is_ok_and(|value| value.as_bool()),
                live: named(live, &[(Polite, "polite"), (Assertive, "assertive")], "off"),
                toggle: element
                    .GetCachedPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId)
                    .and_then(|pattern| pattern.CachedToggleState())
                    .ok()
                    .map(|state| {
                        named(
                            state,
                            &[
                                (ToggleState_On, "on"),
                                (ToggleState_Indeterminate, "indeterminate"),
                            ],
                            "off",
                        )
                    }),
                selected: element
                    .GetCachedPatternAs::<IUIAutomationSelectionItemPattern>(
                        UIA_SelectionItemPatternId,
                    )
                    .and_then(|pattern| pattern.CachedIsSelected())
                    .ok()
                    .map(|selected| selected.as_bool()),
                expand: element
                    .GetCachedPatternAs::<IUIAutomationExpandCollapsePattern>(
                        UIA_ExpandCollapsePatternId,
                    )
                    .and_then(|pattern| pattern.CachedExpandCollapseState())
                    .ok()
                    .map(|state| {
                        named(
                            state,
                            &[
                                (ExpandCollapseState_Expanded, "expanded"),
                                (ExpandCollapseState_PartiallyExpanded, "partial"),
                                (ExpandCollapseState_LeafNode, "leaf"),
                            ],
                            "collapsed",
                        )
                    }),
                value: element
                    .GetCachedPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                    .and_then(|pattern| pattern.CachedValue())
                    .ok()
                    .map(|value| value.to_string()),
                range_value: element
                    .GetCachedPatternAs::<IUIAutomationRangeValuePattern>(UIA_RangeValuePatternId)
                    .and_then(|pattern| pattern.CachedValue())
                    .ok(),
                rect: vec![
                    points(rect.left - origin.x, scale),
                    points(rect.top - origin.y, scale),
                    points(rect.right - rect.left, scale),
                    points(rect.bottom - rect.top, scale),
                ],
            })
        }
    }

    /// The name `names` gives `value`, else `default`.
    fn named<T: PartialEq>(value: T, names: &[(T, &str)], default: &str) -> String {
        names
            .iter()
            .find(|(known, _name)| *known == value)
            .map_or(default, |(_known, name)| name)
            .to_string()
    }

    /// Device pixels as window points, to a hundredth.
    fn points(pixels: i32, scale: f64) -> f64 {
        (f64::from(pixels) / scale * 100.0).round() / 100.0
    }
}

#[cfg(not(windows))]
mod platform {
    use super::OsTree;

    pub(super) fn supported() -> Result<(), String> {
        Err(
            "os_accessibility_unsupported: reading the platform's accessibility tree is \
             implemented for Windows (UI Automation), macOS (NSAccessibility) and Linux (AT-SPI) \
             only so far"
                .to_string(),
        )
    }

    pub(super) fn activate(_handle: isize) -> Result<(), String> {
        supported()
    }

    pub(super) fn read(_handle: isize) -> Result<OsTree, String> {
        supported().map(|()| unreachable!("supported() fails here"))
    }
}
