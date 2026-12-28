## Reprobuild project file for isonim-render-serve.
##
## **Library-first topological bootstrap for the isonim ecosystem.**
## ``isonim-render-serve`` is the WebSocket bridge for the IsoNim
## *render-stream* protocol: a self-contained F/M/I packet codec
## (``src/isonim_render_serve/packet.nim`` + the ``packet_video`` /
## ``packet_webp`` companions), an RFC 6455 frame codec vendored from
## isonim-tui-serve (``ws_frame.nim``), an element-tree diff/delta layer
## (``diff_region``, ``element_tree_delta``, ``element_tree_attrs``), the
## event-dispatch + story-dispatch overlays, and the async server that
## streams frames to a browser ``<canvas>`` (``bridge.nim`` +
## ``src/isonim_render_serve.nim``).
##
## **Why library-first.** The facade ``src/isonim_render_serve.nim`` is a
## Linux LEAF at the LIBRARY level: it imports ONLY its own
## ``./isonim_render_serve/*`` submodules (packet / ws_frame /
## event_dispatch / diff_region / element_tree_* / story_dispatch /
## launcher_sinks / bridge) plus the ``h264_videotoolbox_encoder``
## adapter — and that encoder's ``isonim_cocoa`` import is
## ``when defined(macosx)``-gated (a Linux stub) — and ``isonim_tui_serve``,
## whose server ``bridge.nim`` uses for its HTTP side. isonim-tui-serve is
## itself a leaf (no workspace siblings), so the library closure reaches
## that one sibling only. The nimble
## file only ``requires "nim >= 2.0.0"``. This makes the ``library
## isonim_render_serve`` edge the bootstrap ANCHOR that isonim's ``src``
## can depend on before the rest of the mutually-recursive isonim
## renderer repos land — exactly the leaf that unblocks the ecosystem.
##
## A Mode 1 / Mode 3 hybrid (per
## ``reprobuild-specs/Three-Mode-Convention-System.md``) modelled on the
## canonical leaf recipes ``nim-libvterm/repro.nim`` and the just-landed
## sibling ``isonim-tui-serve/repro.nim`` (whose bridge-serial pool for
## its async-server test is the closest template here):
##
## * Declares the upstream tool floor via ``uses:`` so any future
##   consumer (isonim's ``src``, the per-backend launchers in
##   isonim-examples) picks up the same toolchain the nimble file's
##   ``requires "nim >= 2.0.0"`` implies.
## * Declares ``library isonim_render_serve`` — the importable umbrella is
##   ``src/isonim_render_serve.nim`` (consumers ``import
##   isonim_render_serve``); the submodules under
##   ``src/isonim_render_serve/`` are importable too.
## * Emits, per LEAF test file under ``tests/``, a BUILD edge
##   (``buildNimUnittest.build``) that compiles ``build/test-bin/<stem>``
##   and an EXECUTE edge (``edge.testBinary.run``) that runs it — the
##   two-edge test template from ``reprobuild-specs/Package-Model.md``
##   §"The test template". BUILD halves collect into ``test-builds``;
##   EXECUTE halves into ``test`` so ``repro build test`` / ``repro
##   test`` materialise the runnable closure (each execute edge
##   transitively depends on its build edge).
##
## **Compile flags.** Each BUILD edge reproduces a point of the
## ``Justfile``'s ``_matrix`` — ``nim c … --mm:orc -d:<profile>
## --threads:on``: ``--mm:orc`` via ``mm:``, ``-d:release`` / ``-d:debug``
## via ``defines:``, ``--threads:on`` via the wrapper's default
## ``threadsOn`` (this repo's async bridge + subprocess codec paths use
## ``asyncdispatch`` / ``osproc``, so ``--threads:on`` is meaningful).
## ``--path:src --path:tests`` is threaded via the edge's ``paths:`` slot
## (``src`` is also carried in ``extraInputs`` so the whole module tree is
## a declared input). The repo SHIPS a ``config.nims`` that nim reads from
## the repo tree at compile time; it lifts ``-d:withCodecWebP`` +
## ``-d:withInProcessWebP`` (so the WebP encoder facade + in-process
## libwebp FFI are compiled in) and adds sibling ``--path:`` switches for
## not-yet-landed renderer repos — the latter are missing-dir path
## switches that nim ignores with a warning, so the LEAF closure still
## compiles cleanly on this host. The ``--styleCheck:usages
## --styleCheck:error`` gate is not a flag of the typed ``nim c`` calls;
## the repo-root ``config.nims`` switches it on for every compile in the
## checkout, so every edge here enforces it exactly as the ``Justfile``'s
## ``nim-flags`` do.
##
## **This graph is what ``just build`` and ``just test`` run** (they are
## ``repro build`` and ``repro test``), so it carries every leg the direct
## recipes ran, and must keep doing so:
##
## * ``just test`` was ``test-orc``: ``_matrix orc release on`` and
##   ``_matrix orc debug on`` over the ``Justfile``'s ``tests`` list.
##   Every suite here has a release build/execute pair (binary
##   ``build/test-bin/<stem>``), and every suite in that list
##   (``justfileMatrixSuites`` below) also has a debug pair
##   (``--mm:orc -d:debug --threads:on``, binary
##   ``build/test-bin/<stem>_debug``, its own nimcache). The suites the
##   graph runs beyond that list keep the release point only, as before.
## * ``just build`` compiled the server (``test-logs/isonim_render_serve``)
##   and every suite in that list at the release point. The server is a
##   ``nim.c`` edge with that same output, collected as ``server``; a bare
##   ``repro build`` builds it along with both profiles of every suite (it
##   leaves out only the ``test`` collection's execute edges).
##
## **Codec provisioning.** The nix dev shell supplies ``libwebp`` on
## ``LD_LIBRARY_PATH`` (flake ``packages``). The in-process libwebp
## binding (``adapters/webp_libwebp_ffi.nim``) loads it at RUN time, on
## first use, so wherever a test's run-edge has that environment the
## WebP codec tests exercise the real encoder. Under ``repro test`` the
## run-edges get it from the ``devEnv:`` below (reprobuild v0.2.25 and
## later); the BUILD edges do not, so their compile-time ``pkg-config``
## probe finds nothing and the binary resolves libwebp by soname through
## the run-edge's loader path (the binding's header, "Which library is
## loaded"). Where libwebp is absent (a reprobuild before v0.2.25;
## Windows, whose ``devEnv:`` arm is empty) every binary still starts,
## the in-process arms ``skip()``, and the encoder facade falls back to
## ffmpeg; ``test_webp_ffi_absent_library`` holds that on every host by
## pointing the binding at a library that does not exist. The shell does
## NOT ship ``ffmpeg``,
## so the subprocess-fallback arms of the WebP tests
## (``test_webp_inprocess_subprocess_parity`` and the ffmpeg-only cases
## in ``test_webp_encoder_lifecycle`` / ``test_webp_inprocess_encoder_*``)
## call ``skip()`` — they are NOT weakened, only skipped when both
## backends can't run; the in-process path still runs to exit 0. Every
## WebP test therefore exits 0 on this host whether or not ffmpeg is
## present. (Adding ``ffmpeg`` to the flake would light up the
## subprocess-parity arms; that's a flake edit, out of scope for this
## recipe.)
##
## **Serialization pool (capacity-1).** Three classes of execute edge are
## routed through a single capacity-1 pool (mirroring isonim-tui-serve's
## ``bridge-serial`` pool) so they run with scheduler headroom:
##
##   1. BRIDGE tests — spawn a real ``asynchttpserver`` on a best-effort
##      ephemeral port and drive it with a hand-rolled WebSocket client
##      (``tests/ws_test_client.nim``); concurrent runs starve the async
##      dispatcher and race the ephemeral-port pick.
##   2. WebP-lifecycle tests — fork ``ffmpeg`` child processes on their
##      non-skipped arms.
##   3. Wall-clock LATENCY-BUDGET tests
##      (``test_element_tree_delta_budget``,
##      ``test_webp_inprocess_encoder_budget``,
##      ``test_freya_render_budget``) — assert a per-call / per-frame time
##      budget that is meaningless under CPU contention; running them
##      alongside 7 other parallel edges inflates the measured median past
##      budget (observed: 12.6 ms clean vs a >16 ms failure under load).
##
## The pool keeps the pooled tests apart from EACH OTHER only. The
## pure-codec / diff / codec-roundtrip / in-process-lifecycle execute
## edges and every BUILD (compile) edge stay unpooled and parallel, and a
## pool cannot hold those back: ``buildNimUnittest.build`` takes no pool,
## and an action belongs to one pool at most. So the pool alone left the
## budget tests measuring while the same ``repro test`` compiled other
## test binaries (observed under ``repro test``: the WebP median at
## 31-54 ms against its 16 ms bound, the Freya frame at 87 ms against
## 50 ms).
##
## **Budget tests run last.** Each budget execute edge therefore also
## depends (``after =``) on every test BUILD edge and on every execute
## edge that is not a budget test (``measuresWallClock`` in
## ``renderServeTestSpecs``); the pool still serialises the budget tests
## among themselves. Within one ``repro test`` nothing else of this graph
## runs while a budget is measured. Two consequences of expressing the
## barrier as dependencies, which is the mechanism the build graph has
## for it: a budget test is reported blocked, not run, when another test
## fails, and selecting one budget test also builds and runs (or replays
## from the action cache) the rest of the suite. Load from OUTSIDE the
## run — other processes on a shared host — is beyond the recipe's
## reach; CI runners do not carry it.
##
## This changes ONLY scheduling — no ``check`` / budget is skipped,
## relaxed, or removed; every pooled test runs in full to exit 0.
##
## ---------------------------------------------------------------------
## SECOND PASS — sibling-dependent tests RE-ENABLED (renderer siblings
## have now landed their ``library`` edges).
## ---------------------------------------------------------------------
##
## The renderer siblings this repo consumes from source now each ship a
## landed ``repro.nim`` ``library`` export: ``isonim`` (``library
## isonim``), ``isonim-gpui`` (``library isonim_gpui``), ``isonim-freya``
## (``library isonim_freya``), ``isonim-cocoa`` (``library
## isonim_cocoa``), plus ``nim-everywhere`` (``library nim_everywhere``).
## They are named in the ``uses:`` block below (SC-11 develop-mode
## from-source consumption), so reprobuild builds each from source and
## folds it into the lock. The ``isonim-android`` renderer declares NO
## ``library`` export (its ``package isonim_android`` block has only
## ``uses: isonim``), and the ``task_app/*`` demo tree (isonim-examples,
## whose library is exported at the repo ROOT and which declares ``uses:
## "isonim-render-serve"`` back) is NOT consumed as a ``uses:`` edge here
## — pulling it recurses its whole downstream demo graph. Both arrive via
## the committed ``config.nims`` ``--path:`` switches instead (exactly as
## ``isonim-examples/config.nims`` threads the android roots); the demo /
## android modules are plain Nim sources on the path, so no producer
## sub-build is needed for them.
##
## FOURTEEN previously-deferred test files are RE-ENABLED in
## ``renderServeTestSpecs`` below (verified BUILD + RUN green under the
## repo's default ``nim c --mm:orc -d:release --threads:on -r`` matrix
## point on this Linux host):
##
##   * gpui:  test_gpui_adapter_element_tree, test_gpui_adapter_real_pixels,
##            test_gpui_adapter_streams_task_app (pooled — async server),
##            test_gpui_input_routes_to_fireevent (pooled — async server).
##   * freya: test_freya_adapter_element_tree, test_freya_adapter_real_pixels,
##            test_freya_adapter_streams_task_app (pooled — async server),
##            test_freya_input_routes_to_fireevent (pooled — async server),
##            test_freya_render_budget (pooled, runs last — wall-clock
##            budget).
##   * cocoa: test_cocoa_adapter_macos_only (Linux: body is
##            ``when defined(macosx)``-gated → the AppKit path is compiled
##            out, the suite runs its Linux-scaffold arms to exit 0;
##            pooled since the macOS arm would spawn the async server),
##            test_cocoa_adapter_compile (pooled — drives a ``nim check
##            --os:macosx`` subprocess over the real cocoa adapter sources).
##   * android: test_android_adapter_element_tree,
##            test_android_adapter_compile (pooled — drives a ``nim check
##            --os:android -d:mockJni`` subprocess).
##   * cross-backend: test_rasteriser_kind_paint (gpui + freya arms run;
##            cocoa/android arms are ``when defined``-gated out on Linux).
##
## The ``test_*_real_pixels`` suites self-gate their real-GPU-readback arm
## with ``skip()`` (the headless ``useGpuiHeadless`` / ``useFreyaHeadless``
## define is off and the dev shell ships no real GPU/display) and assert
## the synthetic-fallback path instead — NOT weakened, only the
## hardware-only arm is skipped; the fallback arm runs to exit 0.
##
## THREE further LEAF tests — previously host-red with a RangeDefect in
## the async WebSocket read path — are ALSO re-enabled (serial pool; they
## spawn the async bridge):
##     * tests/test_bridge_element_tree_emission.nim
##     * tests/test_bridge_emits_delta_when_negotiated.nim
##     * tests/test_bridge_manifest_key_kind_propagates.nim
## The RangeDefect was NOT a manifest/delta product bug (``manifestKey``
## already spans ``kind``): the WS test client created a FRESH decoder per
## ``drainPackets`` call, so bytes buffered in the previous decoder from an
## over-long ``recv`` were dropped and the next drain parsed mid-frame,
## reading a payload byte as a frame header whose 4-bit opcode (11 / 15)
## has no ``WsOpcode`` representant → ``RangeDefect``. Fixed by keying the
## decoder state on the socket so it persists across drains
## (``ws_test_client.clientStateFor``), plus lowering the tests' default
## ``fps`` so the mid-stream manifest flip lands before the server
## exhausts its ``maxFrames`` budget (a pre-existing pacing race the
## desync had masked). No ``check`` weakened; product ``src/`` unchanged.
##
## ---------------------------------------------------------------------
## The renderer shims — built by their owners, not by this graph.
## ---------------------------------------------------------------------
##
## The GPUI and Freya adapter tests load ``libgpui_nim_shim`` and
## ``libfreya_nim_shim``, Rust cdylibs that isonim-gpui and isonim-freya
## build (each with ``just rust-build``, and as a ``cargo.build`` edge of
## its own recipe). ``uses: "isonim-gpui"`` / ``uses: "isonim-freya"``
## thread the siblings' Nim sources only: reprobuild does not build a
## pure-Nim-source producer's other edges for a consumer, and offers no
## way to name them as inputs here. So the shims must be built before
## ``repro build`` / ``repro test`` runs, which both CI workflows do with
## the owners' recipes, and a changed shim does not invalidate a cached
## test result. Two tests that were deferred while this host carried a
## stale prebuilt shim run again, against shims built from the pinned
## sources:
##
##     * tests/test_gpui_adapter_renderframe.nim
##     * tests/test_freya_adapter_renderframe.nim
##
## A third stays deferred: tests/test_gpui_adapter_story_generation.nim
## submits a headless render token, which only a shim built with
## isonim-gpui's ``gpui-headless`` cargo feature issues. The default shim
## the owner's ``rust-build`` produces answers ``-100`` (unavailable), so
## the stale-token case fails against it.
##
## ---------------------------------------------------------------------
## STILL DEFERRED — Objective-C / AppKit toolchain absent on Linux.
## ---------------------------------------------------------------------
##
## THREE tests compile the real ``isonim-cocoa`` Objective-C sources
## DIRECTLY into the test binary (``import
## isonim_render_serve/adapters/cocoa_adapter`` unconditionally, which
## pulls ``isonim-cocoa/src/isonim_cocoa/appkit/textcontrols_helper.m``
## and ``#include <objc/message.h>``). The Linux dev shell has no
## Objective-C runtime headers, so the ``gcc -c … textcontrols_helper.m``
## / ``objc/message.h`` include fails at compile time. This is a
## host-toolchain limitation (macOS-only), NOT a render-serve product
## bug and NOT a reprobuild bug. (``test_cocoa_adapter_macos_only`` and
## ``test_cocoa_adapter_compile`` compile FINE because the former gates
## its AppKit imports behind ``when defined(macosx)`` and the latter
## reaches the cocoa sources only through a driven ``nim check``
## subprocess, never linking objc into its own binary.)
##
##     * tests/test_cocoa_adapter_element_tree.nim
##     * tests/test_per_backend_diff_stability.nim
##     * tests/test_per_backend_hover_dispatch.nim
##
## ``tests/ws_test_client.nim`` is an IMPORTED helper (a WebSocket client
## used by the bridge/streaming tests via ``import ./ws_test_client``),
## NOT a standalone ``suite`` test — it gets no edge, only a transitive
## input of the tests that import it. ``tests/contention_guard.nim`` is
## another: the three budget tests import it to report a run on a
## contended host as NOT MEASURED instead of asserting its budget.
##
## **Tool provisioning.** ``defaultToolProvisioning "path"`` matches the
## canonical recipes: the nix dev shell puts ``nim`` + the C compiler on
## ``PATH``, so the weak-local PATH resolver is the right default.
## Without it ``repro build`` refuses to run with "typed tool
## provisioning is required for uses declarations".

