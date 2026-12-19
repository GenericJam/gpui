//! Streamed image resources (`GPUI.Stream`): live video or camera frames an `img` shows in
//! place, without a resource replacement or a tree update through the BEAM per frame.
//!
//! A push keeps the caller's binary (no copy) as the stream's one pending frame; a newer
//! push replaces it. The stream's decoder thread turns the pending frame into a BGRA image
//! (the one copy) and makes it the one ready frame, again replacing an older one nobody
//! drew, and asks the windows showing the stream to draw again. A window drawing the
//! stream takes the ready frame and frees the image it drew before once its next frame is
//! on screen. Nothing queues: a display slower than the pushes drops frames, latest wins.

use crate::{atoms, gpui, RuntimeResource, SharedRuntime, WindowCommand};
use futures::channel::mpsc;
use rustler::{
    env::SavedTerm, Binary, Encoder, Env, NifMap, NifResult, OwnedEnv, ResourceArc, Term,
};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// The largest frame side accepted, as GPU textures go.
const MAX_SIDE: u32 = 16_384;

/// How a pushed frame's bytes are laid out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum FrameFormat {
    /// 4 bytes a pixel: red, green, blue, alpha.
    Rgba,
    /// 4 bytes a pixel: blue, green, red, alpha.
    Bgra,
    /// A full-size luma plane, then a half-size plane of interleaved U, V samples.
    Nv12,
    /// 2 bytes a pixel, packed as Y0 U Y1 V for each pair of pixels.
    Yuy2,
    /// A JPEG file; its size comes from the file.
    Jpeg,
}

impl FrameFormat {
    fn parse(name: &str) -> Option<Self> {
        Some(match name {
            "rgba" => Self::Rgba,
            "bgra" => Self::Bgra,
            "nv12" => Self::Nv12,
            "yuy2" => Self::Yuy2,
            "jpeg" => Self::Jpeg,
            _ => return None,
        })
    }

    /// Bytes of one row of `width` pixels, without padding (a luma row for NV12).
    fn row_bytes(self, width: u32) -> usize {
        let width = width as usize;
        match self {
            Self::Rgba | Self::Bgra => width * 4,
            Self::Yuy2 => width * 2,
            Self::Nv12 | Self::Jpeg => width,
        }
    }
}

/// A pushed frame's format and, for raw formats, size and row stride (bytes from one row to
/// the next; `0` for unpadded rows).
#[derive(Clone, Copy, Debug)]
pub(crate) struct FrameLayout {
    pub(crate) format: FrameFormat,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) stride: u32,
}

impl FrameLayout {
    fn stride(&self) -> usize {
        match self.stride {
            0 => self.format.row_bytes(self.width),
            stride => stride as usize,
        }
    }

    /// Checks a frame's bytes against the layout, before the frame is kept.
    fn validate(&self, data: &[u8]) -> Result<(), &'static str> {
        if self.format == FrameFormat::Jpeg {
            return if data.starts_with(&[0xFF, 0xD8, 0xFF]) {
                Ok(())
            } else {
                Err("invalid_jpeg")
            };
        }
        if self.width == 0 || self.height == 0 || self.width > MAX_SIDE || self.height > MAX_SIDE {
            return Err("invalid_frame_size");
        }
        if matches!(self.format, FrameFormat::Nv12 | FrameFormat::Yuy2)
            && !(self.width.is_multiple_of(2) && self.height.is_multiple_of(2))
        {
            return Err("odd_frame_size");
        }
        if self.stride() < self.format.row_bytes(self.width) {
            return Err("invalid_frame_stride");
        }
        if data.len() < self.data_len() {
            return Err("frame_data_too_short");
        }
        Ok(())
    }

    /// Bytes a frame needs: its rows, the last one unpadded. NV12's chroma plane (half as
    /// many rows, each `width` bytes of U, V pairs) starts after the luma plane's padded
    /// rows.
    fn data_len(&self) -> usize {
        let (stride, height) = (self.stride(), self.height as usize);
        let row_bytes = self.format.row_bytes(self.width);
        match self.format {
            FrameFormat::Nv12 => stride * height + (height / 2 - 1) * stride + row_bytes,
            _ => (height - 1) * stride + row_bytes,
        }
    }
}

