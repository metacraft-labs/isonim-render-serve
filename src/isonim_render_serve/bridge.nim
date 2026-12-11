## Bridge — WebSocket server + hello/F/M/I loop. One process,
## one frame source, many connections.
##
## Per RS-M0 the first server→client message on every fresh
## connection is the `hello` M packet (announces
## `protocolVersion: 1`, backend identifier, capability bag,
## initial size). After hello the bridge enters a steady-state
## loop:
##
##   * Every `frameIntervalMs` the configured `AnyFrameSource`'s
##     `renderFrame` closure fires and the result is wrapped in an
##     `F` packet and shipped to the client.
##   * Inbound binary frames are parsed as F / M / I packets. I
##     packets are decoded into typed `InputEvent` values and
##     handed to the configured `InputSink`. F packets from the
##     client are a protocol violation (close 1002).
##
## RS-M0 error policy: any wire-protocol violation closes the
## connection with WS status code 1002.
##
## Who may connect: the bridge listens on loopback unless told otherwise
## (`BridgeConfig.address`), `BridgeConfig.authCheck` gates every request
## where one is configured, and a WebSocket upgrade from a browser page is
## refused unless the page is the bridge's own or one that
## `BridgeConfig.allowedOrigins` names.
##
## RS-M2 (this milestone) broadened `BridgeConfig.frameSource` from
## the concrete RS-M1 `StubFrameSource` to the closure-backed
## `AnyFrameSource` wrapper defined in `frame_source.nim`. The
## bridge code itself is untouched modulo the field type and the
## `import` swap — the rest of the polymorphism lives in the
## wrapper. Concrete adapters (GPUI, Freya, Cocoa, Android, ...)
## ship under `adapters/` and each provide a `newXxxFrameSource`
## constructor whose return value can be dropped into the field
## directly (the constructor builds the wrapper for the caller).

import std/[asyncdispatch, asynchttpserver, asyncnet, base64,
            httpcore, importutils, json, monotimes, nativesockets, net,
            options, os, strutils, times]
import std/sha1 as sha1Mod

import ./packet
import ./packet_video
import ./packet_webp
import ./ws_frame
import ./event_dispatch
import ./frame_source
import ./diff_region
import ./element_tree_delta
import ./adapters/h264_videotoolbox_encoder

# ELT-M8: ekWebP gating. The encoder facade only compiles when
# ``-d:withCodecWebP`` is on (the default per ``config.nims``); the
# bridge therefore knows whether the W path is even reachable without
# probing the host. Out-of-tree consumers that compile this module
# with ``--define:withCodecWebP=false`` will still see ``ekWebP``
# values flow through the enum (the case statements below stay
# exhaustive) but the bridge's render loop degrades them to
# ``ekRawRgba`` since no encoder handle can exist.
when defined(withCodecWebP):
  import ./adapters/webp_lossless_encoder

const
  WebSocketGuid* = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    ## Magic GUID required by RFC 6455 §1.3.

  ProtocolVersion* = 1
    ## RS-M0 freezes `protocolVersion = 1` for RS-M1 through the
    ## first breaking change.

  CloseProtocolError* = 1002'u16
    ## RFC 6455 §7.4.1 status code for protocol error. Used per
    ## RS-M0 § "Error handling".

  DefaultAddress* = "127.0.0.1"
    ## The interface `BridgeConfig.address` names when the caller leaves it
    ## unset: loopback only. Listening on any other interface is an explicit
    ## choice, and `listen` accepts it only together with a
    ## `BridgeConfig.authCheck`.