import std/os

import repro_project_dsl
# ``useFlakeDevShell`` (the ``devEnv:`` activation below).
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed-tool used by every test BUILD edge below, and the
# ``edge.testBinary.run(...)`` UFCS dispatch for the EXECUTE edges. It
# re-exports ``repro_project_dsl`` so the import order is unimportant.
# Like the ``nim-libvterm`` / ``isonim-tui-serve`` leaf recipes this file
# does NOT import ``ct_test_runner_install`` (that module is
# engine-coupled and reprobuild-internal): the execute edges route
# through the engine's default direct-binary runner (run the binary, key
# on exit status), which is exactly the exit-0 verification this corpus
# needs — Nim ``unittest`` prints per-suite results and exits non-zero on
# failure.
import ct_test_nim_unittest

type
  RenderServeTestSpec = object
    ## One entry per runnable LEAF test file. ``source`` is the
    ## repo-relative ``.nim`` path; ``binary`` is the
    ## ``build/test-bin/<stem>`` output. ``pool`` names the serialization
    ## pool (empty = unpooled/parallel).
    source: string
    binary: string
    pool: string
    measuresWallClock: bool
      ## The test asserts a wall-clock budget. Its execute edge runs after
      ## every other edge of the test graph (see the header, "Budget tests
      ## run last").
    extraInputs: seq[string]
      ## Files the compile reads besides ``src`` and the imported modules,
      ## declared on the BUILD edge: a per-test ``<stem>.nims`` that Nim
      ## loads beside the test's main module.
    runtimeInputs: seq[string]
      ## Checkout paths the test reads at RUN time, declared on its
      ## EXECUTE edge (empty for a test that reads only its binary).