/// Converts a frame to BGRA (what GPUI uploads), unpadded: `(width, height, pixels)`.
pub(crate) fn to_bgra(
    layout: &FrameLayout,
    data: &[u8],
) -> Result<(u32, u32, Vec<u8>), &'static str> {
    if layout.format == FrameFormat::Jpeg {
        return decode_jpeg(data);
    }
    layout.validate(data)?;
    let (width, height, stride) = (
        layout.width as usize,
        layout.height as usize,
        layout.stride(),
    );
    let mut out = vec![0u8; width * height * 4];
    let rows = out.chunks_exact_mut(width * 4).enumerate();
    match layout.format {
        FrameFormat::Bgra => {
            for (row, out) in rows {
                out.copy_from_slice(&data[row * stride..][..width * 4]);
            }
        }
        FrameFormat::Rgba => {
            for (row, out) in rows {
                out.copy_from_slice(&data[row * stride..][..width * 4]);
                for pixel in out.as_chunks_mut::<4>().0 {
                    pixel.swap(0, 2);
                }
            }
        }
        FrameFormat::Nv12 => {
            let (luma, chroma) = data.split_at(stride * height);
            for (row, out) in rows {
                let luma = &luma[row * stride..][..width];
                let chroma = &chroma[row / 2 * stride..][..width];
                for ((y, uv), out) in luma
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .zip(chroma.as_chunks::<2>().0)
                    .zip(out.as_chunks_mut::<8>().0)
                {
                    yuv_pair(y[0], y[1], uv[0], uv[1], out);
                }
            }
        }
        FrameFormat::Yuy2 => {
            for (row, out) in rows {
                let packed = &data[row * stride..][..width * 2];
                for (yuyv, out) in packed
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .zip(out.as_chunks_mut::<8>().0)
                {
                    yuv_pair(yuyv[0], yuyv[2], yuyv[1], yuyv[3], out);
                }
            }
        }
        FrameFormat::Jpeg => unreachable!("decoded above"),
    }
    Ok((layout.width, layout.height, out))
}

/// Two horizontally neighbouring pixels sharing one U, V sample, as BGRA: BT.601, limited
/// (video) range, as cameras deliver NV12 and YUY2.
#[inline]
fn yuv_pair(y0: u8, y1: u8, u: u8, v: u8, out: &mut [u8; 8]) {
    let (d, e) = (i32::from(u) - 128, i32::from(v) - 128);
    let (red, green, blue) = (409 * e, -100 * d - 208 * e, 516 * d);
    for (y, out) in [y0, y1].into_iter().zip(out.as_chunks_mut::<4>().0) {
        let c = 298 * (i32::from(y) - 16) + 128;
        *out = [
            ((c + blue) >> 8).clamp(0, 255) as u8,
            ((c + green) >> 8).clamp(0, 255) as u8,
            ((c + red) >> 8).clamp(0, 255) as u8,
            255,
        ];
    }
}

fn decode_jpeg(data: &[u8]) -> Result<(u32, u32, Vec<u8>), &'static str> {
    use zune_jpeg::zune_core::{
        bytestream::ZCursor, colorspace::ColorSpace, options::DecoderOptions,
    };

    let options = DecoderOptions::default().jpeg_set_out_colorspace(ColorSpace::BGRA);
    let mut decoder = zune_jpeg::JpegDecoder::new_with_options(ZCursor::new(data), options);
    let pixels = decoder.decode().map_err(|_error| "invalid_jpeg")?;
    let info = decoder.info().ok_or("invalid_jpeg")?;
    Ok((u32::from(info.width), u32::from(info.height), pixels))
}

/// A pushed frame's bytes: the caller's binary, kept alive in an environment of its own
/// rather than copied.
enum FrameBytes {
    Term {
        env: OwnedEnv,
        term: SavedTerm,
    },
    #[cfg(test)]
    Owned(Vec<u8>),
}

impl FrameBytes {
    fn with<R>(&self, read: impl FnOnce(&[u8]) -> R) -> R {
        match self {
            Self::Term { env, term } => env.run(|env| match term.load(env).decode::<Binary>() {
                Ok(binary) => read(binary.as_slice()),
                Err(_error) => read(&[]),
            }),
            #[cfg(test)]
            Self::Owned(bytes) => read(bytes),
        }
    }
}

struct PendingFrame {
    seq: u64,
    layout: FrameLayout,
    bytes: FrameBytes,
}

#[derive(Clone)]
struct DecodedFrame {
    seq: u64,
    image: Arc<gpui::RenderImage>,
}

/// What a window draws of a stream in a frame.
#[derive(Default)]
struct StreamDraw {
    image: Option<Arc<gpui::RenderImage>>,
    /// The image the window drew before, to free once this frame is on screen.
    previous: Option<Arc<gpui::RenderImage>>,
    /// The frame this draw is the first to draw, if any.
    first: Option<ShownFrame>,
}

/// A frame a window drew, and its size.
#[derive(Clone, Copy)]
struct ShownFrame {
    seq: u64,
    width: u32,
    height: u32,
}

/// What became of a stream's frames so far, for `GPUI.Stream.stats/1`. Every pushed frame
/// is `presented` (a window drew it), `dropped` (a newer one replaced it first), `failed`
/// (it didn't decode) or still on its way (at most one waiting, one decoding, one ready).
#[derive(Clone, Debug, Default, NifMap)]
pub(crate) struct StreamStats {
    pub(crate) pushed: u64,
    pub(crate) decoded: u64,
    pub(crate) presented: u64,
    pub(crate) dropped: u64,
    pub(crate) failed: u64,
    /// The sequence number of the frame on display, if any: the latest one a window
    /// finished drawing.
    pub(crate) shown: Option<u64>,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) last_error: Option<String>,
}

