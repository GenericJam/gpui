//! A window as the operating system's accessibility API shows it to screen readers, for
//! `GPUI.Inspector.os_a11y/2`, on Linux (`src/os_accessibility.rs` is Windows' and the
//! other platforms').
//!
//! An AT-SPI client in this process reads the window the way Orca does: over D-Bus, on the
//! accessibility bus `org.a11y.Bus` gives the session (or `AT_SPI_BUS_ADDRESS`), from the
//! registry's desktop down to this process's application, its window's frame and the
//! frame's descendants. AccessKit's `accesskit_unix` adapter serves them from its own
//! thread and connection, so nothing here goes through GPUI's thread but the window's
//! state. The client is zbus with atspi's proxies, the versions `accesskit_unix` uses.
//!
//! AccessKit puts the app on the accessibility bus only while the session's
//! `org.a11y.Status.ScreenReaderEnabled` is on, which a screen reader such as Orca turns
//! on. That setting is the whole session's (on GNOME it is the screen reader setting and
//! starts Orca), so the reader doesn't change it: with it off, reading fails and says so.
//! Once AccessKit is active, a window whose last frame was drawn with accessibility off is
//! drawn again before it is read, and objects AccessKit is still registering are waited
//! for.

use crate::gpui;
use crate::nif::{encode_command_result, execute_window_command_with_timeout};
use crate::runtime::RuntimeResource;
use crate::window::WindowCommand;
use atspi_proxies::accessible::AccessibleProxy;
use atspi_proxies::bus::{BusProxy, StatusProxy};
use atspi_proxies::common::{ObjectRefOwned, State};
use atspi_proxies::component::ComponentProxy;
use atspi_proxies::text::TextProxy;
use atspi_proxies::value::ValueProxy;
use atspi_proxies::{CoordType, Interface};
use rustler::{Env, NifMap, NifResult, ResourceArc, Term};
use std::collections::HashMap;
use std::time::{Duration, Instant};
use zbus::names::{BusName, UniqueName};
use zbus::proxy::CacheProperties;
use zbus::zvariant::ObjectPath;
use zbus::Connection;

/// What the GPUI thread knows of a window for the reader.
pub(crate) struct Target {
    /// Its title: the name AccessKit gives its frame.
    title: String,
    /// Device pixels per window point: AccessKit's bounds are device pixels.
    scale: f64,
    /// Whether its last frame was drawn with accessibility on: AccessKit has its tree.
    pub(crate) active: bool,
}

/// The window's title and accessibility state. Runs on the GPUI thread.
pub(crate) fn target(window: &gpui::Window, title: &str) -> Target {
    Target {
        title: title.to_string(),
        scale: f64::from(window.scale_factor()),
        active: window.is_a11y_active(),
    }
}

/// One accessible object as AT-SPI exposes it, in tree order (each after its parent); the
/// window's frame first. `GPUI.Inspector.OSA11y.ATSPI` reads it.
#[derive(Debug, Default, NifMap)]
pub(crate) struct OsNode {
    /// The position of its parent in the list; none for the frame.
    parent: Option<u32>,
    /// AT-SPI's name for its role (`GetRole`): "push button", "toggle button", "entry".
    role: String,
    localized_role: String,
    name: String,
    description: String,
    /// `AccessibleId`: AccessKit's author id, the element's id.
    accessible_id: String,
    /// The states it has (`GetState`): "enabled", "sensitive", "checked", "pressed", ...
    states: Vec<String>,
    attributes: HashMap<String, String>,
    /// The Text interface's text, where it has one.
    text: Option<String>,
    /// The Value interface's current value, where it has one.
    value: Option<f64>,
    /// `[x, y, width, height]` in window points from the content's top-left corner, where
    /// it has the Component interface and extents.
    rect: Option<Vec<f64>>,
}

/// The window's accessibility tree as AT-SPI exposes it.
#[derive(Debug, NifMap)]
pub(crate) struct OsTree {
    platform: String,
    api: String,
    /// Whether the frame is active (AccessKit's window has the platform's focus): its
    /// objects report keyboard focus only then.
    foreground: bool,
    nodes: Vec<OsNode>,
}

/// How long a window may take to draw a frame with accessibility on once AccessKit is
/// active.
const ACTIVATION_TIMEOUT: Duration = Duration::from_secs(10);
/// How often a window being activated is asked whether it has drawn that frame.
const ACTIVATION_POLL: Duration = Duration::from_millis(16);
/// How long AccessKit may take to put the window on the accessibility bus.
const REGISTRATION_TIMEOUT: Duration = Duration::from_secs(5);
/// How often the reader looks again while it waits for AccessKit's objects.
const REGISTRATION_POLL: Duration = Duration::from_millis(50);
/// How long one D-Bus call may take: AccessKit answers from its own thread.
const CALL_TIMEOUT: Duration = Duration::from_secs(5);
/// How long connecting to the session and accessibility buses may take, including auth
/// (which `zbus::connection::Builder::method_timeout` does not cover).
const BUS_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// Deeper than any window's tree; guards against a cycle.
const MAX_DEPTH: usize = 256;