type
  AuthCheck* = proc (req: Request): bool {.closure, gcsafe.}
    ## Decides whether one incoming HTTP request may be served. Called for
    ## every request, the WebSocket upgrade included, before anything else
    ## looks at it; `false` answers `403 Forbidden`, so a rejected upgrade is
    ## never switched to WebSocket and receives no `hello` and no frames.
    ## This library implements no check of its own: the deployment that
    ## embeds the bridge supplies whichever one it needs.

  NonLoopbackBindError* = object of CatchableError
    ## Raised by `listen` (and so by `serve`) when `BridgeConfig.address` is
    ## not a loopback address and no `BridgeConfig.authCheck` is configured.
    ## Raised before any socket is created.

  InvalidOriginError* = object of ValueError
    ## Raised by `listen` (and so by `serve`) when an entry of
    ## `BridgeConfig.allowedOrigins` is not an origin (`normalizeOrigin`
    ## returns "" for it). Raised before any socket is created.

  ElementTreeProvider* = ref object
    ## RS-M11: polymorphic handle the bridge consults to emit
    ## element-tree manifests. The bridge calls `buildImpl` on
    ## connect (right after `hello`, before the first F packet) and
    ## again on every subsequent frame tick. The provider returns the
    ## current manifest; the bridge compares against the per-
    ## connection cache and emits an M packet only when the (id,
    ## bounds) set has changed.
    ##
    ## Cadence policy lives on the bridge side, not the provider, so
    ## a single provider can be observed by multiple concurrent
    ## clients without colliding state. The provider stays a pure
    ## "current value" handle.
    buildImpl*: proc(): ElementTreeManifest {.closure, gcsafe.}

  BridgeConfig* = object
    port*: Port
      ## `Port(0)` asks the kernel for an ephemeral port; `boundPort` reports
      ## it after `listen`.
    address*: string = DefaultAddress
      ## The interface to bind: loopback (`DefaultAddress`) unless the caller
      ## sets it. Any address `isLoopbackAddress` rejects (`""` and
      ## `"0.0.0.0"` mean every IPv4 interface, `"::"` every IPv6 one)
      ## requires `authCheck`; without one `listen` raises
      ## `NonLoopbackBindError`. An IPv6 literal is bound as IPv6. The
      ## default applies to object construction and `default(T)`; a bare
      ## `var cfg: T` is zero-initialised to `""` and is therefore refused,
      ## never bound to every interface.
    authCheck*: AuthCheck
      ## The place where a deployment plugs in its own authentication check;
      ## see `AuthCheck`. `nil` (the default) admits every request, which is
      ## accepted only on a loopback address.
    allowedOrigins*: seq[string]
      ## The pages, besides the bridge's own, that may open its WebSocket. A
      ## browser names the page that opens a WebSocket in the handshake's
      ## `Origin` header, and a handshake is not held to the same-origin
      ## policy, so the bridge refuses (`403 Forbidden`, before the `101`: no
      ## `hello`, no frames) every upgrade from a page it was not started
      ## for. It is always started for its own page, the one it serves from
      ## `staticDir`, at the address and port it is bound to
      ## (`http://127.0.0.1:<port>` and `http://localhost:<port>` on the
      ## default address; `admittedOrigins` lists them after `listen`). A
      ## program that shows the stream on a page served from anywhere else,
      ## an editor that proxies it for instance, names that page's origin
      ## here as the browser sends it, `scheme://host[:port]`
      ## (`"http://localhost:8091"`). `listen` raises `InvalidOriginError`
      ## for an entry that is not an origin. A client that sends no `Origin`
      ## is not a browser page, and the check does not apply to it: the
      ## loopback default and `authCheck` are what bound such clients.
    staticDir*: string
    backend*: string
    frameIntervalMs*: int
    maxFrames*: int           ## 0 = unlimited
    inputSink*: AnyInputSink
      ## RS-M2: broadened from RS-M1's concrete `BufferedInputSink`
      ## to the closure-backed `AnyInputSink` wrapper defined in
      ## `event_dispatch.nim`. RS-M1 callers wrap their buffered sink
      ## via `.toAny()`; RS-M2 adapter callers wrap their
      ## `GpuiInputSink` (or future per-back-end sink) the same way.
    frameSource*: AnyFrameSource
      ## RS-M2: broadened from the concrete `StubFrameSource` to the
      ## closure-backed `AnyFrameSource` wrapper. Adapter authors
      ## construct an `AnyFrameSource` once (see
      ## `adapters/gpui_adapter.nim` for the canonical example) and
      ## drop it in here; the bridge dispatches `renderFrame` /
      ## `close` polymorphically via the wrapper's two closures.
      ## See `frame_source.nim`'s module docstring for the design
      ## rationale (closure dispatch vs. concept-typed field vs.
      ## inheritance).
    elementTree*: ElementTreeProvider
      ## RS-M11: optional element-tree manifest producer. Nil for
      ## launchers that don't advertise the `elementTree` capability;
      ## non-nil for the TUI launcher (and future native-backend
      ## launchers under RS-M11b/c). When set, the bridge advertises
      ## `capabilities.elementTree = true` in the `hello` packet and
      ## emits manifest M packets on connect + on change.
    streamElementTreeDelta*: bool
      ## ETS-M2: when true, the bridge advertises the
      ## ``e/element-tree`` transport in the hello capability bag
      ## and — provided the browser's hello-accept M packet echoes
      ## that token back — switches the per-tick manifest emission
      ## from the legacy ``element-tree`` full body to the new
      ## ``element-tree-delta`` sub-kind defined in
      ## ``element_tree_delta.nim``. Defaults to ``true`` when the
      ## bridge is compiled with ``-d:withElementTreeDelta`` (the
      ## dormant-code-on-loss gate per the audit's § 7.1 design);
      ## otherwise ``false``, in which case the launcher emits the
      ## legacy body unconditionally and the wire shape is
      ## bit-for-bit identical to the pre-ETS-M2 path.
    capturePath*: string
      ## EPP-M4: optional self-describing capture-path identifier the
      ## bridge surfaces in the ``hello`` capability bag. The Cocoa
      ## launcher sets ``"metal"`` when ``MTLCreateSystemDefaultDevice``
      ## succeeds at boot and ``"appkit"`` for the
      ## ``cacheDisplayInRect:toBitmapImageRep:`` fallback; other
      ## launchers leave it empty and the field is omitted from the
      ## hello JSON. The browser-side e2e test asserts that a Cocoa
      ## launcher in a Metal-capable env advertises
      ## ``capabilities.cocoaCapturePath == "metal"``.
    frameSourceTag*: string
      ## PSZ-M3 note 20: optional frame-source label the bridge surfaces
      ## in the ``hello`` capability bag as ``capabilities.frameSource``.
      ## ``"synthetic"`` means every frame is the tree-derived raster
      ## (not the native renderer's output), so the editor can label the
      ## preview. Empty omits the field, which the editor reads as "not
      ## declared synthetic".
    encoder*: EncoderKind
      ## EPP-M5: which encoder the per-frame render loop should run.
      ## ``ekRawRgba`` (default) keeps the EPP-M4-and-prior F-packet
      ## path; ``ekH264`` activates the VideoToolbox encoder and emits
      ## V packets per ``packet_video.nim``. Launchers select via
      ## ``selectEncoderKind(ekH264)`` which automatically degrades to
      ## ``ekRawRgba`` on hosts without VideoToolbox.
    encoderHandle*: H264EncoderHandle
      ## EPP-M5: live encoder instance when ``encoder == ekH264``.
      ## Set by the launcher; the bridge re-creates it on resize (the
      ## VTCompressionSession is dimension-bound). Nil when the
      ## launcher selected ``ekRawRgba`` or the host lacks the
      ## hardware encoder.
    encoderWebpCompressionLevel*: int
      ## ELT-M8: libwebp ``-compression_level`` knob (1..6, default
      ## 0 → resolved to ``DefaultWebPCompressionLevel``=3 per the
      ## ELT-M7 recommendation). The bench used 6 (~1 s / frame); 3
      ## still produces lossless output and lands inside the 16 ms
      ## 60 FPS budget at laptop viewports. Ignored when the launcher
      ## selected anything other than ``ekWebP``.

  TransportSelection* = enum
    ## ELT-M8 per-frame transport selection. The bridge picks a
    ## transport on each render tick based on the frame's
    ## change-score (cheap N=16 random-pixel L1 sample against the
    ## previous frame) and the launcher's encoder configuration:
    ##
    ## * ``tsFirstFrame`` — always emit F (raw RGBA) so the browser
    ##   canvas seeds without any codec configure delay.
    ## * ``tsWebP`` — full-frame WebP path (ELT-M8). Used for the
    ##   first WebP-eligible frame on a connection (no cached prev
    ##   frame to diff against) and any frame the selector flags as
    ##   "too much change for the diff path" but still inside the
    ##   static-UI threshold.
    ## * ``tsWebPDiff`` — ELT-M9 diff-region WebP path. The selector
    ##   computes ``computeDiffRegions(prev, curr)`` and emits a
    ##   single W-diff packet whose payload is the per-rect VP8L
    ##   list. Zero rectangles → header-only heartbeat. The "drag a
    ##   window across the screen" 50%-coverage fallback the
    ##   region encoder already returns is detected here and re-routed
    ##   to the full-frame W path (or V if H.264 is up).
    ## * ``tsH264`` — frame change-score above threshold (animation,
    ##   scroll); the V path's per-frame sub-millisecond decode wins.
    ## * ``tsRawRgba`` — fallback when neither codec path is available
    ##   for this connection.
    tsFirstFrame
    tsWebP
    tsWebPDiff
    tsH264
    tsRawRgba

  Server* = ref object
    cfg*: BridgeConfig
    httpServer*: AsyncHttpServer
    listening: bool
    admitted: seq[string]
      ## `admittedOrigins`: set by `listen`, read by every upgrade.

# ---------------------------------------------------------------------------
# Handshake helpers
# ---------------------------------------------------------------------------

proc computeAcceptKey*(clientKey: string): string =
  ## RFC 6455 §1.3: SHA-1(clientKey ++ guid), base64-encoded.
  let combined = clientKey & WebSocketGuid
  {.push warning[Deprecated]: off.}
  let digest = sha1Mod.secureHash(combined)
  let bytes = sha1Mod.Sha1Digest(digest)
  {.pop.}
  var raw = newString(20)
  for i in 0 ..< 20: raw[i] = char(bytes[i])
  encode(raw)

proc readHeader(headers: HttpHeaders; key: string): string =
  if headers.hasKey(key):
    result = $headers[key]
  else:
    result = ""

# ---------------------------------------------------------------------------
# Hello builder
# ---------------------------------------------------------------------------

