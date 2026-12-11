# isonim-render-serve

WebSocket bridge for the IsoNim *render-stream* protocol. Hosts a
`FrameSource` and streams `F` / `M` / `I` packets to a browser-side
`<canvas>` client.

## What this library does

- Hand-rolled RFC 6455 WebSocket framing
  (`src/isonim_render_serve/ws_frame.nim`).
- Self-contained packet codec
  (`src/isonim_render_serve/packet.nim`) implementing the exact
  wire format locked at RS-M0:
  - `F` (Frame) = `'F' | u8 flags | u32 LE width | u32 LE height |
    u32 LE length | payload`. Full-frame payload is `width*height*4`
    bytes of RGBA8888 row-major; diff payload is
    `u32 count + count × { u32 x, u32 y, u32 w, u32 h, u32 length,
    RGBA bytes }`.
  - `M` (Meta) = `'M' | u32 LE length | UTF-8 JSON`. Types: `hello`,
    `resize`, `screenshot-request`, `screenshot-response`,
    `hot-reload`.
  - `I` (Input) = `'I' | u32 LE length | UTF-8 JSON`. Types: `key`,
    `mouse`, `scroll`, `resize`, `focus`.
- One-process bridge: launch a `FrameSource` (in-process stub or
  child adapter), send an initial `hello` `M`, then push frames as
  `F` packets and route incoming `I` packets to the `InputSink`.
- Reference HTML/JS in `static/` that connects via WebSocket,
  renders received frames via `canvas.putImageData`, and forwards
  DOM events as `I` packets.

## Status (RS-M1)

This repo lands at the RS-M1 milestone of the
`isonim-render-stream.status.org` series in the `codetracer-specs`
repo. The wire protocol is *locked* at RS-M0; RS-M1 ships the
bridge skeleton plus a stub `FrameSource` (animated gradient) that
proves the protocol end-to-end. The first real-back-end adapter
(GPUI) lands at RS-M2; Freya at RS-M4; diff-region encoding at
RS-M3.

The WebSocket framing is vendored from `isonim-tui-serve` per the
RS-M0 decision ("vendor first; promote to a shared core library
iff a third consumer appears"); the packet codec is brand-new
because the wire shape (F/M/I) differs from the TUI bridge's
D/M/P shape.

## Commands

```sh
just build           # repro build: the server + every suite (release + debug)
just test            # repro test: every suite, release and debug
just test-matrix     # the same release + debug matrix, run directly with nim
just lint            # nim check + nixfmt --check + markdownlint
just format          # nimpretty + nixfmt
```

`just build` and `just test` run the Reprobuild graph in `repro.nim`, which
takes a RunQuota lease for each action. The recipes that still call `nim`
directly (`_matrix` and the `test-*` matrix recipes, `test-unit`,
`test-integration`, `lint-nim`) put the `{{rq}}` prefix from `runquota.just`
in front of each heavy command; it is empty where RunQuota is not installed.
`just test-runquota-bridge` checks that every one of them really takes a
lease.

The tests load the GPUI and Freya renderer shims, which their own
repositories build. Run `just rust-build` in `../isonim-gpui` and in
`../isonim-freya` (each in its own dev shell) first; the Justfile's `_matrix`
recipe explains how the direct recipes then find each shim, and the header
of `repro.nim` how the graph does.

## Project structure

```text
src/
  isonim_render_serve.nim                # public top-level (CLI + facade)
  isonim_render_serve/ws_frame.nim       # RFC 6455 frame codec (vendored)
  isonim_render_serve/packet.nim         # F/M/I packet codec
  isonim_render_serve/stub_frame_source.nim  # animated gradient source
  isonim_render_serve/bridge.nim         # WS server + hello/F/M/I loop
  isonim_render_serve/event_dispatch.nim # InputEvent + I JSON decode
tests/
  test_packet_codec_roundtrip.nim        # F/M/I codec round-trip
  test_ws_frame_codec.nim                # RFC 6455 codec round-trip
  ws_test_client.nim                     # shared WS client for the bridge tests
  test_ws_test_client_keeps_early_bytes.nim  # frames sent with the 101 survive
  test_bridge_hello_first.nim            # first M is hello
  test_bridge_stub_frame_source.nim      # stub gradient delivers frames
  test_bridge_input_roundtrip.nim        # client I -> server InputSink
  test_protocol_violation_close.nim      # WS code 1002 on violation
  test_serve_binds_loopback_by_default.nim   # loopback default, refusal,
                                             # authCheck, allowed origins,
                                             # CLI
  test_bridge_refuses_foreign_origin.nim # an upgrade from a page the
                                         # bridge was not started for: 403
  test_webp_ffi_absent_library.nim       # no libwebp: starts, falls back
  test_webp_ffi_absent_library.nims      # its config: libwebp path absent
static/
  index.html                             # canvas client + input forwarding
.github/workflows/ci.yml                 # lint + test
flake.nix                                # nix devShell
Justfile                                 # build/test/lint/format
isonim_render_serve.nimble               # single-source-of-truth version
```

## Specs

The authoritative spec for this library is the RS-M0 / RS-M1
entries in
`isonim-specs/isonim-render-stream.status.org` in the
`codetracer-specs` repo, specifically the § *Architecture sketch —
render streaming* section (byte-exact wire protocol, `FrameSource`
/ `InputSink` concept signatures, capability bag schema). Repo-
level conformance is governed by
`metacraft-specs/policies/repo-requirements.md`.

## Running locally

```sh
# 1. Build the bridge.
nim c -d:release -o:isonim-render-serve src/isonim_render_serve.nim

# 2. Start the bridge with the stub gradient frame source.
./isonim-render-serve --port 8765 --static static

# 3. Open http://127.0.0.1:8765/ in a browser.
```

The bridge listens on loopback (`127.0.0.1`) by default. `--address <ip>`
names another interface, but listening on a non-loopback address requires
an authentication check, which only a program embedding the bridge can
configure: `BridgeConfig.authCheck`, a `proc (req: Request): bool` called
for every HTTP request, the WebSocket upgrade included, before anything
else handles it (`false` answers `403 Forbidden`, and no `hello` or frames
are sent). The library ships no check of its own. The CLI therefore
refuses any non-loopback `--address` and exits non-zero. `--port 0` asks
the kernel for an ephemeral port; the "listening on" line reports the
address and port that were actually bound.

A browser names the page that opens a WebSocket in the handshake's
`Origin` header, and the bridge refuses an upgrade from a page it was not
started for with `403 Forbidden`, again with no `hello` and no frames. It
is always started for its own page, the one it serves, at the address and
port it is bound to (`http://127.0.0.1:<port>` and
`http://localhost:<port>` by default). A program that shows the stream on
a page served from anywhere else, an editor that proxies the WebSocket for
instance, names that page's origin in `BridgeConfig.allowedOrigins`, or
with `--allow-origin <origin>` (repeatable) on the CLI, as
`scheme://host[:port]` (`http://localhost:8091`); an entry that is not an
origin stops `listen` and the CLI before anything is bound. A client that
sends no `Origin` is not a browser page, and the check does not apply to
it.