const serialPoolName = "isonim_render_serve.bridge-serial"

# Absolute rpath to the prebuilt Freya-shim cdylib directory. The Freya
# renderer's ``bindings.nim`` FFI is a bare-soname
# ``{.dynlib: "libfreya_nim_shim.so".}`` (unlike the GPUI shim whose
# ``bindings.nim`` resolves an ABSOLUTE ``currentSourcePath()``-derived
# path into ``../isonim-gpui/rust/target/debug`` — so the GPUI shim loads
# with no rpath/env). Any test that constructs a ``FreyaRenderer`` needs
# ``libfreya_nim_shim.so`` reachable at run time; baking an absolute
# ``-Wl,-rpath`` onto every test binary lets the FFI ``dlopen`` the
# prebuilt sibling shim with NO ``LD_LIBRARY_PATH`` (mirrors the
# ``isonim-examples`` / ``isonim-freya`` recipes). It is harmless on
# binaries that never load the shim (an unused rpath entry). The shim is
# built by isonim-freya's own recipe before this graph runs (see the
# header). ``rust/target/debug`` is where isonim-freya's ``cargo.build``
# edge declares it; a CARGO_TARGET_DIR outside the checkout moves it, and
# this rpath then misses it.
const repoRoot = currentSourcePath().parentDir()
let freyaShimRpath =
  absolutePath(repoRoot / ".." / "isonim-freya" / "rust" / "target" / "debug")