proc buildHelloJson*(backend: string; width, height: int;
                     elementTree: bool = false;
                     capturePath: string = "";
                     encoder: EncoderKind = ekRawRgba;
                     codecId: string = "";
                     webpAvailable: bool = false;
                     elementTreeDelta: bool = false;
                     frameSourceTag: string = ""): string =
  ## Build the JSON body for the mandatory first M packet. RS-M0
  ## locks the schema:
  ##   { type: "hello", protocolVersion: 1, backend, capabilities,
  ##     initialSize }
  ##
  ## RS-M11 adds the additive `elementTree` capability bit. The flag
  ## is false by default so existing launchers compile unchanged;
  ## launchers that emit element-tree manifests (TUI today; GPUI /
  ## Freya / Cocoa / Android under RS-M11b/c) pass `true` to advertise
  ## the capability.
  ##
  ## EPP-M4 adds the optional ``capturePath`` capability — the Cocoa
  ## launcher advertises ``"metal"`` (CARenderer + MTLTexture readback)
  ## or ``"appkit"`` (``cacheDisplayInRect:toBitmapImageRep:`` fallback)
  ## so the browser-side test harness can verify which path produced
  ## the captured frames. Empty string omits the field for launchers
  ## that don't differentiate.
  var caps = newJObject()
  caps["diffRegions"] = newJBool(true)    # RS-M3 advertises diff support
  caps["screenshot"] = newJBool(false)    # stub backend has none
  caps["hotReload"] = newJBool(false)
  caps["elementTree"] = newJBool(elementTree)
  # EPP-M7 added ``keyboard`` as the canonical browser-emitted form
  # (the legacy ``key`` kind stays advertised but is not emitted by
  # any JS sender today — see EPP-M1 audit § 4.5).
  caps["inputKinds"] = %* ["key", "mouse", "scroll", "resize", "focus",
                           "keyboard"]
  if capturePath.len > 0:
    caps["cocoaCapturePath"] = newJString(capturePath)
  # PSZ-M3 note 20: the frame-source label. The editor shows a "synthetic
  # preview" note when it reads ``"synthetic"``; the field is omitted for
  # launchers that do not declare one.
  if frameSourceTag.len > 0:
    caps["frameSource"] = newJString(frameSourceTag)
  # EPP-M5: advertise the encoder kind in the hello capability bag so
  # the EPP-M6 browser-side decoder can pick the right WebCodecs
  # ``VideoDecoder`` config (or skip configuring one altogether when
  # the raw-RGBA path is in force). ``transports`` is the audit-
  # recommended array form (§ 2.4 #2) — when the launcher carries a
  # live VideoToolbox encoder both transports are listed; when it
  # only has raw RGBA only the raw kind is listed.
  var transports = newJArray()
  discard webpAvailable  # quieten unused-param warning when ekWebP path is hit
  # ETS-M2: when the launcher booted with -d:withElementTreeDelta
  # (which propagates as ``elementTreeDelta = true`` through this
  # builder), advertise the ``e/element-tree`` transport so the
  # browser-side hello-accept reply can pin it. Token format mirrors
  # ``v/avc1`` / ``w/webp`` / ``f/rgba``: a one-letter family prefix
  # + a slash + the subkind.
  if elementTreeDelta:
    transports.add newJString(ElementTreeTransportToken)
  case encoder
  of ekWebP:
    # ELT-M8: when the launcher's primary encoder is ekWebP, the
    # per-frame transport selector may still ship V or F packets
    # for individual frames (V for animation, F for the seeding
    # first frame). Advertise everything we can produce so the
    # browser's accept-list reply can pin its preferences against a
    # complete view of the launcher's capability surface.
    transports.add newJString("w/" & encoderKindName(ekWebP))
    if isHardwareEncoderAvailable():
      transports.add newJString("v/" & encoderKindName(ekH264))
    transports.add newJString("f/" & encoderKindName(ekRawRgba))
  of ekH264:
    # EPP-M5 wire-format contract: ``--encoder h264`` advertises
    # exactly v/avc1 + f/raw_rgba. ELT-M8 does NOT add w/webp here
    # because the H.264 launcher's frame loop unconditionally emits
    # V packets — opting into W requires booting the launcher with
    # ``--encoder webp`` so the editor's accept list sees the W
    # advertisement on the wire and the launcher's render loop is
    # actually wired through the per-frame transport selector.
    transports.add newJString("v/" & encoderKindName(ekH264))
    transports.add newJString("f/" & encoderKindName(ekRawRgba))
  of ekRawRgba:
    transports.add newJString("f/" & encoderKindName(ekRawRgba))
  caps["transports"] = transports
  caps["encoder"] = newJString(encoderKindName(encoder))
  if codecId.len > 0:
    caps["videoCodecId"] = newJString(codecId)
  var size = newJObject()
  size["width"] = newJInt(width)
  size["height"] = newJInt(height)
  var root = newJObject()
  root["type"] = newJString("hello")
  root["protocolVersion"] = newJInt(ProtocolVersion)
  root["backend"] = newJString(backend)
  root["capabilities"] = caps
  root["initialSize"] = size
  result = $root

# ---------------------------------------------------------------------------
# WebSocket I/O
# ---------------------------------------------------------------------------

proc sendBinary(client: AsyncSocket; payload: seq[byte]) {.async.} =
  let frame = encodeWsBinaryFrame(bytesToString(payload))
  await client.send(frame)

proc sendClose(client: AsyncSocket; code: uint16;
               reason: string = "") {.async.} =
  try:
    await client.send(encodeWsCloseFrame(code, reason))
  except CatchableError:
    discard
  try: client.close() except CatchableError: discard

const
  rendererFellBackCloseCode* = 4001'u16
    ## PSZ-M3 note 22: the WebSocket close code (RFC 6455 private range) for a
    ## connection whose frame source changed its label after the hello: the
    ## launcher's renderer fell back (a headless error on macOS, or any later
    ## change of source). The editor reads this code and shows "GPUI preview
    ## unavailable: renderer fell back" instead of a stale or blank frame. The
    ## editor's copy of the value is `rendererFellBackCloseCode` in
    ## isonim `src/isonim/editor/streaming_preview.nim`.
  rendererFellBackReason* = "renderer fell back: frame source changed after hello"
    ## The close reason sent with `rendererFellBackCloseCode`.

# ---------------------------------------------------------------------------
# Per-connection loop
# ---------------------------------------------------------------------------

type
  ConnectionState = ref object
    helloSent: bool
    closed: bool
    closeInFlight: Future[void]
      ## The Close frame this side is sending to fail the connection
      ## (`failConnection`), or nil. ``closed`` is set before that frame is
      ## written, so the other half of the connection can see ``closed`` and
      ## return while the frame is still queued; ``bridgeOnce`` awaits this
      ## future before it closes the socket, or the frame would be lost.
    announcedFrameSource: string
      ## PSZ-M3 note 22: the frame-source label the hello declared. A later
      ## frame whose label differs fails the connection (see `frameLoop`).
    trackFrameSource: bool
      ## PSZ-M3 note 22: true when the source can report the label of each
      ## frame it sends (`currentFrameSourceLabelImpl`), so the check runs.
    lastSentFrame: Option[Frame]
      ## RS-M3: per-connection snapshot of the last full RGBA frame
      ## actually shipped to this client. The diff-region encoder
      ## compares against this on the next tick; `none` means the
      ## next frame must be sent in full (e.g. first frame on the
      ## connection, or after a size change invalidates the cache).
    elementTreeKey: string
      ## RS-M11: hash key of the last manifest emitted on this
      ## connection. Empty string means "no manifest sent yet"; the
      ## bridge always emits the first manifest after `hello` and
      ## before the first F packet.
    prevElementTree: Option[ElementTreeManifest]
      ## ETS-M2: per-connection snapshot of the last manifest the
      ## bridge actually shipped to this client. Reused as the
      ## `prev` input to ``computeElementTreeDelta`` when the
      ## delta-stream gate is open. Distinct from `elementTreeKey`
      ## (which is the dedup hash); the manifest itself is required
      ## because the per-element diff needs the prev tuples in full.
    elementSeq: uint32
      ## ETS-M2: monotonic per-connection delta sequence counter.
      ## Incremented on every emitted ``element-tree-delta`` M
      ## packet so the browser can detect dropped deltas and
      ## request a fresh snapshot. The seed manifest (which still
      ## ships as the legacy ``element-tree`` body) doesn't bump
      ## the counter — the first delta on the connection ships as
      ## ``seq = 1``.
    elementTreeDeltaAccepted: bool
      ## ETS-M2: flipped to true when the browser's hello-accept
      ## M packet includes ``e/element-tree`` in its accept list.
      ## Until then the bridge stays on the legacy full-manifest
      ## emission path, preserving backward compatibility for
      ## consumers that don't recognise the new sub-kind.
    h264Encoder: H264EncoderHandle
      ## EPP-M5: per-connection mutable encoder handle. Seeded from
      ## ``BridgeConfig.encoderHandle`` on connect; mutated in place
      ## across resizes (the VTCompressionSession is dimension-bound).
      ## Per-connection scope matches the audit § 7.4 cadence: a
      ## single ``BridgeConfig`` shared across multiple concurrent
      ## browser clients still gets one independent encoder per
      ## browser, with no race on the session state.
    when defined(withCodecWebP):
      webpEncoder: WebPEncoderHandle
        ## ELT-M8: per-connection WebP encoder handle. Lazily
        ## constructed on the first frame the per-frame selector
        ## decides to ship as W; resized in place across viewport
        ## changes (the WebP encoder is stateless, so resize is O(1)
        ## and never tears the session down).
    framesSent: int
      ## ELT-M8: count of frames emitted on this connection. The
      ## per-frame transport selector forces the first frame to F
      ## (raw RGBA) so the browser canvas size seeds without paying
      ## any decoder-configure round-trip.
    prevFrameSample: seq[byte]
      ## ELT-M8: 16-pixel sample (64 bytes RGBA) cached from the
      ## previous frame at deterministic stride-based coordinates.
      ## The change-score sampler reads the current frame at the
      ## same coordinates and computes the L1 distance — cheap
      ## (1 KB worth of arithmetic) and proportional to the visible
      ## change. Empty until the first frame is captured.
    prevWebpFullFrame: Option[Frame]
      ## ELT-M9: per-connection snapshot of the last full RGBA frame
      ## the W (or W-diff) path actually shipped, used as the prev
      ## input to ``computeDiffRegions`` on the next tick. Distinct
      ## from ``lastSentFrame`` (which is the F-packet diff cache so
      ## the F path stays correct across ELT-M8's per-frame transport
      ## flips); ELT-M9 needs its own snapshot because the W path
      ## intentionally does NOT touch ``lastSentFrame`` (caching the
      ## current frame there would corrupt the F-packet diff cache
      ## if the selector flipped back to F next tick).