#[derive(Default)]
struct StreamState {
    next_seq: u64,
    pending: Option<PendingFrame>,
    decoding: Option<u64>,
    ready: Option<DecodedFrame>,
    current: Option<DecodedFrame>,
    /// The newest frame a window took for a draw that isn't complete yet (`frame_shown`).
    drawing: Option<u64>,
    /// The image each window drew last, freed from its texture atlas once it draws another.
    drawn: HashMap<u64, Arc<gpui::RenderImage>>,
    /// Windows that drew the stream since its last redraw request: the next ready frame
    /// redraws them. A window that no longer shows the stream drops out.
    viewers: HashSet<u64>,
    failure: Option<(u64, String)>,
    closed: bool,
    stats: StreamStats,
}

/// Draws the windows (`None`: every window of the runtime) showing a stream again, and
/// frees the images a window no longer shows after its next frame.
pub(crate) struct Redraw {
    pub(crate) runtime_id: u64,
    pub(crate) windows: Option<Vec<u64>>,
    pub(crate) release: Vec<(u64, Arc<gpui::RenderImage>)>,
}

pub(crate) struct Stream {
    runtime_id: u64,
    commands: mpsc::UnboundedSender<WindowCommand>,
    state: Mutex<StreamState>,
    /// Signals the decoder (a pending frame, closing) and `await_shown` (a frame shown or
    /// failed, closing).
    changed: Condvar,
}

