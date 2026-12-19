# Resources and display actions

File pickers, clipboards, and external paths belong to the machine running the
`GPUI.Display`. This matters for remote applications: a user's display machine
may not share a filesystem or clipboard with the BEAM host.

GPUI transfers bounded facts rather than product policy. The framework does not
infer MIME types, open dropped paths, upload attachments, traverse directories,
or decide whether application code should trust a selected resource.

## Display-machine ownership

Treat every external path as meaningful only on the display machine. Application
code remains responsible for:

- file type and size validation;
- reading files and handling permissions;
- upload and attachment lifecycle;
- MIME and application-format interpretation;
- project-relative path conversion;
- command execution and security policy.

When an application needs portable bytes rather than a display-local path, use
the bounded file-picker action described below. It reads on the display machine
and emits bytes through the normal event path.

## Read a selected file

`phx-file-read` on `button/1` opens the platform picker on the display machine,
reads one selected file, and emits bytes rather than a path:

```elixir
<UI.button
  id="source-image"
  label="Choose image"
  file_prompt="Choose an image"
  file_max_bytes={25 * 1_024 * 1_024}
  phx-file-read="image-selected"
/>
```

`file_max_bytes` defaults to 10 MiB and is bounded to `1..25 MiB`. The event
value is one of:

```elixir
%{
  operation_id: 42,
  status: :selected,
  name: "photo.png",
  size: 12_345,
  data: encoded_bytes
}

%{operation_id: 42, status: :cancelled}
%{operation_id: 42, status: :error, reason: "permission denied"}
```

The stable operation ID distinguishes separate picker requests. `name` is the
selected display-side basename, not an application-authoritative identity.
Validate the bytes and format before using them.

If the button also declares clipboard and ordinary click events, clipboard
operations run first, then the file read, then `phx-click`.

## Read and write clipboard text

An explicit clipboard-read action retrieves bounded text from the display
machine:

```elixir
<UI.button
  id="paste"
  label="Paste"
  phx-clipboard-read="clipboard-read"
/>
```

The handler receives a canonical public payload:

```elixir
def handle_event(
      "clipboard-read",
      %{value: %GPUI.Transfer.Payload{text: text, external_paths: []}},
      assigns
    ) do
  {:noreply, %{assigns | pasted_text: text}}
end
```

Clipboard text is valid UTF-8 and bounded to 1 MiB. A non-text, empty, or
oversized clipboard produces `text: nil`; arbitrary MIME bytes are not exposed.
When `phx-click` is also present, the clipboard event is emitted first.

Write bounded text by pairing `clipboard_text` with
`phx-clipboard-write`:

```elixir
<UI.button
  id="copy-css"
  label="Copy CSS"
  clipboard_text={assigns.css}
  phx-clipboard-write="css-copied"
/>
```

The named event acknowledges that the platform write was requested. It does not
turn clipboard contents into application-owned state or promise that another
process has consumed them.

Native editable text keeps its immediate platform copy, paste, selection, and
IME behavior. Use explicit clipboard payload events only when application policy
needs to inspect text before accepting it.

## External path drops

`GPUI.UI.drop_target/1` receives external-path drag sessions without reading the
files:

```elixir
<UI.drop_target
  id="attachments"
  phx-drag-enter="attachments-entered"
  phx-drag-move="attachments-moved"
  phx-drag-leave="attachments-left"
  phx-drop="attachments-dropped"
  class="p-6 border rounded-lg"
>
  <text>Drop files here</text>
</UI.drop_target>
```

Handlers receive a normalized `GPUI.Transfer.Event`:

```elixir
def handle_event(
      "attachments-dropped",
      %{value: %GPUI.Transfer.Event{} = transfer},
      assigns
    ) do
  paths = transfer.payload.external_paths
  {:noreply, %{assigns | pending_display_paths: paths}}
end
```

A transfer event contains:

```elixir
%GPUI.Transfer.Event{
  session_id: 42,
  target_id: "attachments",
  position: {320.0, 180.0},
  coordinate_space: :template_points,
  payload: %GPUI.Transfer.Payload{
    text: nil,
    external_paths: ["/display/tmp/document.pdf"]
  }
}
```

`:drag_enter` and `:drop` include the bounded payload. `:drag_move` carries the
latest position without repeating paths and may be display-side coalesced.
`:drag_leave` terminates the session. The renderer-owned monotonic session ID
prevents stale movement or leave events from being associated with a later
drag.