# Windows has no rpath, so the ``-Wl,-rpath`` above does nothing there. The
# Freya FFI's ``{.dynlib: "freya_nim_shim.dll".}`` is resolved by
# ``LoadLibrary`` with the bare file name, and the standard search order
# looks in the directory of the loading ``.exe`` first, then the
# directories on ``PATH``
# (https://learn.microsoft.com/en-us/windows/win32/dlls/dynamic-link-library-search-order).
# ``isonim-freya/rust/target/debug`` is neither, so every test that loaded
# the shim failed with "could not load: freya_nim_shim.dll" although the
# shim had been built. The ``build:`` block copies it next to the test
# binaries (``build/test-bin``) with a declared ``fs.copyFile`` edge, the
# way isonim-freya stages it beside its own tests. A declared environment
# cannot do this instead: ``extraEnv`` REPLACES a variable, so it cannot
# prepend a directory to ``PATH``.
#
# The GPUI shim needs no copy: ``isonim_gpui/bindings`` bakes the absolute
# path of ``isonim-gpui/rust/target/debug/gpui_nim_shim.dll`` into the
# binary when that file exists at compile time, which it does once the
# shim is built first (see the header).
const freyaShimDll = "../isonim-freya/rust/target/debug/freya_nim_shim.dll"
const stagedFreyaShimDll = "build/test-bin/freya_nim_shim.dll"