impl Stream {
    fn new(runtime_id: u64, commands: mpsc::UnboundedSender<WindowCommand>) -> Self {
        Self {
            runtime_id,
            commands,
            state: Mutex::default(),
            changed: Condvar::new(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, StreamState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn redraw(&self, windows: Option<Vec<u64>>, release: Vec<(u64, Arc<gpui::RenderImage>)>) {
        let _ = self
            .commands
            .unbounded_send(WindowCommand::StreamRedraw(Redraw {
                runtime_id: self.runtime_id,
                windows,
                release,
            }));
    }

    /// Makes a frame the pending one, replacing (dropping) a pending frame not yet decoded.
    fn push(&self, layout: FrameLayout, bytes: FrameBytes) -> Result<u64, &'static str> {
        let mut state = self.lock();
        if state.closed {
            return Err("closed");
        }
        state.next_seq += 1;
        let seq = state.next_seq;
        state.stats.pushed += 1;
        if state
            .pending
            .replace(PendingFrame { seq, layout, bytes })
            .is_some()
        {
            state.stats.dropped += 1;
        }
        drop(state);
        self.changed.notify_all();
        Ok(seq)
    }

    /// The pending frame, to decode; `None` once the stream is closed.
    fn take_pending(&self, wait: bool) -> Option<PendingFrame> {
        let mut state = self.lock();
        loop {
            if state.closed {
                return None;
            }
            if let Some(frame) = state.pending.take() {
                state.decoding = Some(frame.seq);
                return Some(frame);
            }
            if !wait {
                return None;
            }
            state = self
                .changed
                .wait(state)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
        }
    }

    /// Makes a decoded frame the ready one, replacing (dropping) a ready frame no window
    /// drew, and asks the windows showing the stream to draw it.
    fn finish_decode(&self, seq: u64, result: Result<Arc<gpui::RenderImage>, &'static str>) {
        let mut state = self.lock();
        state.decoding = None;
        if state.closed {
            return;
        }
        let image = match result {
            Ok(image) => image,
            Err(reason) => {
                state.stats.failed += 1;
                state.stats.last_error = Some(reason.to_string());
                state.failure = Some((seq, reason.to_string()));
                drop(state);
                self.changed.notify_all();
                return;
            }
        };
        state.stats.decoded += 1;
        if state.ready.replace(DecodedFrame { seq, image }).is_some() {
            state.stats.dropped += 1;
        }
        let viewers: Vec<u64> = state.viewers.drain().collect();
        drop(state);
        if !viewers.is_empty() {
            self.redraw(Some(viewers), Vec::new());
        }
    }

    /// What window `window_id` draws of the stream now: the ready frame, if there is one,
    /// becomes the current one and is the draw's `first`, shown (`frame_shown`) once the
    /// draw is complete.
    fn frame_for(&self, window_id: u64) -> StreamDraw {
        let mut state = self.lock();
        if state.closed {
            return StreamDraw::default();
        }
        state.viewers.insert(window_id);
        let mut first = None;
        if let Some(frame) = state.ready.take() {
            state.stats.presented += 1;
            let size = frame.image.size(0);
            first = Some(ShownFrame {
                seq: frame.seq,
                width: size.width.0 as u32,
                height: size.height.0 as u32,
            });
            state.drawing = Some(frame.seq);
            state.current = Some(frame);
        }
        let Some(image) = state.current.as_ref().map(|frame| frame.image.clone()) else {
            return StreamDraw::default();
        };
        let previous = state
            .drawn
            .insert(window_id, image.clone())
            .filter(|previous| previous.id != image.id);
        StreamDraw {
            image: Some(image),
            previous,
            first,
        }
    }

    /// The draw that first drew `frame` is complete: it is the frame on display (unless a
    /// later one already is).
    fn frame_shown(&self, frame: ShownFrame) {
        let mut state = self.lock();
        if state.drawing.is_some_and(|drawing| drawing <= frame.seq) {
            state.drawing = None;
        }
        if state.stats.shown.is_none_or(|shown| shown < frame.seq) {
            state.stats.shown = Some(frame.seq);
            (state.stats.width, state.stats.height) = (frame.width, frame.height);
        }
        drop(state);
        self.changed.notify_all();
    }

    /// Window `window_id` no longer shows the stream (or closed): it isn't redrawn for new
    /// frames and the image it drew is returned, to free.
    fn forget_window(&self, window_id: u64) -> Option<Arc<gpui::RenderImage>> {
        let mut state = self.lock();
        state.viewers.remove(&window_id);
        state.drawn.remove(&window_id)
    }

    /// Ends the stream: frames on their way are dropped, its windows draw without it and
    /// free its images.
    fn close(&self) {
        let mut state = self.lock();
        if state.closed {
            return;
        }
        state.closed = true;
        let unshown =
            u64::from(state.pending.take().is_some()) + u64::from(state.ready.take().is_some());
        state.stats.dropped += unshown;
        state.current = None;
        let release: Vec<_> = state.drawn.drain().collect();
        let windows = release
            .iter()
            .map(|(window_id, _image)| *window_id)
            .chain(state.viewers.drain())
            .collect::<HashSet<_>>()
            .into_iter()
            .collect();
        drop(state);
        self.changed.notify_all();
        self.redraw(Some(windows), release);
    }

    fn stats(&self) -> StreamStats {
        self.lock().stats.clone()
    }

    /// Waits until frame `seq` or a later one is on display (`shown`).
    fn await_shown(&self, seq: u64, timeout: Duration) -> Result<(), String> {
        let deadline = Instant::now() + timeout;
        let mut state = self.lock();
        loop {
            if state.stats.shown.is_some_and(|shown| shown >= seq) {
                return Ok(());
            }
            if state.closed {
                return Err("closed".to_string());
            }
            if seq > state.next_seq {
                return Err("unknown_frame".to_string());
            }
            // The frame failed and nothing newer is on its way: none waiting, decoding,
            // ready or in a window's draw.
            if let Some((failed, reason)) = &state.failure {
                if *failed >= seq
                    && state.pending.is_none()
                    && state.decoding.is_none()
                    && state.ready.is_none()
                    && state.drawing.is_none_or(|drawing| drawing < seq)
                {
                    return Err(reason.clone());
                }
            }
            let now = Instant::now();
            if now >= deadline {
                return Err("timeout".to_string());
            }
            state = self
                .changed
                .wait_timeout(state, deadline - now)
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .0;
        }
    }

    /// Decodes the latest pushed frame, over and over, until the stream closes.
    fn run_decoder(self: Arc<Self>) {
        while let Some(frame) = self.take_pending(true) {
            let result = frame
                .bytes
                .with(|data| to_bgra(&frame.layout, data))
                .map(|(width, height, pixels)| render_image(width, height, pixels));
            drop(frame.bytes);
            self.finish_decode(frame.seq, result);
        }
    }
}

fn render_image(width: u32, height: u32, bgra: Vec<u8>) -> Arc<gpui::RenderImage> {
    let image = image::RgbaImage::from_raw(width, height, bgra)
        .unwrap_or_else(|| image::RgbaImage::new(1, 1));
    Arc::new(gpui::RenderImage::new(vec![image::Frame::new(image)]))
}

/// The image an `img` showing resource `id` draws in window `window_id`, if a stream by
/// that id has a frame; `Some(None)` for an open stream without one yet. The image the
/// window drew before is freed once this frame is on screen. A stream frame this draw is
/// the first to draw is shown (`GPUI.Stream.await_presented/3`) once GPUI's draw is
/// complete: the window's layout and scene are then those of a frame showing it.
pub(crate) fn frame_for_window(
    runtime: &SharedRuntime,
    id: &str,
    window_id: u64,
    window: &gpui::Window,
    cx: &mut gpui::App,
) -> Option<Option<Arc<gpui::RenderImage>>> {
    let stream = runtime.streams.lock().ok()?.get(id).cloned()?;
    DRAWN.with_borrow_mut(|drawn| {
        drawn
            .entry(window_key(runtime, window_id))
            .or_default()
            .insert(id.to_string())
    });
    let StreamDraw {
        image,
        previous,
        first,
    } = stream.frame_for(window_id);
    if let Some(previous) = previous {
        window.on_next_frame(move |window, _cx| {
            let _ = window.drop_image(previous);
        });
    }
    // A draw (render, layout, prepaint, paint) runs within one update of the app, and
    // what it defers runs when that update ends: after the draw is complete. Whether the
    // frame is presented by then depends on the draw (a frame request presents it in the
    // same update; a window's first draw and draws during input dispatch present later),
    // and the compositor puts it on screen after that.
    if let Some(first) = first {
        cx.defer(move |_cx| stream.frame_shown(first));
    }
    Some(image)
}

thread_local! {
    /// The streams each window (`window_key`) drew in its draw so far, on GPUI's thread.
    static DRAWN: RefCell<HashMap<(usize, u64), HashSet<String>>> = RefCell::default();
}

fn window_key(runtime: &SharedRuntime, window_id: u64) -> (usize, u64) {
    (Arc::as_ptr(runtime) as usize, window_id)
}

fn runtime_streams(runtime: &SharedRuntime) -> Vec<(String, Arc<Stream>)> {
    runtime
        .streams
        .lock()
        .map(|streams| {
            streams
                .iter()
                .map(|(id, stream)| (id.clone(), stream.clone()))
                .collect()
        })
        .unwrap_or_default()
}

/// Called as window `window_id` starts a draw (its content root renders first): frees
/// the images of the streams its last draw, the one on screen, no longer showed.
pub(crate) fn window_draw_started(
    runtime: &SharedRuntime,
    window_id: u64,
    window: &mut gpui::Window,
) {
    let shown = DRAWN
        .with_borrow_mut(|drawn| drawn.remove(&window_key(runtime, window_id)))
        .unwrap_or_default();
    for (id, stream) in runtime_streams(runtime) {
        if !shown.contains(&id) {
            if let Some(image) = stream.forget_window(window_id) {
                let _ = window.drop_image(image);
            }
        }
    }
}

/// Window `window_id` closed: its streams forget it (its texture atlas went with it).
pub(crate) fn window_closed(runtime: &SharedRuntime, window_id: u64) {
    DRAWN.with_borrow_mut(|drawn| drawn.remove(&window_key(runtime, window_id)));
    for (_id, stream) in runtime_streams(runtime) {
        stream.forget_window(window_id);
    }
}

/// Closes every stream of a runtime that stopped.
pub(crate) fn close_all(runtime: &SharedRuntime) {
    let streams: Vec<_> = match runtime.streams.lock() {
        Ok(mut streams) => streams.drain().map(|(_id, stream)| stream).collect(),
        Err(_poisoned) => return,
    };
    for stream in streams {
        stream.close();
    }
}

/// A stream handle (`GPUI.Stream`): the stream lives until it is closed or its last
/// handle is garbage collected (the display keeps one while the stream's owner lives).
pub(crate) struct StreamResource {
    runtime: SharedRuntime,
    id: String,
    stream: Arc<Stream>,
}

#[rustler::resource_impl]
impl rustler::Resource for StreamResource {}

impl StreamResource {
    fn close(&self) {
        if let Ok(mut streams) = self.runtime.streams.lock() {
            if streams
                .get(&self.id)
                .is_some_and(|stream| Arc::ptr_eq(stream, &self.stream))
            {
                streams.remove(&self.id);
            }
        }
        self.stream.close();
    }
}

impl Drop for StreamResource {
    fn drop(&mut self) {
        self.close();
    }
}

pub(crate) fn stream_open_impl<'a>(
    env: Env<'a>,
    runtime: ResourceArc<RuntimeResource>,
    stream_id: String,
) -> NifResult<Term<'a>> {
    use std::sync::atomic::Ordering;

