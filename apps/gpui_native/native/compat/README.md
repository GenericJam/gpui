# Patched copies of upstream crates

Each directory but `ztracing` is an upstream crate at the revision `Cargo.lock` pins, with
a few changes. The workspace `Cargo.toml` and `gpui_nif`'s own `Cargo.toml` substitute them for the git
crates with `[patch."https://github.com/zed-industries/zed"]` and
`[patch."https://github.com/longbridge/gpui-component"]`, so every crate that names
`gpui` or `gpui-component` (gpui_platform, gpui_linux, gpui-component itself, our
crates) builds against these copies. `taffy`, a crates.io crate, is substituted the same
way through `[patch.crates-io]`. `cargo tree -i gpui` shows `gpui` coming from
`compat/gpui`, and in `Cargo.lock` the patched packages have no `source` line.

| Directory | Upstream | Why |
| --- | --- | --- |
| `gpui` | Zed `crates/gpui` at `1662f5f3f6497c5f80830ccdca1edfd1fc0c6c6a` | animation clock, a focus handle tracked twice is one Tab stop (`PATCHES.md`) |
| `gpui-component` | gpui-component `crates/ui` at `5c5eb1db04dc1146bdec903a8ac74407bd6c2098` | caret and transitions follow the clock (`README.md`) |
| `gpui_linux` | Zed `crates/gpui_linux` | window capture, headless mode, drawing obscured X11 windows (`README.md`) |
| `gpui_wgpu` | Zed `crates/gpui_wgpu` | window capture on Linux (`README.md`) |
| `taffy` | crates.io `taffy` 0.13.0, the version gpui pins | nested `flex-col` layout no longer exponential (`PATCHES.md`) |
| `ztracing` | stands in for Zed's `crates/ztracing` | a minimal re-export of `tracing` |

Every change in a source file is marked with a `// GPUI-ELIXIR PATCH:` comment (search
for it); each directory's notes list them. The copies hold what the crate needs to
build: `src`, `build.rs` and what it reads, a `Cargo.toml` and the license. No examples,
tests, benches or dev-dependencies (Cargo doesn't resolve a patched crate's
dev-dependencies, and these crates are not workspace members, so `mix ci` neither formats
nor tests them).

## Re-syncing on a version bump

When `Cargo.lock` moves to a new Zed or gpui-component revision:

1. Save the current changes: `diff -ru <old upstream crate> compat/<crate> > crate.patch`
   for each copy (the old upstream crate is in `~/.cargo/git/checkouts/` while the old
   revision is still in the cache).
2. Copy the new revision's crate in: `src` (and `locales` for gpui-component, `resources`
   and `README.md` for gpui, which its docs include), `build.rs`, the license file
   (upstream symlinks it; copy the target).
3. Write `Cargo.toml` again from the new upstream one: replace every `workspace = true`
   with the value the upstream workspace root gives (versions, features, `optional`);
   Zed path crates become `{ git = "https://github.com/zed-industries/zed", package = ... }`
   and gpui-component's become `{ git = "https://github.com/longbridge/gpui-component",
   rev = "<the pinned rev>" }`, the source IDs the rest of the build uses. Copy the
   workspace's `[lints]`, drop examples and dev-dependencies, set `publish = false`.
4. Apply `crate.patch` to the source files (`patch -p1`) and resolve rejects by hand;
   every hunk is a `GPUI-ELIXIR PATCH` site. Then look for new animation timing upstream
   added (`Instant::now`, `timer(`, `request_animation_frame`) and route it through
   `gpui::animation_clock` the same way.
5. Update `Cargo.lock` and check: `cargo metadata --format-version 1` (see below),
   `cargo tree -i gpui --locked`, `mix rust.clippy`, the clock tests
   (`cargo test -p gpui_nif --all-features --lib clock`, the `clock_test.exs` E2E), and
   `mix gpui.test.packages` (the Hex package carries this directory and `Cargo.lock`).
6. If the new gpui requires Taffy 0.14 or later, delete `compat/taffy` and its
   `[patch.crates-io]` entries (`taffy/PATCHES.md`).

Adding or changing a patch entry makes Cargo resolve the patched git source again at its
default branch, which may no longer contain the crate (Zed's `main` dropped gpui). Resolve
offline against the pinned revision, then restore the cache's ref:

```sh
db=~/.cargo/git/db/zed-*/
old=$(git -C $db rev-parse refs/remotes/origin/HEAD)
git -C $db update-ref refs/remotes/origin/HEAD <pinned zed rev>
cargo metadata --format-version 1 --offline > /dev/null
git -C $db update-ref refs/remotes/origin/HEAD $old
```
