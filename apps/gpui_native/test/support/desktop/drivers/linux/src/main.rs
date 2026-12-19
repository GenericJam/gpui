use std::{env, error::Error, fs::File, io, io::Write, process, thread};
use x11rb::{
    connection::Connection,
    properties::WmSizeHints,
    protocol::{
        xproto::{
            AtomEnum, ChangeWindowAttributesAux, ClientMessageEvent, ConfigureWindowAux,
            ConnectionExt, CreateWindowAux, EventMask, ImageFormat, PropMode, WindowClass,
            KEY_PRESS_EVENT, KEY_RELEASE_EVENT,
        },
        xtest::ConnectionExt as _,
        Event,
    },
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
    CURRENT_TIME,
};

fn main() -> Result<(), Box<dyn Error>> {
    let args = env::args().skip(1).collect::<Vec<_>>();

    match args.as_slice() {
        [command, window] if command == "close-window" => close_window(window.parse()?),
        [command, window] if command == "minimum-size" => minimum_size(window.parse()?),
        [command, window, path] if command == "capture-window" => {
            capture_window(window.parse()?, path)
        }
        [command] if command == "window-manager" => window_manager(),
        [command] if command == "stale-window-manager" => stale_window_manager(),
        [command] if command == "clear-window-manager" => clear_window_manager(),
        [command, actions @ ..] if command == "keys" => keys(actions),
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "usage: gpui-e2e-driver close-window WINDOW_ID | minimum-size WINDOW_ID | \
             capture-window WINDOW_ID PATH | window-manager | stale-window-manager | \
             clear-window-manager | keys (down|up KEY)...",
        )
        .into()),
    }
}

fn close_window(window: u32) -> Result<(), Box<dyn Error>> {
    let (connection, _screen) = x11rb::connect(None)?;
    let wm_protocols = connection
        .intern_atom(false, b"WM_PROTOCOLS")?
        .reply()?
        .atom;
    let wm_delete_window = connection
        .intern_atom(false, b"WM_DELETE_WINDOW")?
        .reply()?
        .atom;
    let event = ClientMessageEvent::new(
        32,
        window,
        wm_protocols,
        [wm_delete_window, CURRENT_TIME, 0, 0, 0],
    );

    connection
        .send_event(false, window, EventMask::NO_EVENT, event)?
        .check()?;
    connection.flush()?;
    Ok(())
}

/// Prints the minimum size in the window's WM_NORMAL_HINTS, `WIDTH HEIGHT` in pixels, or
/// nothing when it gives none.
fn minimum_size(window: u32) -> Result<(), Box<dyn Error>> {
    let (connection, _screen) = x11rb::connect(None)?;
    let hints = WmSizeHints::get_normal_hints(&connection, window)?.reply()?;
    if let Some((width, height)) = hints.and_then(|hints| hints.min_size) {
        println!("{width} {height}");
    }
    Ok(())
}

/// Presses and releases keys through XTest, to the focused window, all in one request
/// batch: the X server queues the events together, so the app reads them in one go.
/// `KEY` is a keysym name (see `keysym`).
fn keys(keys: &[String]) -> Result<(), Box<dyn Error>> {
    let (connection, _screen) = x11rb::connect(None)?;
    let setup = connection.setup();
    let (min_keycode, max_keycode) = (setup.min_keycode, setup.max_keycode);
    let mapping = connection
        .get_keyboard_mapping(min_keycode, max_keycode - min_keycode + 1)?
        .reply()?;
    let per_keycode = usize::from(mapping.keysyms_per_keycode);
    let invalid = |message: String| io::Error::new(io::ErrorKind::InvalidInput, message);

    if !keys.len().is_multiple_of(2) {
        return Err(invalid("keys: (down|up KEY)...".into()).into());
    }
    for pair in keys.chunks(2) {
        let event = match pair[0].as_str() {
            "down" => KEY_PRESS_EVENT,
            "up" => KEY_RELEASE_EVENT,
            action => return Err(invalid(format!("keys: {action} is not down or up")).into()),
        };
        let keysym = keysym(&pair[1]).ok_or_else(|| invalid(format!("unknown key {}", pair[1])))?;
        let index = mapping
            .keysyms
            .chunks(per_keycode)
            .position(|keysyms| keysyms.contains(&keysym))
            .ok_or_else(|| invalid(format!("no keycode for {}", pair[1])))?;
        let keycode = min_keycode + u8::try_from(index)?;
        connection.xtest_fake_input(event, keycode, CURRENT_TIME, x11rb::NONE, 0, 0, 0)?;
    }
    // A round trip: the server has handled the fake input before this returns.
    connection.get_input_focus()?.reply()?;
    Ok(())
}

/// The keysym of an X keysym name: one printable ASCII character, or a named key.
fn keysym(name: &str) -> Option<u32> {
    match name.as_bytes() {
        [byte] if byte.is_ascii_graphic() => Some(u32::from(byte.to_ascii_lowercase())),
        _ => match name {
            "space" => Some(0x0020),
            "BackSpace" => Some(0xff08),
            "Tab" => Some(0xff09),
            "Return" => Some(0xff0d),
            "Escape" => Some(0xff1b),
            "Left" => Some(0xff51),
            "Up" => Some(0xff52),
            "Right" => Some(0xff53),
            "Down" => Some(0xff54),
            _ => None,
        },
    }
}