const renderServeTestSpecs: seq[RenderServeTestSpec] = @[
  # --- Pure codec / diff / element-tree round-trips ------------------
  # No I/O, no subprocess, no async server — run in parallel.
  RenderServeTestSpec(source: "tests/test_packet_codec_roundtrip.nim",
    binary: "build/test-bin/test_packet_codec_roundtrip", pool: ""),
  RenderServeTestSpec(source: "tests/test_packet_element_tree_roundtrip.nim",
    binary: "build/test-bin/test_packet_element_tree_roundtrip", pool: ""),
  RenderServeTestSpec(source: "tests/test_packet_select_story_roundtrip.nim",
    binary: "build/test-bin/test_packet_select_story_roundtrip", pool: ""),
  RenderServeTestSpec(source: "tests/test_packet_video_codec_id_helper.nim",
    binary: "build/test-bin/test_packet_video_codec_id_helper", pool: ""),
  RenderServeTestSpec(source: "tests/test_packet_video_codec_roundtrip.nim",
    binary: "build/test-bin/test_packet_video_codec_roundtrip", pool: ""),
  RenderServeTestSpec(source: "tests/test_packet_webp_codec_roundtrip.nim",
    binary: "build/test-bin/test_packet_webp_codec_roundtrip", pool: ""),
  RenderServeTestSpec(source: "tests/test_packet_webp_diff_region_roundtrip.nim",
    binary: "build/test-bin/test_packet_webp_diff_region_roundtrip", pool: ""),
  RenderServeTestSpec(source: "tests/test_ws_frame_codec.nim",
    binary: "build/test-bin/test_ws_frame_codec", pool: ""),
  RenderServeTestSpec(source: "tests/test_diff_region_compute.nim",
    binary: "build/test-bin/test_diff_region_compute", pool: ""),
  RenderServeTestSpec(source: "tests/test_diff_region_encoder.nim",
    binary: "build/test-bin/test_diff_region_encoder", pool: ""),
  RenderServeTestSpec(source: "tests/test_browser_diff_decoder.nim",
    binary: "build/test-bin/test_browser_diff_decoder", pool: ""),
  RenderServeTestSpec(source: "tests/test_compute_element_tree_delta.nim",
    binary: "build/test-bin/test_compute_element_tree_delta", pool: ""),
  RenderServeTestSpec(source: "tests/test_element_tree_delta_codec_roundtrip.nim",
    binary: "build/test-bin/test_element_tree_delta_codec_roundtrip", pool: ""),
  RenderServeTestSpec(source: "tests/test_story_dispatch_sink.nim",
    binary: "build/test-bin/test_story_dispatch_sink", pool: ""),
  # The retired-API gate: reads the checkout's sources and Markdown at run
  # time (no socket, no child, no shim). Run in parallel.
  RenderServeTestSpec(source: "tests/test_no_legacy_isonim_apis.nim",
    binary: "build/test-bin/test_no_legacy_isonim_apis", pool: "",
    runtimeInputs: @["src", "tests", "static", "scripts", "README.md",
                     "AGENTS.md", "config.nims", "isonim_render_serve.nimble",
                     "repro.nim"]),
  # The worktree-local nimcache contract of the repo-root ``config.nims``:
  # probes the compiler (baked in at compile time) with ``nim dump``
  # (config evaluation only: no compile, no socket, no child that
  # outlives it) over the files declared below, and checks that this
  # binary was itself compiled with a checkout-local nimcache, which the
  # ``buildNimUnittest`` edge satisfies by placing it under ``build/``.
  # Run in parallel.
  RenderServeTestSpec(source: "tests/test_nimcache_is_worktree_local.nim",
    binary: "build/test-bin/test_nimcache_is_worktree_local", pool: "",
    runtimeInputs: @["config.nims", "isonim_render_serve.nimble",
                     "src/isonim_render_serve.nim",
                     "tests/test_nimcache_is_worktree_local.nim"]),
  # --- In-process-only WebP encoder lifecycle -----------------------
  # Probes libwebp directly (in-process FFI, live in the dev shell); no
  # wall-clock assertion, so it stays unpooled/parallel.
  RenderServeTestSpec(source: "tests/test_webp_inprocess_encoder_lifecycle.nim",
    binary: "build/test-bin/test_webp_inprocess_encoder_lifecycle", pool: ""),
  # The same binding with libwebp made absent by its per-test
  # ``.nims`` (``-d:isonimLibwebpPath`` naming a file that never exists):
  # the binary must start and the facade must not pick the in-process
  # encoder. Spawns nothing, measures no time: unpooled.
  RenderServeTestSpec(source: "tests/test_webp_ffi_absent_library.nim",
    binary: "build/test-bin/test_webp_ffi_absent_library", pool: "",
    extraInputs: @["tests/test_webp_ffi_absent_library.nims"]),
  # --- Wall-clock LATENCY-BUDGET tests (capacity-1 serial pool) -----
  # These assert a per-call / per-frame wall-clock budget (element-tree
  # delta < 1 ms/call; in-process WebP encode median < 16 ms @ 1280x800).
  # A latency assertion is meaningless under CPU contention — running
  # them alongside 7 other parallel edges saturates the host and inflates
  # the measured median past budget (observed: median 12.6 ms clean vs a
  # >16 ms failure under load). They are routed through the capacity-1
  # pool and run after every other edge of the test graph
  # (``measuresWallClock``) so they measure the encoder / delta cost with
  # scheduler headroom. This changes ONLY scheduling — no budget is
  # relaxed; the assertions run in full to exit 0.
  RenderServeTestSpec(source: "tests/test_element_tree_delta_budget.nim",
    binary: "build/test-bin/test_element_tree_delta_budget", pool: serialPoolName,
    measuresWallClock: true),
  RenderServeTestSpec(source: "tests/test_webp_inprocess_encoder_budget.nim",
    binary: "build/test-bin/test_webp_inprocess_encoder_budget", pool: serialPoolName,
    measuresWallClock: true),
  # --- Subprocess / async-server tests (capacity-1 serial pool) -----
  # Bridge tests: spawn a real asynchttpserver on an ephemeral port +
  # hand-rolled WS client (import ./ws_test_client).
  # The shared WS client's handshake, against a scripted loopback server
  # (one listening socket on an ephemeral port, like the bridge tests).
  RenderServeTestSpec(source: "tests/test_ws_test_client_keeps_early_bytes.nim",
    binary: "build/test-bin/test_ws_test_client_keeps_early_bytes", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_hello_first.nim",
    binary: "build/test-bin/test_bridge_hello_first", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_stub_frame_source.nim",
    binary: "build/test-bin/test_bridge_stub_frame_source", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_input_roundtrip.nim",
    binary: "build/test-bin/test_bridge_input_roundtrip", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_diff_streaming.nim",
    binary: "build/test-bin/test_bridge_diff_streaming", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_input_keyboard_roundtrip.nim",
    binary: "build/test-bin/test_input_keyboard_roundtrip", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_protocol_violation_close.nim",
    binary: "build/test-bin/test_protocol_violation_close", pool: serialPoolName),
  # The frame bounds of isonim-tui-serve's codec, which the bridge reads
  # with (serial: real ports).
  RenderServeTestSpec(source: "tests/test_bridge_frame_bounds.nim",
    binary: "build/test-bin/test_bridge_frame_bounds", pool: serialPoolName),
  # A frame source with no frame for a tick: the real bridge on a real
  # socket must skip the tick and keep streaming.
  RenderServeTestSpec(source: "tests/test_bridge_frame_not_ready.nim",
    binary: "build/test-bin/test_bridge_frame_not_ready", pool: serialPoolName),
  # The bind policy: the loopback default read back from the bound socket,
  # the refusal of a non-loopback address without an authentication check,
  # that check gating plain and upgrade requests, and the CLI, which the
  # test compiles from ``src`` at run time (so ``src`` and ``config.nims``
  # are run-time inputs and ``nim`` a run-time tool).
  RenderServeTestSpec(source: "tests/test_serve_binds_loopback_by_default.nim",
    binary: "build/test-bin/test_serve_binds_loopback_by_default",
    pool: serialPoolName, runtimeInputs: @["src", "config.nims"]),
  # A failed bind must close the socket ``asynchttpserver.listen`` stored
  # before ``bindAddr``. Counts ``/proc/self/fd`` around several refused
  # listens and one ``close`` (serial: it holds a real port).
  RenderServeTestSpec(source: "tests/test_listen_failure_frees_socket.nim",
    binary: "build/test-bin/test_listen_failure_frees_socket",
    pool: serialPoolName),
  # The launch token, the Origin check and the bounded request reader of
  # isonim-tui-serve's server, which the bridge uses; also builds and runs
  # the CLI (``--token-file``), like the loopback suite (serial: real ports).
  RenderServeTestSpec(source: "tests/test_serve_requires_launch_token.nim",
    binary: "build/test-bin/test_serve_requires_launch_token",
    pool: serialPoolName, runtimeInputs: @["src", "config.nims"]),
  # The CLI refuses option values that cannot be used, and still accepts
  # the ones that already worked (serial: real ports; builds the CLI).
  RenderServeTestSpec(source: "tests/test_serve_option_values.nim",
    binary: "build/test-bin/test_serve_option_values",
    pool: serialPoolName, runtimeInputs: @["src", "config.nims"]),
  RenderServeTestSpec(source: "tests/test_v_packet_emission.nim",
    binary: "build/test-bin/test_v_packet_emission", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_hello_static_frame_source.nim",
    binary: "build/test-bin/test_bridge_hello_static_frame_source", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_renderer_fell_back.nim",
    binary: "build/test-bin/test_bridge_renderer_fell_back", pool: serialPoolName),
  # WebP tests that fork an ffmpeg child on their non-skipped arms:
  # serialized so the fork+exec runs with headroom (arms ``skip()`` when
  # ffmpeg is absent — no check weakened either way).
  RenderServeTestSpec(source: "tests/test_webp_encoder_lifecycle.nim",
    binary: "build/test-bin/test_webp_encoder_lifecycle", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_webp_inprocess_subprocess_parity.nim",
    binary: "build/test-bin/test_webp_inprocess_subprocess_parity", pool: serialPoolName),

  # --- SECOND PASS: renderer-sibling adapter tests (siblings landed) --
  # Pure adapter / element-tree / real-pixels probes: no async server,
  # no wall-clock budget → unpooled/parallel. The ``real_pixels`` suites
  # self-``skip()`` the real-GPU arm and assert the synthetic fallback.
  RenderServeTestSpec(source: "tests/test_gpui_adapter_element_tree.nim",
    binary: "build/test-bin/test_gpui_adapter_element_tree", pool: ""),
  RenderServeTestSpec(source: "tests/test_gpui_adapter_real_pixels.nim",
    binary: "build/test-bin/test_gpui_adapter_real_pixels", pool: ""),
  RenderServeTestSpec(source: "tests/test_freya_adapter_element_tree.nim",
    binary: "build/test-bin/test_freya_adapter_element_tree", pool: ""),
  RenderServeTestSpec(source: "tests/test_freya_adapter_real_pixels.nim",
    binary: "build/test-bin/test_freya_adapter_real_pixels", pool: ""),
  RenderServeTestSpec(source: "tests/test_android_adapter_element_tree.nim",
    binary: "build/test-bin/test_android_adapter_element_tree", pool: ""),
  RenderServeTestSpec(source: "tests/test_rasteriser_kind_paint.nim",
    binary: "build/test-bin/test_rasteriser_kind_paint", pool: ""),
  # Shim-backed nil-root probes (previously deferred over a stale
  # prebuilt shim; see the header).
  RenderServeTestSpec(source: "tests/test_gpui_adapter_renderframe.nim",
    binary: "build/test-bin/test_gpui_adapter_renderframe", pool: ""),
  RenderServeTestSpec(source: "tests/test_freya_adapter_renderframe.nim",
    binary: "build/test-bin/test_freya_adapter_renderframe", pool: ""),
  # PSZ-M3 frame-source label in the hello (no server; its GPUI-source
  # cases load the GPUI shim).
  RenderServeTestSpec(source: "tests/test_hello_frame_source.nim",
    binary: "build/test-bin/test_hello_frame_source", pool: ""),
  # Cross-compile gate tests drive a ``nim check`` subprocess (heavy
  # child compile) → serial pool so the fork+exec runs with headroom.
  RenderServeTestSpec(source: "tests/test_cocoa_adapter_compile.nim",
    binary: "build/test-bin/test_cocoa_adapter_compile", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_android_adapter_compile.nim",
    binary: "build/test-bin/test_android_adapter_compile", pool: serialPoolName),
  # Cocoa macOS-only suite: on Linux the AppKit body is
  # ``when defined(macosx)``-gated out; pooled because the macOS arm
  # would spawn the async bridge server (import ./ws_test_client).
  RenderServeTestSpec(source: "tests/test_cocoa_adapter_macos_only.nim",
    binary: "build/test-bin/test_cocoa_adapter_macos_only", pool: serialPoolName),
  # The adapter's list-row frames survive a capture: on macOS the real
  # task_app tree through the real ``CocoaRenderer``, no socket; elsewhere
  # the body is ``when defined(macosx)``-gated out and the suite skips.
  RenderServeTestSpec(source: "tests/test_cocoa_adapter_list_rows_macos_only.nim",
    binary: "build/test-bin/test_cocoa_adapter_list_rows_macos_only", pool: ""),
  # A Cocoa view whose capture never settles skips frames: on macOS it
  # drives the real bridge on a real socket (hence the pool); elsewhere it
  # is gated out like the suite above.
  RenderServeTestSpec(source: "tests/test_cocoa_adapter_unsettled_macos_only.nim",
    binary: "build/test-bin/test_cocoa_adapter_unsettled_macos_only",
    pool: serialPoolName),
  # Streaming / input-routing suites: spawn the async server + WS client
  # (import ./ws_test_client) and instantiate the task_app demo as the
  # frame source → serial pool (same rationale as the bridge tests).
  RenderServeTestSpec(source: "tests/test_gpui_adapter_streams_task_app.nim",
    binary: "build/test-bin/test_gpui_adapter_streams_task_app", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_gpui_input_routes_to_fireevent.nim",
    binary: "build/test-bin/test_gpui_input_routes_to_fireevent", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_freya_adapter_streams_task_app.nim",
    binary: "build/test-bin/test_freya_adapter_streams_task_app", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_freya_input_routes_to_fireevent.nim",
    binary: "build/test-bin/test_freya_input_routes_to_fireevent", pool: serialPoolName),
  # Freya render-budget: asserts a per-frame wall-clock budget → serial
  # pool, run after every other edge (``measuresWallClock``), so the
  # measurement runs with scheduler headroom (not weakened).
  RenderServeTestSpec(source: "tests/test_freya_render_budget.nim",
    binary: "build/test-bin/test_freya_render_budget", pool: serialPoolName,
    measuresWallClock: true),

  # --- Element-tree manifest/delta bridge tests (formerly RangeDefect) -
  # These spawn the async bridge server + hand-rolled WS client and drive
  # the ETS-M2 / RS-M11 element-tree manifest flow → serial pool. They
  # were previously host-red with a RangeDefect; the crash was a
  # frame-desync in the test WS client (a fresh decoder per drain dropped
  # socket-buffered bytes) surfacing an unchecked WsOpcode conversion,
  # plus a frame-loop pacing race that let the server exhaust its
  # ``maxFrames`` budget before the mid-stream manifest flip landed. Both
  # were fixed in the tests (persistent per-socket decoder in
  # ``ws_test_client``; low default ``fps`` so the flip lands mid-stream);
  # the product manifest/delta emission (``manifestKey`` already spans
  # ``kind``) was correct and is unchanged. They now run to exit 0.
  RenderServeTestSpec(source: "tests/test_bridge_element_tree_emission.nim",
    binary: "build/test-bin/test_bridge_element_tree_emission", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_emits_delta_when_negotiated.nim",
    binary: "build/test-bin/test_bridge_emits_delta_when_negotiated", pool: serialPoolName),
  RenderServeTestSpec(source: "tests/test_bridge_manifest_key_kind_propagates.nim",
    binary: "build/test-bin/test_bridge_manifest_key_kind_propagates", pool: serialPoolName),
]

