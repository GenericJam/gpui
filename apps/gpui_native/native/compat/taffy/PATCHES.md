# taffy (patched copy)

[Taffy](https://github.com/DioxusLabs/taffy) 0.13.0 from crates.io, the version the pinned
gpui requires (`taffy = "=0.13.0"`), substituted for the registry crate through
`[patch.crates-io]` in the workspace `Cargo.toml` and `.cargo/config.toml`. MIT, as
upstream. `README.md` is upstream's (the crate's docs include it); these are the patch
notes.

It exists because Taffy 0.13's layout cache made nested column flex containers
exponentially slow: every `flex flex-col` level measured its content twice as often as
the level above it, so 16 levels took 0.6 s to lay out, 18 levels 2.5 s and 21 timed out
(debug build). Taffy 0.14 fixed the cache (DioxusLabs/taffy#1010) and Zed's gpui moved to
Taffy 0.15 (zed-industries/zed#65950); drop this copy, and its patch entries, when the
pinned gpui requires Taffy 0.14 or later.

Changes from upstream (each marked `// GPUI-ELIXIR PATCH:`):

- `src/tree/cache.rs`: the measure cache from DioxusLabs/taffy#1010, with the `AtomicU16`
  use flags of DioxusLabs/taffy#1409 so `Cache::get` keeps `&self`. Upstream kept one
  entry per kind of query (how many sizes are known, min- or max-content space), so queries
  that differed only in the parent size or the known size's value replaced each other: a
  flex column measures each child for its flex basis and again for its automatic minimum
  size, under parent sizes that alternate between unknown and known, and each miss
  measured the whole subtree again. Entries are now replaced by second-chance (clock)
  eviction, an entry is only served for the axis it was computed for, and results that
  carry margin-collapse metadata (which a cache hit cannot restore) are not cached.
  Covered by `gpui_nif`'s `src/layout_cache_tests.rs` (a 16-deep layout measures its
  content about as often as a 4-deep one).
- `Cargo.toml`: crates.io's normalized manifest without examples, dev-dependencies and the
  release profile; `publish = false`.
- `LICENSE`: upstream's, from the `v0.13.0` tag (the crate package doesn't carry it).