proc manifestKey(m: ElementTreeManifest): string =
  ## Stable hash key over the (id, kind, bounds) tuples of the
  ## manifest's elements plus the surface dimensions. The bridge
  ## compares this against `ConnectionState.elementTreeKey` and emits
  ## only on change (RS-M11 cadence rule).
  ##
  ## ETS-M2 Part A: `kind` is included in the hash so launchers that
  ## recategorise a node (e.g. ``row -> row-completed`` on completion
  ## flip) cause a manifest re-emit. Pre-ETS-M2 the hash excluded
  ## `kind` and such mutations were silently dropped, leaving the
  ## browser-side overlay paint stale styling for affordance-coloured
  ## nodes (comment-mode selection outline reads `kind` directly per
  ## the ETS-M1 audit § 2). Bounds / id only changes still produce
  ## emissions exactly as before — the hash is additive.
  result = $m.surfaceWidth & 'x' & $m.surfaceHeight & '|'
  for e in m.elements:
    result.add e.id
    result.add ':'
    result.add e.kind
    result.add ':'
    result.add $e.bounds.x
    result.add ','
    result.add $e.bounds.y
    result.add ','
    result.add $e.bounds.w
    result.add ','
    result.add $e.bounds.h
    result.add ';'

proc sendHello(client: AsyncSocket; cfg: BridgeConfig;
               state: ConnectionState) {.async.} =
  let codecId =
    if cfg.encoder == ekH264 and state.h264Encoder != nil:
      state.h264Encoder.codecId
    else: ""
  when defined(withCodecWebP):
    let webpAvail = isWebPEncoderAvailable()
  else:
    let webpAvail = false
  # PSZ-M3 note 21: a source that labels its own frames wins over the
  # static tag, so the hello never declares a label for frames not sent.
  let frameSourceTag =
    if cfg.frameSource.frameSourceLabelImpl != nil:
      cfg.frameSource.frameSourceLabelImpl()
    else:
      cfg.frameSourceTag
  # PSZ-M3 note 22: remember what the hello declared, so the frame loop can
  # tell a later change of source from the one the editor was told about.
  state.announcedFrameSource = frameSourceTag
  # Both closures are needed: the hello's label must come from the same source
  # as the per-frame label, or a change would be reported against a tag the
  # source never declared (frame_source.nim, `currentFrameSourceLabelImpl`).
  state.trackFrameSource = cfg.frameSource.currentFrameSourceLabelImpl != nil and
                           cfg.frameSource.frameSourceLabelImpl != nil
  let body = buildHelloJson(cfg.backend,
                            cfg.frameSource.width,
                            cfg.frameSource.height,
                            elementTree = cfg.elementTree != nil,
                            capturePath = cfg.capturePath,
                            frameSourceTag = frameSourceTag,
                            encoder = cfg.encoder,
                            codecId = codecId,
                            webpAvailable = webpAvail,
                            elementTreeDelta = cfg.streamElementTreeDelta)
  let meta = MetaPacket(json: body)
  await sendBinary(client, encodeMeta(meta))
  state.helloSent = true

proc sendElementTreeIfChanged(client: AsyncSocket; cfg: BridgeConfig;
                              state: ConnectionState;
                              force: bool = false) {.async.} =
  ## RS-M11 cadence: emit an `element-tree` M packet when (a) we
  ## haven't yet sent one on this connection (force=true on first
  ## emission), or (b) the (id, kind, bounds) set has changed since
  ## the last emission. Idle frames produce identical manifests and
  ## therefore NO emission — that is the headline cadence invariant.
  ##
  ## ETS-M2: when the bridge was built with the delta gate on
  ## (`cfg.streamElementTreeDelta`) AND the browser advertised the
  ## ``e/element-tree`` transport in its hello-accept reply AND the
  ## bridge has already shipped at least one full manifest on this
  ## connection (so the browser has something to diff against), the
  ## per-tick re-emit ships the new ``element-tree-delta``
  ## M-subtype carrying only the per-element ops. The seed manifest
  ## still ships in the legacy ``element-tree`` body so a connection
  ## that goes "delta path immediately on hello" never happens — the
  ## browser always sees one full snapshot before any delta.
  if cfg.elementTree == nil: return
  let manifest = cfg.elementTree.buildImpl()
  let key = manifestKey(manifest)
  if not force and key == state.elementTreeKey: return
  let useDelta = cfg.streamElementTreeDelta and
                 state.elementTreeDeltaAccepted and
                 state.prevElementTree.isSome
  if useDelta:
    let prev = state.prevElementTree.get
    let ops = computeElementTreeDelta(prev, manifest)
    # ``ops`` can legitimately be empty when manifestKey decides
    # something changed but the per-field comparison in
    # ``computeElementTreeDelta`` finds no surviving differences
    # (e.g. surface dimensions changed alone). In that edge case
    # we still emit a heartbeat-style packet with seq bumped so
    # the browser's drop-detection counter stays aligned.
    inc state.elementSeq
    let meta = encodeElementTreeDeltaMeta(ops, state.elementSeq)
    try:
      await sendBinary(client, encodeMeta(meta))
      state.elementTreeKey = key
      state.prevElementTree = some(manifest)
    except OSError, IOError:
      discard
  else:
    let meta = encodeElementTreeMeta(manifest)
    try:
      await sendBinary(client, encodeMeta(meta))
      state.elementTreeKey = key
      state.prevElementTree = some(manifest)
    except OSError, IOError:
      discard

const
  WebPChangeScoreThreshold* = 8
    ## ELT-M8 per-frame transport-selection threshold. The change-
    ## score sampler returns the mean L1 distance across 16 fixed
    ## RGB triples (alpha excluded) between the current and previous
    ## frames. At threshold 8, sub-LSB sub-pixel motion (text
    ## anti-aliasing jitter) STAYS on the W path while genuine motion
    ## (a window dragged across the surface, a scroll) flips to V.
    ##
    ## Tuning rationale: on a fully-static frame the score is 0
    ## (W); on a frame with a single 16x16 dirty rect's worth of
    ## change the score lands at ~3-5 (W). On a frame with a 30%
    ## moving region the score lands above 30 (V). 8 captures the
    ## headline targets the ELT-M8 brief calls out (90% of UI-settled
    ## frames pick W; 90% of "drag a window across the screen" picks V).

  WebPSampleStride = 16
    ## Number of (x, y) probe points (sqrt of total = 4 → 16 points
    ## arranged on a 4x4 grid). 64 RGBA bytes per frame is cheap
    ## enough to compute every frame without measurably touching
    ## the render budget.

proc samplePoints(width, height: int): seq[(int, int)] =
  ## Generate 16 deterministic sample coordinates on a 4x4 grid.
  ## Stride-based (not random) so the same grid is sampled across
  ## frames — change-score arithmetic is meaningful only when the
  ## coordinates match. Picking points away from frame corners
  ## (offset 1/8 inset from each edge) avoids fixed UI chrome
  ## (status bar borders, scroll bar tracks) skewing the score.
  result = newSeqOfCap[(int, int)](WebPSampleStride)
  if width <= 0 or height <= 0: return
  let xs = [width div 8, (width * 3) div 8,
            (width * 5) div 8, (width * 7) div 8]
  let ys = [height div 8, (height * 3) div 8,
            (height * 5) div 8, (height * 7) div 8]
  for y in ys:
    for x in xs:
      result.add (x, y)

proc captureFrameSample(frame: Frame): seq[byte] =
  ## Read the 16 sample triples (RGB only — alpha excluded; UI
  ## surfaces rarely vary in alpha and the channel adds noise to
  ## the score when the launcher writes premultiplied alpha).
  ## Returns a 48-byte buffer; empty when the frame isn't a full
  ## RGBA8888 raster (diff frames have no sampleable backing).
  result = @[]
  if frame.kind != fkFull: return
  if frame.pixels.len < frame.width * frame.height * 4: return
  let pts = samplePoints(frame.width, frame.height)
  result = newSeqOfCap[byte](pts.len * 3)
  for (x, y) in pts:
    let i = (y * frame.width + x) * 4
    if i + 2 < frame.pixels.len:
      result.add frame.pixels[i]
      result.add frame.pixels[i + 1]
      result.add frame.pixels[i + 2]