const REGISTRY: &str = "org.a11y.atspi.Registry";
const ROOT_PATH: &str = "/org/a11y/atspi/accessible/root";

/// The `os_accessibility` NIF: `{:ok, tree}` or `{:error, reason}`.
pub(crate) fn os_accessibility_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    window_id: u64,
) -> NifResult<Term<'a>> {
    encode_command_result(env, read(&runtime, window_id))
}

fn read(runtime: &ResourceArc<RuntimeResource>, window_id: u64) -> Result<OsTree, String> {
    let bus = connect_accessibility_bus()?;
    let mut found = ask(runtime, window_id, false)?;
    if !found.active {
        // Bounded OS discovery: AccessKit turned active hands GPUI's thread the request
        // for a tree; the frame drawn after that sends it. Each ask also draws a frame.
        let deadline = Instant::now() + ACTIVATION_TIMEOUT;
        while !found.active {
            if Instant::now() > deadline {
                return Err(
                    "os_accessibility_failed: AccessKit didn't turn the window's \
                     accessibility on within 10 s (is the app on another session bus?)"
                        .to_string(),
                );
            }
            std::thread::sleep(ACTIVATION_POLL);
            found = ask(runtime, window_id, true)?;
        }
        // The frame that first sees accessibility on only turns GPUI's flag on; the one
        // after it sends the tree.
        found = ask(runtime, window_id, true)?;
    }

    // AccessKit registers its objects on the bus from its own thread, after the frame:
    // bounded discovery of the frame, then of a tree that reads through.
    let deadline = Instant::now() + REGISTRATION_TIMEOUT;
    loop {
        let attempt = futures::executor::block_on(async {
            let frame = frame(&bus, &found.title).await?;
            tree(&bus, frame, found.scale)
                .await
                .map_err(|error| Lookup::Unavailable(error.to_string()))
        });
        match attempt {
            Ok(tree) => return Ok(tree),
            Err(Lookup::Failed(reason)) => return Err(reason),
            Err(Lookup::Unavailable(reason)) if Instant::now() > deadline => {
                return Err(format!("os_accessibility_failed: {reason}"));
            }
            Err(Lookup::Unavailable(_reason)) => std::thread::sleep(REGISTRATION_POLL),
        }
    }
}

/// Asks the GPUI thread for the window's `Target`, with `redraw` drawing it again first.
fn ask(
    runtime: &ResourceArc<RuntimeResource>,
    window_id: u64,
    redraw: bool,
) -> Result<Target, String> {
    let (reply, receiver) = std::sync::mpsc::sync_channel(1);
    execute_window_command_with_timeout(
        runtime,
        WindowCommand::OsAccessibilityTarget {
            runtime_id: runtime.id,
            window_id,
            redraw,
            reply,
        },
        receiver,
        Duration::from_secs(5),
    )
}

/// Why the window couldn't be read yet: `Unavailable` while AccessKit may still be
/// registering it, `Failed` when waiting won't help.
enum Lookup {
    Unavailable(String),
    Failed(String),
}

/// Connects to the accessibility bus with a hard wall-clock timeout covering socket
/// connect and SASL authentication as well as method calls.
fn connect_accessibility_bus() -> Result<Connection, String> {
    let (sender, receiver) = std::sync::mpsc::sync_channel(1);
    std::thread::Builder::new()
        .name("gpui-atspi-connect".to_string())
        .spawn(move || {
            let _ = sender.send(futures::executor::block_on(accessibility_bus()));
        })
        .map_err(|error| format!("os_accessibility_failed: {error}"))?;
    receiver.recv_timeout(BUS_CONNECT_TIMEOUT).map_err(|_| {
        "os_accessibility_failed: the accessibility bus isn't running or didn't answer \
         within 10 s"
            .to_string()
    })?
}

