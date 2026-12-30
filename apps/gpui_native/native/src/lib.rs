#[cfg(feature = "real-gpui")]
use rustler::Atom;
use rustler::{Binary, Encoder, Env, NifMap, NifResult, ResourceArc, Term};

#[cfg(feature = "real-gpui")]
use futures::{channel::mpsc, StreamExt};
#[cfg(feature = "real-gpui")]
use gpui::Styled;
#[cfg(feature = "real-gpui")]
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
};
#[cfg(feature = "real-gpui")]
use zed_gpui as gpui;

#[cfg(feature = "real-gpui")]
mod app_icon;
#[cfg(feature = "real-gpui")]
mod app_identity;
#[cfg(feature = "components")]
mod component_host;
#[cfg(feature = "components")]
mod component_options;
#[cfg(feature = "components")]
use component_options::{radio_options_to_owner, select_options_to_owner};
#[cfg(feature = "real-gpui")]
mod announce;
#[cfg(feature = "real-gpui")]
mod clock;
#[cfg(feature = "real-gpui")]
mod covered;
mod crash;
#[cfg(not(feature = "real-gpui"))]
mod disabled;
#[cfg(feature = "real-gpui")]
use crash::test_crash_impl;
mod event;
#[cfg(feature = "real-gpui")]
use clock::clock_impl;
#[cfg(feature = "real-gpui")]
mod headless;
#[cfg(feature = "real-gpui")]
mod host;
#[cfg(feature = "real-gpui")]
mod input;
#[cfg(feature = "real-gpui")]
mod inspect;
#[cfg(feature = "real-gpui")]
use inspect::{
    capture_support_impl, capture_window_impl, inject_input_impl, inspect_layout_impl,
    inspect_window_impl,
};
mod native_build;
use native_build::native_build_impl;
mod native_test;
#[cfg(all(
    feature = "real-gpui",
    not(any(target_os = "macos", target_os = "linux"))
))]
mod os_accessibility;
// macOS reads NSAccessibility on the main thread, so its reader is a module of its own.
#[cfg(all(feature = "real-gpui", target_os = "macos"))]
#[path = "os_accessibility_macos.rs"]
mod os_accessibility;
// Linux reads AT-SPI over D-Bus, an AT-SPI client of its own.
#[cfg(all(feature = "real-gpui", target_os = "linux"))]
#[path = "os_accessibility_linux.rs"]
mod os_accessibility;
#[cfg(feature = "real-gpui")]
use os_accessibility::os_accessibility_impl;
#[cfg(feature = "real-gpui")]
mod perf;
#[cfg(feature = "real-gpui")]
use perf::frame_times_impl;
#[cfg(feature = "real-gpui")]
mod record;
#[cfg(feature = "real-gpui")]
use record::observe_input_impl;
#[cfg(feature = "components")]
mod rendered_control;
#[cfg(feature = "real-gpui")]
mod resource;
mod runtime;
#[cfg(feature = "real-gpui")]
mod stream;
#[cfg(feature = "real-gpui")]
use stream::{
    stream_await_impl, stream_close_impl, stream_open_impl, stream_push_impl, stream_stats_impl,
    StreamResource,
};
#[cfg(feature = "real-gpui")]
mod system_text_scale;
#[cfg(feature = "real-gpui")]
use system_text_scale::text_scale_impl;
#[cfg(feature = "real-gpui")]
mod environment;
#[cfg(feature = "real-gpui")]
use environment::{appearance_impl, clipboard_impl};
#[cfg(all(test, feature = "real-gpui"))]
mod atlas_edge_tests;
#[cfg(all(test, feature = "real-gpui"))]
mod layout_cache_tests;
#[cfg(all(test, feature = "real-gpui"))]
mod line_wrap_tests;
#[cfg(all(test, feature = "real-gpui"))]
mod numeric_digits_tests;
#[cfg(all(test, feature = "real-gpui"))]
mod rounded_clip_tests;
mod text_buffer;
#[cfg(feature = "components")]
mod theme_colors;
#[cfg(feature = "real-gpui")]
mod ui_scale;
#[cfg(feature = "real-gpui")]
mod window_codec;
#[cfg(feature = "real-gpui")]
mod window_state;
#[cfg(not(feature = "real-gpui"))]
use disabled::*;
#[cfg(feature = "components")]
use event::push_event_sequenced;
use event::{
    decode_event_value, encode_native_event, push_event, EventValue, InputKind, NativeEvent,
};
#[cfg(feature = "components")]
use event::{TextCaretGeometry, TextRangeGeometry, TextRectangle, TextViewportGeometry};
#[cfg(feature = "components")]
use event::{TransferEventValue, TransferPayload};
#[cfg(feature = "real-gpui")]
use input::{bind_input_keys, NativeTextInput};
#[cfg(feature = "real-gpui")]
use resource::{decode_raster_resource, decode_resource_ref, ImageData};
use runtime::{RuntimeResource, SharedRuntime};
#[cfg(feature = "components")]
use text_buffer::{
    byte_range_to_selection, next_native_transaction_id, position_to_byte_offset,
    selection_to_byte_range,
};
use text_buffer::{TextBufferError, TextBufferResource};

include!("generated/atoms.rs");
include!("generated/rusty.rs");
include!("generated/runtime_boundary.rs");
include!("generated/test_boundary.rs");
include!("generated/text_types.rs");
include!("generated/text_boundary.rs");
include!("generated/event_boundary.rs");
#[cfg(feature = "components")]
use gpui_components::host_contract::ComponentValue;

include!("generated/extensions.rs");
include!("generated/component_event_transport.rs");
include!("generated/component_adapters.rs");
include!("generated/style_adapter.rs");
#[cfg(not(feature = "real-gpui"))]
include!("generated/disabled_resource_boundary.rs");
#[cfg(not(feature = "real-gpui"))]
include!("generated/disabled_window.rs");
#[cfg(feature = "real-gpui")]
include!("generated/resource_boundary.rs");
#[cfg(feature = "real-gpui")]
include!("generated/window.rs");
#[cfg(feature = "components")]
include!("generated/schema.rs");
#[cfg(not(feature = "components"))]
include!("generated/vanilla_schema.rs");

#[cfg(feature = "real-gpui")]
mod decode;
#[cfg(feature = "real-gpui")]
use decode::decode_tree;
#[cfg(feature = "real-gpui")]
mod element;
mod nif;
#[cfg(feature = "real-gpui")]
mod window;

#[cfg(feature = "real-gpui")]
use element::*;
use nif::*;
#[cfg(feature = "real-gpui")]
use window::*;
#[cfg(feature = "real-gpui")]
use window_codec::*;

fn load(env: Env, _load_info: Term) -> bool {
    crash::install();
    native_build::record_loaded_file();
    runtime::stop_gpui_on_halt(env);
    true
}

rustler::init!("Elixir.GPUI.Native.NIF", load = load);