# The suites in the ``Justfile``'s ``tests`` list, which its ``_matrix``
# runs at every point and which the former ``just test`` (``test-orc``)
# ran at the release AND the debug point. Each also gets a debug
# build/execute pair here. Keep this list equal to that one: a suite
# missing here loses its debug run under ``just test``. Every entry must
# name a suite of ``renderServeTestSpecs`` (checked in the ``build:``
# block, so a misspelt entry fails the recipe instead of being ignored).
const justfileMatrixSuites = [
  "tests/test_packet_codec_roundtrip.nim",
  "tests/test_ws_frame_codec.nim",
  "tests/test_ws_test_client_keeps_early_bytes.nim",
  "tests/test_bridge_hello_first.nim",
  "tests/test_bridge_stub_frame_source.nim",
  "tests/test_bridge_input_roundtrip.nim",
  "tests/test_protocol_violation_close.nim",
  "tests/test_bridge_frame_bounds.nim",
  "tests/test_serve_binds_loopback_by_default.nim",
  "tests/test_listen_failure_frees_socket.nim",
  "tests/test_serve_requires_launch_token.nim",
  "tests/test_serve_option_values.nim",
  "tests/test_gpui_adapter_renderframe.nim",
  "tests/test_gpui_adapter_streams_task_app.nim",
  "tests/test_gpui_input_routes_to_fireevent.nim",
  "tests/test_diff_region_encoder.nim",
  "tests/test_bridge_diff_streaming.nim",
  "tests/test_browser_diff_decoder.nim",
  "tests/test_freya_adapter_renderframe.nim",
  "tests/test_freya_adapter_streams_task_app.nim",
  "tests/test_freya_input_routes_to_fireevent.nim",
  "tests/test_freya_render_budget.nim",
  "tests/test_cocoa_adapter_compile.nim",
  "tests/test_cocoa_adapter_macos_only.nim",
  "tests/test_cocoa_adapter_list_rows_macos_only.nim",
  "tests/test_cocoa_adapter_unsettled_macos_only.nim",
  "tests/test_bridge_frame_not_ready.nim",
  "tests/test_android_adapter_compile.nim",
  "tests/test_nimcache_is_worktree_local.nim",
  "tests/test_webp_ffi_absent_library.nim",
  "tests/test_no_legacy_isonim_apis.nim",
]