proc changeScore(prev, curr: seq[byte]): int =
  ## Mean L1 over the 48 sampled bytes (16 RGB triples). Returns 0
  ## when the previous sample is empty (first frame: treat the surface
  ## as just-changed so we don't pin the connection to W before we
  ## know it's settled).
  if prev.len == 0 or prev.len != curr.len: return 0
  var total = 0
  for i in 0 ..< prev.len:
    let d = int(curr[i]) - int(prev[i])
    total += (if d < 0: -d else: d)
  total div max(1, prev.len)

proc selectTransport(state: ConnectionState; curr: Frame;
                     cfg: BridgeConfig;
                     webpAvailable: bool): TransportSelection =
  ## ELT-M8 / ELT-M9: per-frame transport selection. See the
  ## ``TransportSelection`` enum doc-comment for the policy.
  ##
  ## ELT-M9 extension: when the W path wins AND the connection has a
  ## cached previous full-frame snapshot of identical dimensions, we
  ## prefer the diff-region variant — only changed rectangles ship.
  ## When the diff would cover >50% of the frame (the encoder's
  ## fallback policy) or the dimensions changed since the last W
  ## frame, we route back to the full-frame W path.
  if state.framesSent == 0:
    return tsFirstFrame
  if curr.kind != fkFull:
    # Diff frames the frame source produced directly can only ship
    # as F — they're already rect-based but in the F-packet shape.
    return tsRawRgba
  let sample = captureFrameSample(curr)
  let score = changeScore(state.prevFrameSample, sample)
  let h264Ok = (state.h264Encoder != nil)
  when defined(withCodecWebP):
    let webpOk = webpAvailable and (state.webpEncoder != nil or
      cfg.encoder == ekWebP or h264Ok)
  else:
    let webpOk = false
  if score < WebPChangeScoreThreshold and webpOk:
    # ELT-M9: prefer the diff-region variant when we have a cached
    # prev-frame snapshot of the same dimensions. The frame loop will
    # call ``computeDiffRegions`` and downshift to ``tsWebP`` if the
    # diff turns out to cover >50% of the frame (the encoder's
    # full-frame fallback signal).
    if state.prevWebpFullFrame.isSome:
      let prev = state.prevWebpFullFrame.get
      if prev.width == curr.width and prev.height == curr.height:
        return tsWebPDiff
    tsWebP
  elif h264Ok:
    tsH264
  elif webpOk:
    tsWebP
  else:
    tsRawRgba

proc buildOutgoingFrame(curr: Frame; state: ConnectionState): Frame =
  ## RS-M3 outgoing-frame policy:
  ##
  ##   - First frame on a connection (no `lastSentFrame`): emit as
  ##     full RGBA. The client has nothing to diff against.
  ##   - Resize mid-stream (dimensions differ from the cache): emit
  ##     as full and invalidate the cache. We never diff across a
  ##     size change.
  ##   - Otherwise: ask `computeDiffRegions` for the rectangle list.
  ##     Empty list → identical frame, but we still must ship
  ##     *something* every tick (the client uses the F packet as a
  ##     heartbeat); emit an empty diff F packet. Full-frame
  ##     fallback signaled by the encoder (one region == whole
  ##     frame) → emit as a non-diff full F packet, which saves the
  ##     per-rect header overhead.
  if state.lastSentFrame.isNone:
    return curr
  let prev = state.lastSentFrame.get
  if prev.width != curr.width or prev.height != curr.height:
    return curr
  let regions = computeDiffRegions(prev, curr)
  if regions.len == 0:
    return Frame(kind: fkDiff,
                 flags: FrameFlags(isDiff: true, isVideo: false),
                 width: curr.width, height: curr.height,
                 rects: @[])
  if isFullFrameRegion(regions, curr.width, curr.height):
    return curr
  return Frame(kind: fkDiff,
               flags: FrameFlags(isDiff: true, isVideo: false),
               width: curr.width, height: curr.height,
               rects: toDirtyRects(regions))

proc failConnection(client: AsyncSocket; state: ConnectionState;
                    code: uint16; reason: string) {.async.} =
  ## Fail the connection with a Close frame carrying `code`, the way
  ## RFC 6455 §7.1.7 describes: send the Close frame, then close the TCP
  ## connection (https://www.rfc-editor.org/rfc/rfc6455#section-7.1.7).
  ##
  ## ``state.closed`` is set first, so the other half of the connection
  ## stops sending: no data frame may follow a Close frame (RFC 6455
  ## §5.5.1). That half can then return before the Close frame is written,
  ## because a queued send completes only on a later turn of the event
  ## loop, and its return ends ``bridgeOnce``. The future recorded in
  ## ``state.closeInFlight`` is what ``bridgeOnce`` waits for before it
  ## closes the socket. Without it a loaded host, where the frame loop's
  ## timer has expired by the time the violation is read, closed the
  ## connection with no Close frame, and the client saw a bare end of
  ## stream instead of status 1002.
  state.closed = true
  let sending = sendClose(client, code, reason)
  state.closeInFlight = sending
  await sending