/// A connection to the accessibility bus, once the session says a screen reader is on.
async fn accessibility_bus() -> Result<Connection, String> {
    let failed = |error: zbus::Error| format!("os_accessibility_failed: {error}");
    let session = zbus::connection::Builder::session()
        .map_err(failed)?
        .method_timeout(CALL_TIMEOUT)
        .build()
        .await
        .map_err(|error| {
            format!(
                "os_accessibility_unsupported: no D-Bus session bus to find AT-SPI on \
                 ({error})"
            )
        })?;
    let status = StatusProxy::builder(&session)
        .cache_properties(CacheProperties::No)
        .build()
        .await
        .map_err(failed)?;
    let enabled = status.screen_reader_enabled().await.map_err(|error| {
        format!(
            "os_accessibility_unsupported: the session has no AT-SPI accessibility bus \
             (org.a11y.Bus, at-spi2-core's at-spi-bus-launcher): {error}"
        )
    })?;
    if !enabled {
        return Err(
            "os_accessibility_failed: AT-SPI's ScreenReaderEnabled is off on this session \
             bus, so AccessKit doesn't expose the app (it does once a screen reader is on). \
             It is the whole session's setting, and on GNOME it starts Orca: in a session of \
             its own (dbus-run-session, GSETTINGS_BACKEND=memory) turn it on with `dbus-send \
             --session --dest=org.a11y.Bus /org/a11y/bus \
             org.freedesktop.DBus.Properties.Set string:org.a11y.Status \
             string:ScreenReaderEnabled variant:boolean:true`"
                .to_string(),
        );
    }

    let address = match std::env::var("AT_SPI_BUS_ADDRESS") {
        Ok(address) if !address.is_empty() => address,
        _ => BusProxy::builder(&session)
            .cache_properties(CacheProperties::No)
            .build()
            .await
            .map_err(failed)?
            .get_address()
            .await
            .map_err(failed)?,
    };
    zbus::connection::Builder::address(address.as_str())
        .map_err(failed)?
        .method_timeout(CALL_TIMEOUT)
        .build()
        .await
        .map_err(|error| {
            format!(
                "os_accessibility_failed: the accessibility bus isn't running or couldn't \
                 be reached at {address}: {error}"
            )
        })
}

/// An accessible object: its owner's unique name and its path.
#[derive(Clone)]
struct Object {
    name: UniqueName<'static>,
    path: ObjectPath<'static>,
}

impl Object {
    fn from_ref(object: &ObjectRefOwned) -> Option<Self> {
        Some(Self {
            name: object.name()?.clone(),
            path: object.path().clone(),
        })
    }
}

/// This process's application in the registry, and in it the frame of the window titled
/// `title`.
async fn frame(bus: &Connection, title: &str) -> Result<Object, Lookup> {
    let unavailable = |error: zbus::Error| Lookup::Unavailable(error.to_string());
    let desktop = AccessibleProxy::builder(bus)
        .destination(REGISTRY)
        .and_then(|builder| builder.path(ROOT_PATH))
        .map_err(unavailable)?
        .cache_properties(CacheProperties::No)
        .build()
        .await
        .map_err(unavailable)?;
    let dbus = zbus::fdo::DBusProxy::new(bus).await.map_err(unavailable)?;
    let pid = std::process::id();

    let mut application = None;
    for app in desktop.get_children().await.map_err(unavailable)? {
        let Some(app) = Object::from_ref(&app) else {
            continue;
        };
        let owner = dbus
            .get_connection_unix_process_id(BusName::Unique(app.name.clone()))
            .await;
        if owner.is_ok_and(|owner| owner == pid) {
            application = Some(app);
            break;
        }
    }
    let application = application.ok_or_else(|| {
        Lookup::Unavailable(
            "AccessKit hasn't registered the app with AT-SPI's registry".to_string(),
        )
    })?;

    let mut frames = Vec::new();
    for window in accessible(bus, &application)
        .await
        .map_err(unavailable)?
        .get_children()
        .await
        .map_err(unavailable)?
    {
        let Some(window) = Object::from_ref(&window) else {
            continue;
        };
        if accessible(bus, &window)
            .await
            .map_err(unavailable)?
            .name()
            .await
            .ok()
            .as_deref()
            == Some(title)
        {
            frames.push(window);
        }
    }
    match frames.len() {
        0 => Err(Lookup::Unavailable(format!(
            "the app has no AT-SPI frame named {title:?}"
        ))),
        1 => Ok(frames.remove(0)),
        count => Err(Lookup::Failed(format!(
            "os_accessibility_failed: {count} of the app's windows are titled {title:?} and \
             AT-SPI tells them apart by title only"
        ))),
    }
}

async fn accessible<'a>(bus: &'a Connection, object: &Object) -> zbus::Result<AccessibleProxy<'a>> {
    AccessibleProxy::builder(bus)
        .destination(BusName::Unique(object.name.clone()))?
        .path(object.path.clone())?
        .cache_properties(CacheProperties::No)
        .build()
        .await
}