package isonim_render_serve:
  # ``repro exec`` (CI's ``dev-exec`` under ci-reprobuild.yml, which runs
  # ``just build`` / ``just test`` through it) activates the flake's dev
  # shell, as the isonim-gpui and isonim-freya recipes do. Those recipes
  # need more than the ``uses:`` toolchain: ``libwebp`` on the loader path
  # for the in-process WebP encoder, and ``markdownlint-cli2`` / ``nixfmt``
  # for ``just lint``.
  #
  # Under ``repro build`` / ``repro test`` it reaches the test RUN-edges
  # (the members of ``test``) only, and only with reprobuild v0.2.25 or
  # later (reprobuild ``d9195463b``; reprobuild-pm ``spec/CLI/test.md``
  # § "The Dev Environment Of Run-Edges"). The BUILD (compile) edges keep
  # the environment ``repro`` was started in, and so does every edge under
  # an older reprobuild. A run-edge without it runs the WebP tests on the
  # ffmpeg fallback (or skips their encoder arms) rather than failing:
  # ``webp_libwebp_ffi`` loads libwebp at run time, and a binary that
  # cannot load it still starts. The cross-compile gate tests start the
  # compiler that built them, so they need no ``nim`` on PATH.
  # reprobuild has no ``libwebp`` package to declare in ``uses:``.
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  defaultToolProvisioning "path"

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs.
    # ``nim`` compiles every test binary (the ``buildNimUnittest.build``
    # edges below) and the library facade. The lower bound mirrors the
    # nimble file's ``requires "nim >= 2.0.0"``. The C compiler is the
    # back-end ``nim c`` shells out to and links through: native Nim
    # selects Clang on Darwin and GCC elsewhere, so declare the one it
    # actually runs. Action-scoped tool selection keeps only the compilers
    # a recipe declares, and with ``gcc`` alone every macOS compile action
    # failed with "clang: command not found". ``gcc >=12`` matches the
    # workspace toolchain floor. Sufficient for the path-mode resolver
    # under ``nix develop``.
    "nim >=2.0"
    when defined(macosx):
      "clang"
    else:
      "gcc >=12"
    # ``cargo`` and ``just`` serve ``just build`` / ``just test``, which CI
    # runs through ``dev-exec`` in this package's environment. The test
    # recipes ask ``cargo metadata`` (through ``../isonim-freya/tools/
    # with_shim_path.sh``) where the Freya shim was built. Nothing here
    # compiles Rust: each sibling builds its shim in its own environment.
    "cargo >=1.85"
    "just >=1"

    # SECOND-PASS sibling Nim-library producers (SC-11 develop-mode
    # from-source consumption). Each names a workspace PROJECT that ships
    # a landed ``repro.nim`` ``library`` edge; reprobuild builds it from
    # source and threads its exported root onto this repo's ``nim c
    # --path:`` via the ``nimPathDirs`` aux channel, and FOLDS it into the
    # lock. The renderer-adapter tests re-enabled above ``import
    # isonim_gpui/renderer`` / ``isonim_freya/renderer`` /
    # ``isonim_cocoa/renderer`` / ``isonim/core/signals``. ``isonim``
    # re-exports ``nim_everywhere/platform`` so nim-everywhere is a direct
    # compile input too.
    "isonim-tui-serve"  # library isonim_tui_serve (the bridge's HTTP side)
    "isonim"          # library isonim
    "isonim-gpui"     # library isonim_gpui
    "isonim-freya"    # library isonim_freya
    "isonim-cocoa"    # library isonim_cocoa
    "nim-everywhere"  # library nim_everywhere
    # NOTE: the ``task_app/*`` demo tree (isonim-examples) that the
    # streaming/input tests instantiate, and the ``isonim_android/renderer``
    # sources the android tests pull, are threaded via the committed
    # ``config.nims`` ``--path:`` switches, NOT ``uses:`` edges.
    # ``isonim-examples`` exports its library at the repo ROOT and declares
    # ``uses: "isonim-render-serve"`` back — consuming it as a ``uses:``
    # edge pulls its full downstream demo graph rather than a leaf splice;
    # ``isonim-android`` declares no ``library`` export at all. Both are
    # plain Nim sources on the path, so the ``config.nims`` switches
    # resolve them at compile time with no producer sub-build.

  # Library declaration — the ``src/`` tree is importable when this
  # package is consumed via ``uses: "isonim_render_serve"``. The umbrella
  # is ``src/isonim_render_serve.nim`` (consumers ``import
  # isonim_render_serve``); the submodules under
  # ``src/isonim_render_serve/`` (packet, ws_frame, bridge,
  # element_tree_delta, ...) are importable too. This is the bootstrap
  # anchor isonim's ``src`` depends on.
  library isonim_render_serve

  build:
    # Two-edge test template (Package-Model.md §"The test template"): one
    # compile BUILD edge + one EXECUTE edge per LEAF test file and per
    # profile. BUILD halves collect into ``test-builds`` (compile
    # verification); EXECUTE halves into ``test`` so ``repro test`` /
    # ``repro build test`` materialise the runnable closure (each execute
    # edge transitively depends on its build edge).
    #
    # Compile flags reproduce the ``Justfile``'s ``_matrix`` points
    # (``just test`` was ``_matrix orc release on`` then ``_matrix orc
    # debug on``):
    #   * ``paths = @["src", "tests"]``  — ``--path:src --path:tests``.
    #   * ``defines = @[profile]``       — ``-d:release`` or ``-d:debug``
    #     (the repo's ``config.nims`` lifts ``-d:withCodecWebP`` /
    #     ``-d:withInProcessWebP`` and the style gate automatically at
    #     compile time).
    #   * ``mm = "orc"``                 — ``--mm:orc``.
    #   * ``threadsOn`` (default true)   — ``--threads:on``.
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    # Capacity-1 pool serialising the async-server bridge tests + the
    # ffmpeg-forking WebP tests (mirrors isonim-tui-serve's bridge pool),
    # in both profiles: a debug and a release run of the same suite would
    # otherwise race for the same ephemeral ports.
    let serialPool = buildPool(serialPoolName, 1'u32)
    discard serialPool

    # Windows only: stage the Freya shim beside the test binaries (see
    # ``freyaShimDll`` above). Every execute edge runs after the copy and
    # lists the staged file as a required input, so a changed shim re-runs
    # the tests that load it.
    var shimRuntime: seq[string] = @[]
    var shimRuntimeAfter: seq[BuildActionDef] = @[]
    when defined(windows):
      shimRuntimeAfter.add(fs.copyFile(freyaShimDll, stagedFreyaShimDll,
        actionId = "isonim_render_serve.stage_freya_shim_dll"))
      shimRuntime.add(stagedFreyaShimDll)

    proc testStem(spec: RenderServeTestSpec): string =
      ## The basename of ``spec.binary``: the suffix of both action ids.
      var lastSlash = -1
      for i in 0 ..< spec.binary.len:
        if spec.binary[i] == '/' or spec.binary[i] == '\\':
          lastSlash = i
      if lastSlash >= 0: spec.binary[lastSlash + 1 .. ^1]
      else: spec.binary

    proc emitTestBuild(spec: RenderServeTestSpec;
                       profile: string): BuildNimUnittestBuildEdge =
      ## ``profile`` is the ``-d:`` the ``Justfile``'s ``_matrix`` passes.
      ## ``spec.binary`` already carries the profile's suffix (see
      ## ``testPoints`` below), so binaries, nimcaches (keyed on the
      ## binary's name) and action ids of the two profiles never collide.
      let stem = testStem(spec)
      result = buildNimUnittest.build(
        source = spec.source,
        binary = spec.binary,
        defines = @[profile],
        paths = @["src", "tests"],
        mm = "orc",
        # Bake the absolute Freya-shim rpath so a binary that constructs a
        # ``FreyaRenderer`` ``dlopen``s the prebuilt sibling
        # ``libfreya_nim_shim.so`` at run time with no ``LD_LIBRARY_PATH``
        # (harmless unused rpath on binaries that never load the shim).
        extraPassL = @["-Wl,-rpath," & freyaShimRpath],
        extraInputs = @["src"] & spec.extraInputs,
        actionId = "isonim_render_serve.test_build." & stem)

    proc emitTestExecute(spec: RenderServeTestSpec;
                         edge: BuildNimUnittestBuildEdge;
                         after: seq[BuildActionDef]): BuildActionDef =
      let stem = testStem(spec)
      # ``registerImplicitName = false`` because the BUILD edge already
      # owns the binary basename as the implicit target name; the
      # explicit ``actionId`` is the execute edge's selector (two-edge
      # shape).
      if spec.pool.len > 0:
        edge.testBinary.run(
          actionId = "isonim_render_serve.test_execute." & stem,
          after = after,
          requiredBinaries = shimRuntime,
          extraInputs = spec.runtimeInputs,
          pool = spec.pool,
          registerImplicitName = false)
      else:
        edge.testBinary.run(
          actionId = "isonim_render_serve.test_execute." & stem,
          after = after,
          requiredBinaries = shimRuntime,
          extraInputs = spec.runtimeInputs,
          registerImplicitName = false)

    # Every suite at the release point, and every suite of the
    # ``Justfile``'s ``tests`` list at the debug point as well (see the
    # header, "This graph is what ``just build`` and ``just test`` run").
    # A ``justfileMatrixSuites`` entry that names no suite here fails the
    # recipe: silently dropping it would drop that suite's debug run.
    for source in justfileMatrixSuites:
      var known = false
      for spec in renderServeTestSpecs:
        if spec.source == source:
          known = true
      doAssert known, "justfileMatrixSuites names " & source &
        ", which is not in renderServeTestSpecs"
    var testPoints: seq[tuple[spec: RenderServeTestSpec, profile: string]] = @[]
    for spec in renderServeTestSpecs:
      testPoints.add((spec, "release"))
    for spec in renderServeTestSpecs:
      if spec.source in justfileMatrixSuites:
        var debugSpec = spec
        debugSpec.binary = spec.binary & "_debug"
        testPoints.add((debugSpec, "debug"))

    # Every BUILD edge first, then the execute edges that are not budget
    # tests, then the budget tests, which depend on all of the above (see
    # the header, "Budget tests run last").
    var testEdges: seq[BuildNimUnittestBuildEdge] = @[]
    for point in testPoints:
      let edge = emitTestBuild(point.spec, point.profile)
      testBuildActions.add(edge.action)
      testEdges.add(edge)
    for i, point in testPoints:
      if not point.spec.measuresWallClock:
        testExecuteActions.add(
          emitTestExecute(point.spec, testEdges[i], shimRuntimeAfter))
    let budgetAfter = shimRuntimeAfter & testBuildActions & testExecuteActions
    for i, point in testPoints:
      if point.spec.measuresWallClock:
        testExecuteActions.add(
          emitTestExecute(point.spec, testEdges[i], budgetAfter))

    # The server binary ``just build`` has always produced, at the same
    # path and with the same flags as the ``Justfile``'s
    # ``nim c {{nim-flags}} {{src-paths}} --mm:orc -d:release --threads:on``
    # (the style gate comes from ``config.nims``), with its own nimcache
    # under ``build/``. The library closure reaches no sibling, so it needs
    # no shim rpath.
    let serverBinary = nim.c(
      source = "src/isonim_render_serve.nim",
      binary = "test-logs/isonim_render_serve",
      defines = @["release"],
      paths = @["src", "tests"],
      mm = "orc",
      threadsOn = true,
      nimcache = "build/nimcache/isonim_render_serve",
      extraInputs = @["src"],
      actionId = "isonim_render_serve.server_build")

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
    discard collect("server", @[serverBinary])