proc frameLoop(client: AsyncSocket; cfg: BridgeConfig;
               state: ConnectionState) {.async.} =
  ## Push the stub source's frames at the configured cadence until
  ## either side hangs up (or `maxFrames` is reached, for the tests).
  ##
  ## EPP-M5: when ``cfg.encoder == ekH264`` and a non-nil encoder
  ## handle is present, each render-frame is passed through the
  ## VideoToolbox encoder and the result is shipped as a V packet.
  ## A resize between ticks is detected by comparing the frame source's
  ## reported dimensions against the encoder's; on mismatch the
  ## encoder handle is re-created (VTCompressionSession is
  ## dimension-bound). This matches the audit § 7.4 "Encoder
  ## lifecycle on resize" recipe.
  ##
  ## EPP-M10 cadence fix: the post-frame sleep below subtracts the
  ## elapsed render+send time from ``frameIntervalMs`` so the wall-
  ## clock period is the requested period (~33 ms at 30 fps),
  ## not ``render + 33 ms``. The pre-EPP-M10 loop stacked the sleep
  ## on top of the render time, which surfaced as the EPP-M8 matrix's
  ## "Freya 62 ms median at Desktop" gap even after the Skia render
  ## itself dropped to 28 ms (the sleep was paying the full 33 ms cap
  ## regardless). Backwards-compatible: if a frame takes longer than
  ## the requested interval, the sleep clamps to a small minimum
  ## (1 ms) instead of going negative, which preserves yielding to
  ## the event loop for I/O dispatch.
  var sent = 0
  when defined(withCodecWebP):
    let webpAvail = isWebPEncoderAvailable()
  else:
    let webpAvail = false
  while not state.closed and not client.isClosed:
    if not state.helloSent:
      await sleepAsync(5)
      continue
    let tickStart = getMonoTime()
    # RS-M11: re-check the element-tree manifest each tick BEFORE
    # rendering the frame. If the (id, bounds) set has changed we
    # emit a fresh manifest; otherwise the cadence rule skips the
    # M packet so idle frame streams do not churn manifests.
    if cfg.elementTree != nil:
      await sendElementTreeIfChanged(client, cfg, state)
    # A source with no frame it can vouch for this tick raises
    # FrameNotReadyError: nothing is sent, and the next tick asks again
    # (the client keeps the last frame it received). The wait happens
    # after the `try`, as `await` cannot run inside an `except` branch
    # of an async proc.
    var curr: Frame
    var notReady = false
    try:
      curr = cfg.frameSource.renderFrame()
    except FrameNotReadyError:
      notReady = true
    if notReady:
      let skippedMs = int(inMilliseconds(getMonoTime() - tickStart))
      await sleepAsync(max(1, cfg.frameIntervalMs - skippedMs))
      continue

    # PSZ-M3 note 22: the source changed what it sends after the hello (a
    # renderer that fell back to the synthetic raster, on a headless error or
    # later). The editor was told the frames are of the declared source, so a
    # frame of another source must not reach it as if it were that source, and
    # the connection fails with a code the editor can name. The frame just
    # rendered is dropped, not sent.
    if state.trackFrameSource and
       cfg.frameSource.currentFrameSourceLabelImpl() != state.announcedFrameSource:
      await failConnection(client, state, rendererFellBackCloseCode,
                           rendererFellBackReason)
      return

    # ELT-M8: per-frame transport selection runs ONLY when the
    # launcher booted with ekWebP as its primary — the "opt into
    # the new per-frame selector" signal. The ekRawRgba launcher
    # stays on the F path unconditionally (EPP-M4 behaviour) and
    # the ekH264 launcher stays on the V path unconditionally
    # (EPP-M5 behaviour) so existing tests + connections that
    # explicitly negotiated those transports keep their wire shape
    # bit-for-bit. When a static-UI launcher running on ekWebP
    # detects motion the selector still hands off to V (when an
    # H.264 encoder is available) or F as the fallback.
    let selection =
      case cfg.encoder
      of ekRawRgba: tsRawRgba
      of ekH264:    tsH264
      of ekWebP:
        selectTransport(state, curr, cfg, webpAvail)

    case selection
    of tsRawRgba, tsFirstFrame:
      let outFrame = buildOutgoingFrame(curr, state)
      try:
        await sendBinary(client, encodeFrame(outFrame))
      except OSError, IOError:
        return
      # Cache the *current full frame* for the next tick's diff, not
      # the encoded outgoing frame (which may be a diff). Caching the
      # full frame keeps the diff path correct across multiple ticks.
      state.lastSentFrame = some(curr)
    of tsH264:
      # Resize-driven encoder re-init: VTCompressionSession is
      # dimension-bound, so a size change requires a fresh session.
      # The launcher's resizingSink already mutates the frame source's
      # reported (width, height); we detect that delta here and rebuild
      # the encoder before pushing the new-size frame through it.
      if state.h264Encoder != nil and
         (state.h264Encoder.width != curr.width or
          state.h264Encoder.height != curr.height):
        state.h264Encoder = resize(state.h264Encoder,
                                   curr.width, curr.height)
      var emitted = false
      if state.h264Encoder != nil and curr.kind == fkFull:
        try:
          let v = encode(state.h264Encoder, curr.pixels)
          await sendBinary(client, encodeVideoFrame(v))
          emitted = true
        except Defect:
          # Encoder failed (rare — e.g. session lost). Degrade to the
          # raw F-packet path for this frame so the client doesn't see
          # a wire stall, and try the encoder again next tick.
          discard
      if not emitted:
        try:
          await sendBinary(client, encodeFrame(curr))
        except OSError, IOError:
          return
      # No diff cache for the V path — every V packet is self-decodable
      # (GOP=1 keyframes).
      state.lastSentFrame = none(Frame)
    of tsWebP:
      when defined(withCodecWebP):
        # Lazy encoder construction on first W emission. WebP is
        # stateless so the handle is essentially a tiny config bag;
        # the cost of constructing one is bounded (a few hundred ns
        # for the field init + a $PATH lookup the first time).
        if state.webpEncoder == nil:
          let cl =
            if cfg.encoderWebpCompressionLevel > 0:
              cfg.encoderWebpCompressionLevel
            else: DefaultWebPCompressionLevel
          state.webpEncoder = newWebPEncoderHandle(
            curr.width, curr.height, compressionLevel = cl)
        # Resize is O(1) for WebP (no session lifecycle).
        if state.webpEncoder != nil and
           (state.webpEncoder.width != curr.width or
            state.webpEncoder.height != curr.height):
          state.webpEncoder = resize(state.webpEncoder,
                                      curr.width, curr.height)
        var emitted = false
        if state.webpEncoder != nil and curr.kind == fkFull:
          try:
            let w = encode(state.webpEncoder, curr.pixels)
            await sendBinary(client, encodeWebpFrame(w))
            emitted = true
          except IOError, Defect:
            # ffmpeg failure (binary disappeared mid-session, OOM,
            # etc.). Degrade to the F path for this frame so the
            # client doesn't see a wire stall and try W again next
            # tick. The synthesis report's "no frame is ever dropped
            # due to the codec choice" guarantee.
            discard
        if not emitted:
          try:
            await sendBinary(client, encodeFrame(curr))
          except OSError, IOError:
            return
        state.lastSentFrame = none(Frame)
        # ELT-M9: cache the current full frame so the next tick can
        # diff against it.
        if curr.kind == fkFull:
          state.prevWebpFullFrame = some(curr)
        else:
          state.prevWebpFullFrame = none(Frame)
      else:
        # WebP compiled out. Selector should never produce this
        # branch, but be defensive: fall through to F.
        try:
          await sendBinary(client, encodeFrame(curr))
        except OSError, IOError:
          return
        state.lastSentFrame = some(curr)
    of tsWebPDiff:
      when defined(withCodecWebP):
        # ELT-M9: diff-region WebP. We re-use the RS-M3
        # ``computeDiffRegions`` helper to identify changed rectangles
        # against the per-connection prev-frame cache, then encode
        # each region as its own VP8L RIFF and pack the list into a
        # single W-diff packet (flag bit 1 set).
        var fellBack = false
        if state.webpEncoder == nil:
          let cl =
            if cfg.encoderWebpCompressionLevel > 0:
              cfg.encoderWebpCompressionLevel
            else: DefaultWebPCompressionLevel
          state.webpEncoder = newWebPEncoderHandle(
            curr.width, curr.height, compressionLevel = cl)
        if state.webpEncoder != nil and
           (state.webpEncoder.width != curr.width or
            state.webpEncoder.height != curr.height):
          state.webpEncoder = resize(state.webpEncoder,
                                      curr.width, curr.height)
        # selectTransport already verified the prev snapshot exists
        # and matches dimensions; be defensive against races.
        if state.prevWebpFullFrame.isNone or
           state.webpEncoder == nil or
           curr.kind != fkFull:
          fellBack = true
        else:
          let prev = state.prevWebpFullFrame.get
          let regions = computeDiffRegions(prev, curr)
          if isFullFrameRegion(regions, curr.width, curr.height):
            # >50% coverage. Fall back to the full-frame W path —
            # encode the whole frame once and ship it as the
            # ELT-M8 single-RIFF W packet.
            try:
              let w = encode(state.webpEncoder, curr.pixels)
              await sendBinary(client, encodeWebpFrame(w))
            except IOError, Defect:
              fellBack = true
          else:
            # Encode each rectangle as its own RIFF. The rectangle's
            # RGBA payload was extracted by ``computeDiffRegions``;
            # we hand it through the WebP encoder via a transient
            # rect-sized handle so the encoder's pixel-count check
            # passes.
            var emittedRegions = newSeqOfCap[WebpDiffRegion](regions.len)
            var ok = true
            for r in regions:
              let rectEnc = newWebPEncoderHandle(
                r.w, r.h,
                compressionLevel = state.webpEncoder.compressionLevel)
              if rectEnc == nil:
                ok = false
                break
              try:
                let wf = encode(rectEnc, r.pixels)
                emittedRegions.add WebpDiffRegion(
                  x: r.x, y: r.y, w: r.w, h: r.h,
                  riffBytes: wf.riffBytes)
              except IOError, Defect:
                ok = false
                break
              finally:
                destroy(rectEnc)
            if ok:
              try:
                let packet = encodeWDiffPacket(
                  emittedRegions, curr.width, curr.height,
                  state.webpEncoder.codecId)
                await sendBinary(client, packet)
              except OSError, IOError:
                return
            else:
              fellBack = true
        if fellBack:
          # Diff path failed mid-frame — degrade to F so the wire
          # doesn't stall. Per ELT-M7's "no frame is ever dropped"
          # guarantee.
          try:
            await sendBinary(client, encodeFrame(curr))
          except OSError, IOError:
            return
        state.lastSentFrame = none(Frame)
        if curr.kind == fkFull:
          state.prevWebpFullFrame = some(curr)
        else:
          state.prevWebpFullFrame = none(Frame)
      else:
        # WebP compiled out. Selector should never produce this
        # branch (the gate is per-frame inside selectTransport), but
        # stay defensive: fall through to F.
        try:
          await sendBinary(client, encodeFrame(curr))
        except OSError, IOError:
          return
        state.lastSentFrame = some(curr)

    # ELT-M8: refresh the per-connection change-score baseline.
    state.prevFrameSample = captureFrameSample(curr)
    inc state.framesSent

    inc sent
    if cfg.maxFrames > 0 and sent >= cfg.maxFrames:
      return
    # EPP-M10 cadence: budget = requested frame interval. Sleep only
    # the residue so the wall-clock period matches the user's --fps
    # request even when the render itself takes most of the cap.
    let elapsedMs = int(inMilliseconds(getMonoTime() - tickStart))
    let residueMs = cfg.frameIntervalMs - elapsedMs
    await sleepAsync(max(1, residueMs))