/// A window manager without EWMH (as twm): owns the root window's substructure redirect,
/// maps the windows that ask to be mapped and configures them as they ask. Prints `ready`,
/// then `activate WINDOW` for each `_NET_ACTIVE_WINDOW` request, which it doesn't act on.
/// Stops when its standard input gets a line or closes.
fn window_manager() -> Result<(), Box<dyn Error>> {
    let (connection, screen) = x11rb::connect(None)?;
    let root = connection.setup().roots[screen].root;
    let active_window = atom(&connection, b"_NET_ACTIVE_WINDOW")?;
    let redirect = ChangeWindowAttributesAux::new()
        .event_mask(EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY);
    connection
        .change_window_attributes(root, &redirect)?
        .check()?;
    println!("ready");

    thread::spawn(|| {
        let _ = io::stdin().read_line(&mut String::new());
        process::exit(0);
    });

    loop {
        match connection.wait_for_event()? {
            Event::MapRequest(request) => {
                connection.map_window(request.window)?;
            }
            Event::ConfigureRequest(request) => {
                let configure = ConfigureWindowAux::from_configure_request(&request);
                connection.configure_window(request.window, &configure)?;
            }
            Event::ClientMessage(message) if message.type_ == active_window => {
                println!("activate {}", message.window);
            }
            _ => {}
        }
        connection.flush()?;
    }
}

/// Leaves on the root window the EWMH properties of a window manager that died: it
/// supports `_NET_ACTIVE_WINDOW`, and its supporting window goes away with this process.
fn stale_window_manager() -> Result<(), Box<dyn Error>> {
    let (connection, screen) = x11rb::connect(None)?;
    let root = connection.setup().roots[screen].root;
    let supported = atom(&connection, b"_NET_SUPPORTED")?;
    let active_window = atom(&connection, b"_NET_ACTIVE_WINDOW")?;
    let check = atom(&connection, b"_NET_SUPPORTING_WM_CHECK")?;

    let window = connection.generate_id()?;
    connection
        .create_window(
            0,
            window,
            root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_ONLY,
            0,
            &CreateWindowAux::new(),
        )?
        .check()?;
    for (on, property, kind, value) in [
        (window, check, AtomEnum::WINDOW, window),
        (root, check, AtomEnum::WINDOW, window),
        (root, supported, AtomEnum::ATOM, active_window),
    ] {
        connection
            .change_property32(PropMode::REPLACE, on, property, kind, &[value])?
            .check()?;
    }
    Ok(())
}

/// Removes what `stale_window_manager` left.
fn clear_window_manager() -> Result<(), Box<dyn Error>> {
    let (connection, screen) = x11rb::connect(None)?;
    let root = connection.setup().roots[screen].root;
    for name in [&b"_NET_SUPPORTED"[..], b"_NET_SUPPORTING_WM_CHECK"] {
        let property = atom(&connection, name)?;
        connection.delete_property(root, property)?.check()?;
    }
    Ok(())
}

fn atom(connection: &RustConnection, name: &[u8]) -> Result<u32, Box<dyn Error>> {
    Ok(connection.intern_atom(false, name)?.reply()?.atom)
}

fn capture_window(window: u32, path: &str) -> Result<(), Box<dyn Error>> {
    let (connection, _screen) = x11rb::connect(None)?;
    let geometry = connection.get_geometry(window)?.reply()?;
    let image = connection
        .get_image(
            ImageFormat::Z_PIXMAP,
            window,
            0,
            0,
            geometry.width,
            geometry.height,
            u32::MAX,
        )?
        .reply()?;

    let width = usize::from(geometry.width);
    let height = usize::from(geometry.height);
    let row_size = (width * 3 + 3) & !3;
    let image_size = row_size * height;
    let file_size = 54 + image_size;
    let mut header = Vec::with_capacity(54);
    header.extend_from_slice(b"BM");
    header.extend_from_slice(&(file_size as u32).to_le_bytes());
    header.extend_from_slice(&[0; 4]);
    header.extend_from_slice(&54_u32.to_le_bytes());
    header.extend_from_slice(&40_u32.to_le_bytes());
    header.extend_from_slice(&(width as i32).to_le_bytes());
    header.extend_from_slice(&(height as i32).to_le_bytes());
    header.extend_from_slice(&1_u16.to_le_bytes());
    header.extend_from_slice(&24_u16.to_le_bytes());
    header.extend_from_slice(&0_u32.to_le_bytes());
    header.extend_from_slice(&(image_size as u32).to_le_bytes());
    header.extend_from_slice(&2835_i32.to_le_bytes());
    header.extend_from_slice(&2835_i32.to_le_bytes());
    header.extend_from_slice(&[0; 8]);

    let mut file = File::create(path)?;
    file.write_all(&header)?;
    let padding = vec![0; row_size - width * 3];
    for row in (0..height).rev() {
        let start = row * width * 4;
        for pixel in image.data[start..start + width * 4].as_chunks::<4>().0 {
            file.write_all(&pixel[..3])?;
        }
        file.write_all(&padding)?;
    }
    Ok(())
}