    if runtime.stopped.load(Ordering::Acquire) {
        return Ok((atoms::error(), "gpui_runtime_stopped").encode(env));
    }
    let stream = Arc::new(Stream::new(runtime.id, runtime.command_tx.clone()));
    let decoder = stream.clone();
    if let Err(error) = std::thread::Builder::new()
        .name(format!("gpui-stream-{stream_id}"))
        .spawn(move || decoder.run_decoder())
    {
        return Ok((atoms::error(), error.to_string()).encode(env));
    }
    let replaced = runtime
        .state
        .streams
        .lock()
        .map_err(|_| rustler::Error::Term(Box::new("runtime_lock_failed")))?
        .insert(stream_id.clone(), stream.clone());
    if let Some(replaced) = replaced {
        replaced.close();
    }
    // Windows already showing the id (as a missing resource) show the stream instead.
    stream.redraw(None, Vec::new());
    let resource = ResourceArc::new(StreamResource {
        runtime: runtime.state.clone(),
        id: stream_id,
        stream,
    });
    Ok((atoms::ok(), resource).encode(env))
}

pub(crate) fn stream_push_impl<'a>(
    env: Env<'a>,
    stream: ResourceArc<StreamResource>,
    data: Term<'a>,
    format: String,
    width: u32,
    height: u32,
    stride: u32,
) -> NifResult<Term<'a>> {
    let format = FrameFormat::parse(&format).ok_or(rustler::Error::BadArg)?;
    let layout = FrameLayout {
        format,
        width,
        height,
        stride,
    };
    let binary = Binary::from_term(data)?;
    if let Err(reason) = layout.validate(binary.as_slice()) {
        return Ok((atoms::error(), reason).encode(env));
    }
    let owned = OwnedEnv::new();
    let term = owned.save(data);
    let bytes = FrameBytes::Term { env: owned, term };
    match stream.stream.push(layout, bytes) {
        Ok(seq) => Ok((atoms::ok(), seq).encode(env)),
        Err(reason) => Ok((atoms::error(), reason).encode(env)),
    }
}