proc handleInbound(client: AsyncSocket; cfg: BridgeConfig;
                   state: ConnectionState) {.async.} =
  ## Read WS frames from the client; dispatch I packets to the sink,
  ## treat any F packet from the client as a protocol violation.
  var dec = initWsFrameDecoder()
  let fd = AsyncFD(getFd(client))
  while not client.isClosed:
    var buf = newString(4096)
    var n = 0
    try:
      n = await asyncdispatch.recvInto(fd, addr buf[0], buf.len)
    except CatchableError:
      break
    if n <= 0: break
    dec.feed(buf[0 ..< n])
    while true:
      let msg = dec.popMessage()
      if not msg.complete: break
      if msg.opcode == wsOpClose:
        state.closed = true
        try: client.close() except CatchableError: discard
        return
      if msg.opcode == wsOpPing:
        try:
          await client.send(encodeWsFrame(wsOpPong, msg.payload))
        except CatchableError:
          discard
        continue
      if msg.opcode != wsOpBinary and msg.opcode != wsOpText:
        continue
      if msg.payload.len == 0:
        await failConnection(client, state, CloseProtocolError,
                             "empty packet")
        return
      let kind = char(msg.payload[0])
      let raw = stringToBytes(msg.payload)
      case kind
      of 'F':
        # Clients MUST NOT push F packets; RS-M0 § "Error handling".
        await failConnection(client, state, CloseProtocolError,
                             "client F packet")
        return
      of 'I':
        var ipkt: InputPacket
        try:
          ipkt = decodeInput(raw)
        except PacketProtocolError as e:
          await failConnection(client, state, CloseProtocolError, e.msg)
          return
        var ev: InputEvent
        try:
          ev = decodeInputEvent(ipkt)
        except PacketProtocolError as e:
          await failConnection(client, state, CloseProtocolError, e.msg)
          return
        if cfg.inputSink != nil:
          cfg.inputSink.submit(ev)
      of 'M':
        # Client-originated M packets are decoded for the hello-accept
        # transport selection (ETS-M2). Any decode failure still
        # counts as a protocol violation per RS-M0; unrecognised
        # subtypes are silently ignored.
        var mpkt: MetaPacket
        try:
          mpkt = decodeMeta(raw)
        except PacketProtocolError as e:
          await failConnection(client, state, CloseProtocolError, e.msg)
          return
        # ETS-M2: the browser's hello-accept reply may pin the
        # ``e/element-tree`` transport. When it does, the bridge
        # switches the per-tick manifest emission from the legacy
        # full body to the new ``element-tree-delta`` sub-kind on
        # the next change-detected emission. The flip is one-way
        # per connection; a subsequent hello-accept can't downgrade
        # because the browser-side cache only ever expands its
        # decoder set.
        if cfg.streamElementTreeDelta and
           not state.elementTreeDeltaAccepted and
           helloAcceptAcceptsElementTreeDelta(mpkt.json):
          state.elementTreeDeltaAccepted = true
      else:
        await failConnection(client, state, CloseProtocolError,
                             "unknown tag 0x" & toHex(uint8(kind), 2))
        return

proc bridgeOnce(client: AsyncSocket; cfg: BridgeConfig) {.async.} =
  let state = ConnectionState(helloSent: false, closed: false,
                              lastSentFrame: none(Frame),
                              elementTreeKey: "",
                              prevElementTree: none(ElementTreeManifest),
                              elementSeq: 0,
                              elementTreeDeltaAccepted: false,
                              h264Encoder: cfg.encoderHandle,
                              framesSent: 0,
                              prevFrameSample: @[],
                              prevWebpFullFrame: none(Frame))
  await sendHello(client, cfg, state)
  # RS-M11: the manifest MUST land before the first F packet so the
  # editor's canvas can hit-test the very first pixel-rendered frame.
  if cfg.elementTree != nil:
    await sendElementTreeIfChanged(client, cfg, state, force = true)
  let outFut = frameLoop(client, cfg, state)
  let inFut = handleInbound(client, cfg, state)
  await outFut or inFut
  state.closed = true
  # Whichever half returned first, a Close frame the other half queued
  # must reach the client before the socket closes (see `failConnection`).
  if not state.closeInFlight.isNil:
    await state.closeInFlight
  try: client.close() except CatchableError: discard

# ---------------------------------------------------------------------------
# Origin check
# ---------------------------------------------------------------------------

proc defaultPortOf(scheme: string): int =
  case scheme
  of "http", "ws": 80
  of "https", "wss": 443
  else: -1

proc normalizeOrigin*(origin: string): string =
  ## `origin` in the form a browser sends it in the `Origin` header
  ## (RFC 6454 §6.2): `scheme://host`, then `:port` unless the port is the
  ## scheme's default (80 for `http`, 443 for `https`), with scheme and host
  ## in lower case and an IPv6 host bracketed and in its shortest form.
  ## Surrounding white space and one trailing `/` are dropped, so an origin
  ## copied from an address bar matches. Returns "" for anything that is not
  ## such an origin: `null` (an opaque origin, which no page can be started
  ## for), a path, query or fragment, user information, a wildcard, an empty
  ## host, an IPv6 address without brackets, or a port outside 1..65535.
  var s = origin.strip()
  if s.endsWith("/"):
    s.setLen(s.len - 1)
  let sep = s.find("://")
  if sep <= 0:
    return ""
  let scheme = s[0 ..< sep].toLowerAscii
  if scheme[0] notin {'a' .. 'z'}:
    return ""
  for c in scheme:
    if c notin {'a' .. 'z', '0' .. '9', '+', '-', '.'}:
      return ""
  let authority = s[sep + 3 .. ^1]
  for c in authority:
    # A host name, an IP literal and a port: no `/`, `?`, `#`, `@`, `%`,
    # `*`, white space, control or non-ASCII character can be part of one.
    if c notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '.', '_', ':', '[',
                ']'}:
      return ""
  var host, portText: string
  if authority.startsWith("["):
    let bracket = authority.find(']')
    if bracket < 0:
      return ""
    let literal = authority[1 ..< bracket]
    if not isIpAddress(literal):
      return ""
    let ip = parseIpAddress(literal)
    if ip.family != IpAddressFamily.IPv6:
      return ""
    host = "[" & $ip & "]"
    let rest = authority[bracket + 1 .. ^1]
    if rest.len > 0:
      if rest[0] != ':':
        return ""
      portText = rest[1 .. ^1]
      if portText.len == 0:
        return ""
  else:
    let parts = authority.split(':')
    if parts.len > 2 or '[' in authority or ']' in authority:
      return ""
    host = parts[0].toLowerAscii
    if parts.len == 2:
      portText = parts[1]
      if portText.len == 0:
        return ""
  if host.len == 0:
    return ""
  result = scheme & "://" & host
  if portText.len > 0:
    if portText.len > 5:
      return ""
    for c in portText:
      if c notin {'0' .. '9'}:
        return ""
    let port = parseInt(portText)
    if port < 1 or port > 65535:
      return ""
    if port != defaultPortOf(scheme):
      result.add(":" & $port)

proc listedOrigins(cfg: BridgeConfig): seq[string] =
  ## `cfg.allowedOrigins` as `normalizeOrigin` gives them, without
  ## duplicates. Raises `InvalidOriginError` for an entry that is not an
  ## origin.
  for entry in cfg.allowedOrigins:
    let origin = normalizeOrigin(entry)
    if origin.len == 0:
      raise newException(InvalidOriginError,
        "not an origin: \"" & entry & "\" (an origin is " &
        "scheme://host[:port], such as http://localhost:8091)")
    if origin notin result:
      result.add(origin)

proc ownOrigins(boundAddress: string; port: Port): seq[string] =
  ## The origins of the bridge's own page: `http://` and each name under
  ## which a browser on this host reaches the socket bound to
  ## `boundAddress`:`port` (both read back from the socket). A loopback
  ## address is also reached as `localhost`, and an address of every
  ## interface (`0.0.0.0`, `::`) is reached on loopback. A page under any
  ## other name, a LAN address the wildcard also covers for instance, is
  ## admitted only when `allowedOrigins` names it.
  if not isIpAddress(boundAddress):
    return @[]
  let ip = parseIpAddress(boundAddress)
  var hosts: seq[string]
  case ip.family
  of IpAddressFamily.IPv4:
    if ip == parseIpAddress("0.0.0.0"):
      hosts = @["127.0.0.1", "localhost"]
    else:
      hosts = @[$ip]
      if ip == parseIpAddress("127.0.0.1"):
        hosts.add("localhost")
  of IpAddressFamily.IPv6:
    if ip == parseIpAddress("::"):
      hosts = @["[::1]", "localhost"]
    else:
      hosts = @["[" & $ip & "]"]
      if ip == parseIpAddress("::1"):
        hosts.add("localhost")
  for host in hosts:
    result.add(normalizeOrigin("http://" & host & ":" & $int(port)))