/// The frame and its descendants, depth first, each after its parent.
async fn tree(bus: &Connection, frame: Object, scale: f64) -> zbus::Result<OsTree> {
    let mut nodes = Vec::new();
    let mut foreground = false;
    // Objects still to read, the next on top, with their parent's position and depth.
    let mut pending = vec![(frame, None, 0)];
    while let Some((object, parent, depth)) = pending.pop() {
        let accessible = accessible(bus, &object).await?;
        let states: Vec<State> = accessible.get_state().await?.iter().collect();
        if parent.is_none() {
            foreground = states.contains(&State::Active);
        }
        let interfaces = accessible.get_interfaces().await?;
        let text = if interfaces.contains(Interface::Text) {
            let text = proxy::<TextProxy>(bus, &object).await?;
            let count = text.character_count().await?;
            if count > 0 {
                Some(text.get_text(0, count).await?)
            } else {
                Some(String::new())
            }
        } else {
            None
        };
        let value = if interfaces.contains(Interface::Value) {
            Some(
                proxy::<ValueProxy>(bus, &object)
                    .await?
                    .current_value()
                    .await?,
            )
        } else {
            None
        };
        let rect = if interfaces.contains(Interface::Component) {
            let extents = proxy::<ComponentProxy>(bus, &object)
                .await?
                .get_extents(CoordType::Window)
                .await?;
            rect_points(extents, scale)
        } else {
            None
        };

        let index = nodes.len() as u32;
        nodes.push(OsNode {
            parent,
            role: accessible.get_role().await?.name().to_string(),
            localized_role: accessible.get_localized_role_name().await?,
            name: accessible.name().await?,
            description: accessible.description().await?,
            accessible_id: accessible.accessible_id().await.unwrap_or_default(),
            states: states
                .iter()
                .map(|state| state.to_static_str().to_string())
                .collect(),
            attributes: accessible.get_attributes().await?,
            text,
            value,
            rect,
        });

        if depth < MAX_DEPTH {
            let children = accessible.get_children().await?;
            pending.extend(
                children
                    .iter()
                    .rev()
                    .filter_map(Object::from_ref)
                    .map(|child| (child, Some(index), depth + 1)),
            );
        }
    }

    Ok(OsTree {
        platform: "linux".to_string(),
        api: "atspi".to_string(),
        foreground,
        nodes,
    })
}

/// A proxy of another of `object`'s interfaces.
async fn proxy<'a, P>(bus: &'a Connection, object: &Object) -> zbus::Result<P>
where
    P: From<zbus::Proxy<'a>> + zbus::proxy::Defaults,
{
    zbus::proxy::Builder::<P>::new(bus)
        .destination(BusName::Unique(object.name.clone()))?
        .path(object.path.clone())?
        .cache_properties(CacheProperties::No)
        .build()
        .await
}

/// Converts AT-SPI window-relative extents in device pixels to `[x, y, w, h]` points.
/// Returns `None` for invalid extents (AccessKit answers `-1`s for objects without bounds).
fn rect_points((x, y, width, height): (i32, i32, i32, i32), scale: f64) -> Option<Vec<f64>> {
    (width >= 0 && height >= 0).then(|| {
        [x, y, width, height]
            .map(|pixels| points(pixels, scale))
            .to_vec()
    })
}

/// Device pixels as window points, to a hundredth.
fn points(pixels: i32, scale: f64) -> f64 {
    let scale = if scale > 0.0 { scale } else { 1.0 };
    (f64::from(pixels) / scale * 100.0).round() / 100.0
}

#[cfg(test)]
mod tests {
    use super::{points, rect_points};

    #[test]
    fn converts_pixels_to_points_with_scale_and_rounding() {
        assert_eq!(points(100, 1.0), 100.0);
        assert_eq!(points(100, 2.0), 50.0);
        assert_eq!(points(10, 1.5), 6.67);
        assert_eq!(points(40, 0.0), 40.0);
        assert_eq!(points(40, -2.0), 40.0);
    }

    #[test]
    fn drops_invalid_negative_extents() {
        assert_eq!(rect_points((-1, -1, -1, -1), 1.0), None);
        assert_eq!(rect_points((10, 20, -1, 30), 1.0), None);
        assert_eq!(rect_points((10, 20, 30, -1), 1.0), None);
        assert_eq!(
            rect_points((24, 48, 200, 64), 2.0),
            Some(vec![12.0, 24.0, 100.0, 32.0])
        );
        assert_eq!(
            rect_points((0, 0, 0, 0), 1.0),
            Some(vec![0.0, 0.0, 0.0, 0.0])
        );
    }
}