pub(crate) fn stream_close_impl<'a>(
    env: Env<'a>,
    stream: ResourceArc<StreamResource>,
) -> NifResult<Term<'a>> {
    stream.close();
    Ok((atoms::ok(), atoms::ok()).encode(env))
}

pub(crate) fn stream_stats_impl<'a>(
    env: Env<'a>,
    stream: ResourceArc<StreamResource>,
) -> NifResult<Term<'a>> {
    Ok((atoms::ok(), stream.stream.stats()).encode(env))
}

pub(crate) fn stream_await_impl<'a>(
    env: Env<'a>,
    stream: ResourceArc<StreamResource>,
    seq: u64,
    timeout_ms: u64,
) -> NifResult<Term<'a>> {
    match stream
        .stream
        .await_shown(seq, Duration::from_millis(timeout_ms))
    {
        Ok(()) => Ok((atoms::ok(), seq).encode(env)),
        Err(reason) => Ok((atoms::error(), reason).encode(env)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn layout(format: FrameFormat, width: u32, height: u32) -> FrameLayout {
        FrameLayout {
            format,
            width,
            height,
            stride: 0,
        }
    }

    fn stream() -> (Stream, mpsc::UnboundedReceiver<WindowCommand>) {
        let (commands, receiver) = mpsc::unbounded();
        (Stream::new(7, commands), receiver)
    }

    fn push(stream: &Stream, value: u8) -> u64 {
        let layout = layout(FrameFormat::Bgra, 1, 1);
        stream
            .push(layout, FrameBytes::Owned(vec![value, value, value, 255]))
            .unwrap()
    }

    /// Decodes the pending frame as the decoder thread does.
    fn decode(stream: &Stream) -> u64 {
        let frame = stream.take_pending(false).expect("a pending frame");
        let result = frame
            .bytes
            .with(|data| to_bgra(&frame.layout, data))
            .map(|(width, height, pixels)| render_image(width, height, pixels));
        stream.finish_decode(frame.seq, result);
        frame.seq
    }

    fn pixel(image: &gpui::RenderImage) -> [u8; 4] {
        image.as_bytes(0).unwrap()[..4].try_into().unwrap()
    }

    /// Window `window_id` draws the stream in a frame that completes: the image it draws
    /// and the one it drew before.
    fn draw(
        stream: &Stream,
        window_id: u64,
    ) -> (
        Option<Arc<gpui::RenderImage>>,
        Option<Arc<gpui::RenderImage>>,
    ) {
        let draw = stream.frame_for(window_id);
        if let Some(first) = draw.first {
            stream.frame_shown(first);
        }
        (draw.image, draw.previous)
    }

    fn redraws(receiver: &mut mpsc::UnboundedReceiver<WindowCommand>) -> Vec<Redraw> {
        std::iter::from_fn(|| receiver.try_recv().ok())
            .filter_map(|command| match command {
                WindowCommand::StreamRedraw(redraw) => Some(redraw),
                _other => None,
            })
            .collect()
    }

    #[test]
    fn a_display_slower_than_the_pushes_draws_the_latest_frame_and_drops_the_rest() {
        let (stream, mut commands) = stream();

        // Nothing decodes while three frames arrive: only the last is kept.
        assert_eq!(
            [push(&stream, 1), push(&stream, 2), push(&stream, 3)],
            [1, 2, 3]
        );
        assert_eq!(decode(&stream), 3);
        assert!(stream.take_pending(false).is_none());

        // Nothing draws while two more decode: only the last is kept.
        push(&stream, 4);
        decode(&stream);
        push(&stream, 5);
        decode(&stream);

        let (image, previous) = draw(&stream, 1);
        assert_eq!(pixel(&image.unwrap()), [5, 5, 5, 255]);
        assert!(previous.is_none());
        let stats = stream.stats();
        assert_eq!(
            (
                stats.pushed,
                stats.decoded,
                stats.presented,
                stats.dropped,
                stats.failed
            ),
            (5, 3, 1, 4, 0)
        );
        assert_eq!((stats.shown, stats.width, stats.height), (Some(5), 1, 1));
        // No window drew the stream before frame 5 was ready: nothing to redraw.
        assert!(redraws(&mut commands).is_empty());
    }

    #[test]
    fn a_window_drawing_the_stream_is_redrawn_for_the_next_frame_and_frees_the_last() {
        let (stream, mut commands) = stream();
        push(&stream, 1);
        decode(&stream);
        let (first, _previous) = draw(&stream, 9);

        push(&stream, 2);
        decode(&stream);
        let [redraw] = redraws(&mut commands).try_into().ok().unwrap();
        assert_eq!((redraw.runtime_id, redraw.windows), (7, Some(vec![9])));

        // Drawing it again without a new frame frees nothing; with one, the frame before.
        let (second, previous) = draw(&stream, 9);
        assert_eq!(previous.unwrap().id, first.unwrap().id);
        assert_eq!(pixel(second.as_ref().unwrap()), [2, 2, 2, 255]);
        assert!(draw(&stream, 9).1.is_none());

        // The frames arrive in order: a frame is only shown after the ones before it.
        push(&stream, 3);
        decode(&stream);
        draw(&stream, 9);
        assert_eq!(stream.stats().shown, Some(3));
        assert!(stream.await_shown(2, Duration::ZERO).is_ok());
        assert_eq!(
            stream.await_shown(4, Duration::ZERO),
            Err("unknown_frame".into())
        );
    }

    #[test]
    fn a_frame_is_shown_once_the_window_draw_that_draws_it_is_complete() {
        let (stream, _commands) = stream();
        push(&stream, 1);
        decode(&stream);

        // A window took frame 1 for a draw that isn't complete yet: its layout and pixels
        // are still those of the draw before.
        let first = stream.frame_for(4).first.unwrap();
        assert_eq!(stream.stats().presented, 1);
        assert_eq!(stream.stats().shown, None);
        assert_eq!(stream.await_shown(1, Duration::ZERO), Err("timeout".into()));

        // That frame completed.
        stream.frame_shown(first);
        assert!(stream.await_shown(1, Duration::ZERO).is_ok());
        assert_eq!(stream.stats().shown, Some(1));

        // A window completing a frame that drew an older one doesn't take it back.
        push(&stream, 2);
        decode(&stream);
        let later = stream.frame_for(4).first.unwrap();
        stream.frame_shown(later);
        stream.frame_shown(first);
        assert_eq!(stream.stats().shown, Some(2));
    }

    #[test]
    fn a_frame_in_a_draw_is_waited_for_though_a_later_one_failed() {
        let (stream, _commands) = stream();
        push(&stream, 1);
        decode(&stream);

        // A window takes frame 1 for a draw; before the draw is complete, frame 2 fails
        // to decode.
        let first = stream.frame_for(4).first.unwrap();
        let jpeg = layout(FrameFormat::Jpeg, 0, 0);
        let failed = stream
            .push(jpeg, FrameBytes::Owned(vec![0xFF, 0xD8, 0xFF, 0]))
            .unwrap();
        decode(&stream);

        // Frame 1 is still on its way to the display: waiting for it isn't answered with
        // frame 2's failure.
        assert_eq!(stream.await_shown(1, Duration::ZERO), Err("timeout".into()));
        stream.frame_shown(first);
        assert!(stream.await_shown(1, Duration::ZERO).is_ok());

        // Waiting for frame 2 is, now that nothing else is on its way.
        assert_eq!(
            stream.await_shown(failed, Duration::ZERO),
            Err("invalid_jpeg".into())
        );
    }

    #[test]
    fn closing_drops_frames_on_their_way_and_frees_what_windows_drew() {
        let (stream, mut commands) = stream();
        push(&stream, 1);
        decode(&stream);
        let (image, _previous) = draw(&stream, 3);
        push(&stream, 2);
        redraws(&mut commands);

        stream.close();
        let [redraw] = redraws(&mut commands).try_into().ok().unwrap();
        assert_eq!(redraw.windows, Some(vec![3]));
        assert_eq!(redraw.release.len(), 1);
        assert_eq!(redraw.release[0].1.id, image.unwrap().id);
        assert_eq!(stream.stats().dropped, 1);
        assert!(matches!(draw(&stream, 3), (None, None)));
        assert!(stream.take_pending(true).is_none());
        let layout = layout(FrameFormat::Bgra, 1, 1);
        assert!(stream.push(layout, FrameBytes::Owned(vec![0; 4])).is_err());
        assert_eq!(stream.await_shown(2, Duration::ZERO), Err("closed".into()));
    }

    #[test]
    fn a_window_that_stops_showing_the_stream_is_let_go_of() {
        let (stream, mut commands) = stream();
        push(&stream, 1);
        decode(&stream);
        let (first, _previous) = draw(&stream, 1);
        draw(&stream, 2);

        // Window 1 closed (or drew without the stream): its image is handed back to free
        // and it isn't redrawn; closing the stream releases only window 2's.
        assert_eq!(stream.forget_window(1).unwrap().id, first.unwrap().id);
        assert!(stream.forget_window(1).is_none());
        push(&stream, 2);
        decode(&stream);
        let [redraw] = redraws(&mut commands).try_into().ok().unwrap();
        assert_eq!(redraw.windows, Some(vec![2]));

        stream.close();
        let [redraw] = redraws(&mut commands).try_into().ok().unwrap();
        let released: Vec<u64> = redraw.release.iter().map(|(id, _image)| *id).collect();
        assert_eq!(released, [2]);
    }

    #[test]
    fn a_runtime_dropped_without_stopping_closes_its_streams() {
        let (commands, _receiver) = mpsc::unbounded();
        let runtime = RuntimeResource {
            state: Arc::new(crate::runtime::RuntimeState::new()),
            id: 3,
            command_tx: commands.clone(),
            stopped: std::sync::atomic::AtomicBool::new(false),
        };
        let stream = Arc::new(Stream::new(3, commands));
        runtime
            .state
            .streams
            .lock()
            .unwrap()
            .insert("camera".to_string(), stream.clone());

        drop(runtime);

        let layout = layout(FrameFormat::Bgra, 1, 1);
        assert_eq!(
            stream
                .push(layout, FrameBytes::Owned(vec![0; 4]))
                .unwrap_err(),
            "closed"
        );
        assert!(stream.take_pending(true).is_none());
    }

    #[test]
    fn a_frame_that_fails_to_decode_is_reported_to_whoever_waits_for_it() {
        let (stream, _commands) = stream();
        let layout = layout(FrameFormat::Jpeg, 0, 0);
        let seq = stream
            .push(layout, FrameBytes::Owned(vec![0xFF, 0xD8, 0xFF, 0]))
            .unwrap();
        decode(&stream);

        assert_eq!(
            stream.await_shown(seq, Duration::ZERO),
            Err("invalid_jpeg".into())
        );
        let stats = stream.stats();
        assert_eq!(
            (stats.failed, stats.last_error.as_deref()),
            (1, Some("invalid_jpeg"))
        );
    }

    #[test]
    fn raw_frames_convert_to_bgra_with_padded_rows() {
        // 2x2 RGBA with rows padded to 12 bytes.
        let mut data = [0u8; 24];
        data[..8].copy_from_slice(&[255, 0, 0, 255, 0, 255, 0, 255]);
        data[12..20].copy_from_slice(&[0, 0, 255, 255, 10, 20, 30, 40]);
        let padded = FrameLayout {
            stride: 12,
            ..layout(FrameFormat::Rgba, 2, 2)
        };
        let (_w, _h, bgra) = to_bgra(&padded, &data[..20]).unwrap();
        assert_eq!(
            bgra,
            [0, 0, 255, 255, 0, 255, 0, 255, 255, 0, 0, 255, 30, 20, 10, 40]
        );

        assert_eq!(
            to_bgra(&padded, &data[..19]).unwrap_err(),
            "frame_data_too_short"
        );
        assert_eq!(
            to_bgra(&layout(FrameFormat::Nv12, 3, 2), &[0; 9]).unwrap_err(),
            "odd_frame_size"
        );
    }

    /// Red, green, blue and white in BT.601 limited-range Y, U, V.
    const YUV: [[u8; 3]; 4] = [
        [81, 90, 240],
        [145, 54, 34],
        [41, 240, 110],
        [235, 128, 128],
    ];
    const BGRA: [[u8; 4]; 4] = [
        [0, 0, 255, 255],
        [0, 255, 0, 255],
        [255, 0, 0, 255],
        [255; 4],
    ];

    fn assert_close(actual: &[u8], expected: [u8; 4]) {
        assert!(
            actual.iter().zip(expected).all(|(a, e)| a.abs_diff(e) <= 3),
            "{actual:?} is not {expected:?}"
        );
    }

    #[test]
    fn nv12_frames_convert_to_their_colours() {
        // 4x2: one colour per 2x2 block, chroma shared by the block.
        let mut data = Vec::new();
        for _row in 0..2 {
            for [y, _u, _v] in [YUV[0], YUV[0], YUV[1], YUV[1]] {
                data.push(y);
            }
        }
        data.extend([YUV[0][1], YUV[0][2], YUV[1][1], YUV[1][2]]);
        let (_w, _h, bgra) = to_bgra(&layout(FrameFormat::Nv12, 4, 2), &data).unwrap();
        for (pixel, colour) in bgra.chunks(4).zip([0, 0, 1, 1, 0, 0, 1, 1]) {
            assert_close(pixel, BGRA[colour]);
        }
    }

    #[test]
    fn yuy2_frames_convert_to_their_colours() {
        // 8x2: two pixels of each colour a row.
        let row = YUV.iter().flat_map(|&[y, u, v]| [y, u, y, v]);
        let data: Vec<u8> = row.clone().chain(row).collect();
        let (_w, _h, bgra) = to_bgra(&layout(FrameFormat::Yuy2, 8, 2), &data).unwrap();
        for (pixel, colour) in bgra.chunks(4).zip([0, 0, 1, 1, 2, 2, 3, 3].repeat(2)) {
            assert_close(pixel, BGRA[colour]);
        }
    }

    #[test]
    fn jpeg_frames_decode_to_their_colours_and_size() {
        // 32x16: red on the left, blue on the right.
        let image = image::RgbImage::from_fn(32, 16, |x, _y| {
            image::Rgb(if x < 16 { [255, 0, 0] } else { [0, 0, 255] })
        });
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 95)
            .encode_image(&image)
            .unwrap();

        let (width, height, bgra) = to_bgra(&layout(FrameFormat::Jpeg, 0, 0), &jpeg).unwrap();
        assert_eq!((width, height, bgra.len()), (32, 16, 32 * 16 * 4));
        let at = |x: usize, y: usize| &bgra[(y * 32 + x) * 4..][..4];
        assert_close(at(4, 8), BGRA[0]);
        assert_close(at(27, 8), BGRA[2]);
        assert_eq!(
            to_bgra(&layout(FrameFormat::Jpeg, 0, 0), b"not a jpeg").unwrap_err(),
            "invalid_jpeg"
        );
    }
}