proc upgradeOriginAdmitted(req: Request; admitted: seq[string]): bool =
  ## Whether the page asking for this WebSocket upgrade may open it. A
  ## browser always sends `Origin` with a WebSocket handshake (RFC 6455
  ## §4.1, item 8), so a request without one does not come from a page and
  ## is not this check's to refuse. A request with one is admitted only when
  ## the header names exactly one origin and that origin is in `admitted`;
  ## two origins in one header, `null`, an empty or malformed value are
  ## refused.
  if not req.headers.hasKey("Origin"):
    return true
  let values = seq[string](req.headers["Origin"])
  if values.len != 1:
    return false
  let origin = normalizeOrigin(values[0])
  result = origin.len > 0 and origin in admitted

# ---------------------------------------------------------------------------
# HTTP entry point
# ---------------------------------------------------------------------------

proc serveStatic(req: Request; staticDir: string) {.async.} =
  var path = req.url.path
  if path == "/" or path == "":
    path = "/index.html"
  if "/.." in path or path.startsWith(".."):
    await req.respond(Http400, "bad path")
    return
  let full = staticDir / path[1 ..^ 1]
  if not fileExists(full):
    await req.respond(Http404, "not found: " & path)
    return
  let body = readFile(full)
  let mime =
    if path.endsWith(".html"): "text/html; charset=utf-8"
    elif path.endsWith(".js"): "application/javascript"
    elif path.endsWith(".css"): "text/css"
    else: "application/octet-stream"
  var headers = newHttpHeaders([("Content-Type", mime)])
  await req.respond(Http200, body, headers)

proc handleWebSocketUpgrade(req: Request; cfg: BridgeConfig) {.async.} =
  let key = readHeader(req.headers, "Sec-WebSocket-Key")
  if key.len == 0:
    await req.respond(Http400, "missing Sec-WebSocket-Key")
    return
  let accept = computeAcceptKey(key.strip())
  let resp = "HTTP/1.1 101 Switching Protocols\r\n" &
             "Upgrade: websocket\r\n" &
             "Connection: Upgrade\r\n" &
             "Sec-WebSocket-Accept: " & accept & "\r\n\r\n"
  await req.client.send(resp)
  await bridgeOnce(req.client, cfg)

proc handler(req: Request; s: Server) {.async.} =
  # The authentication check comes first, ahead of the upgrade branch: a
  # rejected WebSocket upgrade gets a plain HTTP 403 and never reaches the
  # `101 Switching Protocols` reply, the `hello` packet or the frame loop.
  if s.cfg.authCheck != nil and not s.cfg.authCheck(req):
    await req.respond(Http403, "forbidden")
    return
  let upgrade = readHeader(req.headers, "Upgrade")
  if upgrade.toLowerAscii == "websocket":
    # So does the origin check: an upgrade from a page the bridge was not
    # started for gets a plain 403 as well, with no `101`, no `hello` and
    # no frames.
    if not upgradeOriginAdmitted(req, s.admitted):
      await req.respond(Http403, "forbidden: origin not allowed")
      return
    await handleWebSocketUpgrade(req, s.cfg)
  else:
    await serveStatic(req, s.cfg.staticDir)

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

proc isLoopbackAddress*(address: string): bool =
  ## Whether `address` names only the loopback interface: an IPv4 address in
  ## 127.0.0.0/8, the IPv6 address `::1`, or the name `localhost`. `""` (every
  ## interface), `0.0.0.0`, `::`, every other address and every other host
  ## name are not: a name other than `localhost` may resolve anywhere.
  if cmpIgnoreCase(address, "localhost") == 0:
    return true
  if not isIpAddress(address):
    return false
  let ip = parseIpAddress(address)
  case ip.family
  of IpAddressFamily.IPv4:
    result = ip.address_v4[0] == 127'u8
  of IpAddressFamily.IPv6:
    result = ip == parseIpAddress("::1")

proc bindDomain(address: string): Domain =
  ## `asynchttpserver.listen` binds IPv4 unless told otherwise, so an IPv6
  ## literal such as `::1` needs `AF_INET6` to be bindable at all.
  if isIpAddress(address) and
     parseIpAddress(address).family == IpAddressFamily.IPv6:
    AF_INET6
  else:
    AF_INET

proc describeAddress(address: string): string =
  if address.len == 0: "every interface (\"\")" else: address

proc requireBindAllowed*(cfg: BridgeConfig) =
  ## Raise `NonLoopbackBindError` unless `cfg` may be listened on: the
  ## address is loopback, or an `authCheck` is configured. `listen` calls
  ## it before creating the socket; a CLI can call it to fail early.
  if not isLoopbackAddress(cfg.address) and cfg.authCheck == nil:
    raise newException(NonLoopbackBindError,
      "refusing to listen on " & describeAddress(cfg.address) &
      ": listening on a non-loopback address requires an authentication " &
      "check (BridgeConfig.authCheck)")

proc newServer*(cfg: BridgeConfig): Server =
  Server(cfg: cfg, httpServer: newAsyncHttpServer(), listening: false)

proc boundPort*(s: Server): Port =
  ## The port actually bound, the only meaningful answer when `cfg.port` is
  ## 0. Before `listen` it reports the configured port.
  if not s.listening: s.cfg.port else: s.httpServer.getPort()

proc boundAddress*(s: Server): string =
  ## The address the listening socket is actually bound to, read back from
  ## the socket (`getsockname`), so it reports what the kernel did rather
  ## than what the config asked for. Before `listen` it reports
  ## `cfg.address`.
  if not s.listening:
    return s.cfg.address
  # `asynchttpserver` keeps its socket private and offers only `getPort`;
  # `privateAccess` reads the same socket that `getPort` reads.
  privateAccess(AsyncHttpServer)
  result = getLocalAddr(s.httpServer.socket)[0]

proc listen*(s: Server) =
  ## Bind and listen, without accepting anything yet, so a caller can read
  ## `boundPort` / `boundAddress` (and print them) before the first accept.
  ## Idempotent. Raises, before any socket exists, `NonLoopbackBindError`
  ## when `cfg.address` is not loopback and `cfg.authCheck` is nil, and
  ## `InvalidOriginError` when an entry of `cfg.allowedOrigins` is not an
  ## origin.
  if s.listening:
    return
  requireBindAllowed(s.cfg)
  let listed = listedOrigins(s.cfg)
  s.httpServer.listen(s.cfg.port, s.cfg.address, bindDomain(s.cfg.address))
  s.listening = true
  # The bridge's own origins come from the socket, not from the config: the
  # port is the one the kernel picked when `cfg.port` is 0.
  s.admitted = ownOrigins(s.boundAddress(), s.boundPort())
  for origin in listed:
    if origin notin s.admitted:
      s.admitted.add(origin)

proc admittedOrigins*(s: Server): seq[string] =
  ## The origins whose pages may open the WebSocket, as `normalizeOrigin`
  ## gives them: the bridge's own, from the address and port the socket is
  ## bound to, then `cfg.allowedOrigins`. Empty before `listen`.
  s.admitted

proc acceptLoop*(s: Server) {.async.} =
  ## Accept forever. `listen` must have been called.
  proc cb(req: Request) {.async.} =
    await handler(req, s)
  while true:
    await s.httpServer.acceptRequest(cb)

proc serve*(s: Server) {.async.} =
  ## `listen`, then `acceptLoop`. Run it with `waitFor`; a refused bind
  ## surfaces there as `NonLoopbackBindError`, an entry of
  ## `cfg.allowedOrigins` that is not an origin as `InvalidOriginError`.
  s.listen()
  await s.acceptLoop()

proc close*(s: Server) =
  ## Stop listening. Open bridged connections are owned by their own
  ## futures and are not touched here. A connection still open admits no
  ## upgrade from a page after this (`admittedOrigins` is empty again).
  if s.listening:
    s.httpServer.close()
    s.listening = false
    s.admitted.setLen(0)

proc port*(s: Server): Port = s.cfg.port
