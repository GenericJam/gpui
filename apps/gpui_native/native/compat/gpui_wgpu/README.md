# gpui_wgpu (patched copy)

Zed's `crates/gpui_wgpu` at revision
[`1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a`](https://github.com/zed-industries/zed/tree/1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a/crates/gpui_wgpu),
the revision `Cargo.lock` pins for every Zed crate. The workspace and `gpui_nif`
manifests substitute it for the git crate with
`[patch."https://github.com/zed-industries/zed"]`. Apache-2.0, as upstream.

It exists so `Window::render_to_image` (GPUI.Inspector screenshots) works on Linux:
upstream implements it for Metal and DirectX only. Drop this copy, and its patch
entries, once upstream has an equivalent.

Changes from upstream:

- `Cargo.toml`: workspace inheritance replaced by the values Zed's workspace gave
  (`edition`, `publish`, its `[workspace.lints]`, dependency versions and features;
  Zed crates as `git = "https://github.com/zed-industries/zed"`, the source ID the
  rest of the build uses). New `test-support` feature (`gpui/test-support` and an
  optional `image` dependency).
- `src/wgpu_renderer.rs`: `WgpuRenderer::render_to_image` (feature `test-support`)
  renders a scene into an offscreen texture of the surface's size and format with the
  same pipelines, copies it into a buffer (rows padded to 256 bytes), maps it and
  returns RGBA (`read_texture_rgba`, `unpad_rows_to_rgba`). `draw` writes its frame
  uniforms through the new `write_frame_globals`, shared with `render_to_image`. A
  unit test covers the row unpadding and BGRA conversion.
- `LICENSE-APACHE`: a copy of Zed's root `LICENSE-APACHE` in place of upstream's symlink to it.
