//! The parts of the app's environment `GPUI.Inspector` changes for it alone: the light or
//! dark appearance its windows report (`appearance`) and the clipboard (`clipboard`).
//! Both run on the GPUI thread (`WindowCommand::Environment`).

use rustler::{Encoder, Env, NifResult, ResourceArc, Term};

use crate::{
    encode_command_result, execute_window_command_with_timeout, gpui, RuntimeResource,
    WindowCommand,
};

/// Work for the GPUI thread: `WindowCommand::Environment` runs it with the app.
pub(crate) type Work = Box<dyn FnOnce(&mut gpui::App) + Send>;

/// The `appearance` NIF: `mode` "" reads the appearance the windows report, "light" or
/// "dark" makes them report it (`App::simulate_window_appearance`: appearance observers
/// run as for a change of the system setting, so views watching `:appearance` hear it),
/// "system" follows the system's again. Replies `{:ok, {"light" | "dark", simulated}}`.
pub(crate) fn appearance_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    mode: String,
) -> NifResult<Term<'a>> {
    let change = match mode.as_str() {
        "" => None,
        "light" => Some(Some(gpui::WindowAppearance::Light)),
        "dark" => Some(Some(gpui::WindowAppearance::Dark)),
        "system" => Some(None),
        _ => return encode_command_result::<()>(env, Err(format!("unknown appearance: {mode}"))),
    };
    let result = run(&runtime, move |cx| {
        if let Some(appearance) = change {
            cx.simulate_window_appearance(appearance);
        }
        let name = match cx.window_appearance() {
            gpui::WindowAppearance::Dark | gpui::WindowAppearance::VibrantDark => "dark",
            gpui::WindowAppearance::Light | gpui::WindowAppearance::VibrantLight => "light",
        };
        (name, cx.simulated_window_appearance().is_some())
    });
    encode_command_result(env, result)
}

/// The `clipboard` NIF: `action` "read", "write" (`text`) or "clear". Replies `{:ok, text}`
/// with the clipboard's text after it, nil when it holds none.
pub(crate) fn clipboard_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    action: String,
    text: String,
) -> NifResult<Term<'a>> {
    let item = match action.as_str() {
        "read" => None,
        "write" => Some(gpui::ClipboardItem::new_string(text)),
        // No entries: the platforms clear the clipboard.
        "clear" => Some(gpui::ClipboardItem {
            entries: Vec::new(),
        }),
        _ => {
            let reason = format!("unknown clipboard action: {action}");
            return encode_command_result::<()>(env, Err(reason));
        }
    };
    let result = run(&runtime, move |cx| {
        if let Some(item) = item {
            cx.write_to_clipboard(item);
        }
        cx.read_from_clipboard()
            .and_then(|item| item.text())
            .filter(|text| !text.is_empty())
    });
    encode_command_result(env, result)
}

/// Runs `work` on the GPUI thread and returns what it returns.
fn run<T: Encoder + Send + 'static>(
    runtime: &ResourceArc<RuntimeResource>,
    work: impl FnOnce(&mut gpui::App) -> T + Send + 'static,
) -> Result<T, String> {
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    let work: Work = Box::new(move |cx| {
        let _ = reply.send(Ok(work(cx)));
    });
    execute_window_command_with_timeout(
        runtime,
        WindowCommand::Environment(work),
        receiver,
        std::time::Duration::from_secs(5),
    )
}