Payload bounds are:

| Value | Bound |
| --- | ---: |
| Text | 1 MiB |
| Unique external paths | 64 |
| One UTF-8 path | 4 KiB |
| All unique paths | 256 KiB |
| Stable target ID | 128 bytes |

Duplicate paths are removed in first-seen order. Invalid or unrepresentable
UTF-8 paths are rejected rather than converted lossily.

## Dragging items within a window

Ordinary `div` containers can act as drag sources and drop targets for
application items such as list rows, cards, or page thumbnails. The native
display owns the pointer session and a small preview that follows the pointer;
the application decides what a drop means.

```elixir
<div
  id={"page-#{page.id}"}
  drag_id={page.id}
  drag_label={drag_label(assigns, page)}
  drag_image={thumbnail_resource_id(page)}
  phx-click="page_clicked"
  phx-item-drag-start="page_drag_started"
  phx-item-drag-end="page_drag_ended"
  phx-item-drag-over="page_drag_over"
  phx-item-drop="page_dropped"
>
  ...
</div>
```

- `drag_id` makes the container draggable once the pointer moves a few pixels;
  a press without movement remains a click. The preview follows just below and
  right of the pointer: `drag_label` is its text (default: the drag ID) and
  `drag_image`, a raster resource id, shows that image (scaled to fit about
  96 × 124 points) above it.
- `phx-item-drag-start` and `phx-item-drag-end` are emitted on the source with
  `value: [drag_id]`. The end event follows every drag, whether or not a target
  accepted the drop, so applications can clear transient state.
- A drop target needs a stable `id`. `phx-item-drag-over` is emitted when the
  hovered target or half changes, and `phx-item-drop` when the pointer is
  released over the target, both with `value: [drag_id, target_id, side]`.
  `side` is `"before"` or `"after"`: the left/right half by default, or the
  top/bottom half with `drop_axis="vertical"`.

Drags never leave their window. Test drop policy with
`GPUI.Test.item_drag(runtime, :item_drop, "page_dropped", ["page-2", "page-5", "before"])`.

## Remote behavior

File reads, clipboard operations, and drops occur where the display runs. Remote
paths are never rewritten as BEAM-host paths. Bounded bytes and canonical event
values travel through the ordinary remote protocol.

Remote clipboard and external-path support use additive capabilities. A peer
that did not advertise the relevant capability cannot send the corresponding
event. Capabilities are renegotiated after reconnection before queued transfer
events resume.

Applications should not branch their window or element topology based on where
the display runs. Provide an ordinary controlled fallback when a display cannot
perform an optional platform action.

## Images and raster resources

`GPUI.Image.decode/1` converts common encoded image bytes into a validated
`GPUI.Raster`. Decoding runs on a dirty CPU scheduler; keep file access and
larger workflows in supervised tasks:

```elixir
with {:ok, raster} <- GPUI.Image.decode(encoded_bytes) do
  GPUI.Runtime.put_resource(runtime, "preview", GPUI.Raster.to_payload(raster))
end
```

Render a one-off inline raster with:

```elixir
<img raster={raster} label="Preview" />
```

`label` provides the native accessibility name. For images retained across
multiple view updates, install the raster once and render a reference:

```elixir
<img raster={GPUI.ResourceRef.new("preview", :raster)} label="Preview" />
```

Resource references avoid copying the complete pixel payload through each later
snapshot and work across local and remote displays. A reference with neither an
installed resource nor a streamed frame of its id draws nothing: the `img` keeps
the size its classes give it and shows what is behind it, so a view may render a
picture before the picture or its stream exists. When no stream of the id is open
either, a native display in the same runtime reports the image as a
`%{type: :missing_resource, id: id, window_id: window_id}` event, so a resource that
should be there but isn't shows in `GPUI.Runtime.events(runtime)`; an open stream
without a frame yet reports nothing, and remote displays don't forward the event.

### Panning and zooming a page or image

`UI.pan_zoom` shows one content element (a scanned page, a photo) fitted to its
bounds and lets the user pan it with the wheel, the trackpad or by dragging, and zoom
it around the pointer with a pinch, with Ctrl or Cmd and the wheel, or with a
double-click, which goes from the fitted view to actual size and back. Give it the
content's own size; the view is the app's, so keep what `phx-change` sends:

```elixir
<UI.pan_zoom id="page" label="Scanned page" class="w-full h-full"
  content_width={raster.width} content_height={raster.height} fit="contain" fit_padding={16}
  pan_x={assigns.pan_x} pan_y={assigns.pan_y} scale={assigns.scale}
  phx-change="page_view">
  <img raster={GPUI.ResourceRef.new("page", :raster)} label="Page 1" class="w-full h-full" />
</UI.pan_zoom>
```

```elixir
def handle_event("page_view", %{value: [pan_x, pan_y, scale, zoom]}, assigns),
  do: {:noreply, %{assigns | pan_x: pan_x, pan_y: pan_y, scale: scale, zoom: zoom}}
```

`scale` is relative to the fitted view (`1.0` is fitted, and `min_scale` /
`max_scale` bound it); `zoom` is the size on screen against the content's own (`1.0`
is actual size), for a "150%" label. `fit` chooses the fitted view: `"contain"` (the
whole content), `"scale_down"` (the same, never enlarged), `"width"` (a page read from
its top) or `"none"` (actual size). Setting `pan_x: 0, pan_y: 0, scale: 1` fits it
again, from a toolbar button or a saved view. The fitted view follows the viewport as
the window resizes. With `GPUI.Inspector` an agent zooms it with `pinch`, pans it with
`scroll` and `drag`, and reads its view in the layout (the inspector guide's "Pan and
zoom").

## Live video and camera frames

Frames that change many times a second (a webcam, a video, a live preview) go
through a streamed resource instead of `put_resource/3`: no resource is replaced,
no view renders and no snapshot changes per frame, and the display decodes the
frame off the BEAM schedulers.

```elixir
{:ok, camera} =
  GPUI.Runtime.stream_resource(runtime, "camera", format: :nv12, width: 1280, height: 720)

# For every frame the camera delivers, from any process:
{:ok, _seq} = GPUI.Stream.push(camera, nv12_bytes)
{:ok, _seq} = GPUI.Stream.push(camera, jpeg_bytes, format: :jpeg)
```

```elixir
<img raster={GPUI.ResourceRef.new("camera", :raster)} label="Camera" class="w-[640px] h-[360px]" />
```

Formats are `:jpeg` (the default; the size comes from the file), `:rgba` and
`:bgra` (4 bytes a pixel), `:nv12` and `:yuy2` (BT.601 limited range, even sizes).
Raw formats need `:width` and `:height`, and take `:stride` for padded rows. Options
given when opening are each push's defaults.

Nothing queues. When frames come faster than the windows draw, the windows skip
to the latest frame and the others are dropped; frames show in the order they were
pushed. `GPUI.Stream.stats/1` counts frames pushed, presented, dropped and failed
(a JPEG that doesn't decode), and `GPUI.Stream.await_presented/3` waits until a
window has finished drawing a frame (its layout and screenshots then show it), for
tests and for pacing a producer to the display.

Until its first frame, an `img` shows the installed resource of the same id, if
any (a still or a "connecting" picture), else nothing; so does one rendered before
the stream opens or after it closes. Sized images scale the frame to fit and the UI
scale applies, as for other images; inspector screenshots show the latest frame
drawn.

The stream lives until `GPUI.Stream.close/1`, until its owner exits (the process
that opened it, or `owner: pid`) or until the runtime stops; the windows then draw
without it. Opening an id that is streaming replaces the old stream. Displays
without streams, such as `GPUI.Test.Display` and remote displays, return
`{:error, :unsupported}`.

## Deterministic testing

Renderer-independent helpers exercise application policy without opening native
pickers or touching the host clipboard:

```elixir
file_select(runtime, "image-selected", "fixture.png", encoded_png)
file_cancel(runtime, "image-selected")
```

Construct typed transfer values directly when testing drop policy:

```elixir
payload = GPUI.Transfer.Payload.new(external_paths: ["/display/tmp/report.csv"])

transfer = %GPUI.Transfer.Event{
  session_id: 17,
  target_id: "attachments",
  position: {20.0, 30.0},
  coordinate_space: :template_points,
  payload: payload
}
```

Use renderer-independent tests for bounds, normalization, routing, and
application decisions. Use desktop E2E for real clipboard, picker, and external
drop behavior. Deterministic native tests may cover target layout and routing,
but they do not establish operating-system transfer facts.

See [Transfer payload internals](transfers.html) for the pinned native capability
analysis, renderer session mechanics, remote capability enforcement, and
intentionally deferred formats.
