## FUH-M5 — libwebp FFI binding for in-process WebP-lossless encoding.
##
## Mirrors the EPP-M5 ``capture_videotoolbox.nim`` shape: opaque
## handle (here, a stack-allocated config + heap-allocated picture),
## RGBA-in / bytes-out, host-capability probe, transparent fallback
## via the caller when libwebp cannot be loaded. Replaces the ~133 ms
## ffmpeg subprocess spawn (FUH-M4 audit § 5) with a direct API call
## landing under the 16 ms 60 FPS budget at 1280×800 cl=3.
##
## Symbol surface lifted directly from
## ``/nix/store/.../libwebp-1.6.0/include/webp/encode.h`` per the
## FUH-M4 audit § 1.5. The encoder ABI version is 0x0210, shared
## between libwebp 1.5.0 and 1.6.0 (and any subsequent ABI-stable
## release); the ``WebPConfigInitInternal`` / ``WebPPictureInitInternal``
## entry points refuse the call with return value 0 on mismatch
## (audit § 6.3) so a future ABI bump fails closed rather than
## silently corrupting bytes.
##
## Backend selection at the encoder facade is the caller's job —
## this module's responsibility is the FFI + a probe that says
## "this host can or cannot load libwebp". When libwebp is missing at
## run time the probe returns false and the facade falls back to the
## ffmpeg subprocess path (isonim-pm FUH-M5: "binding loaded →
## in-process path; otherwise subprocess").
##
## Why libwebp is loaded with ``std/dynlib``
## -----------------------------------------
##
## Nim binds every ``{.importc, dynlib: "...".}`` proc in the program's
## start-up code, before the first module-level statement runs, and a
## library it cannot load ends the process there with
## ``could not load: <name>``
## (https://nim-lang.org/docs/manual.html#foreign-function-interface-dynlib-pragma-for-import).
## An earlier version of this module declared its procs that way, so any
## binary that merely imported it — every bridge test, through
## ``webp_lossless_encoder`` → ``bridge`` — exited at start on a host
## without libwebp, and the subprocess fallback never ran. This module
## therefore declares no ``dynlib`` procs. It opens the library with
## ``loadLib`` and resolves each symbol with ``symAddr`` on first use
## (``isLibwebpAvailable`` or the first libwebp call), and caches the
## handle and the typed proc pointers. If the library or ANY symbol in
## ``LibwebpSymbols`` is missing, the candidate is closed again and the
## next one is tried; when none binds completely the module reports
## libwebp unavailable and keeps no handle. The public ``WebP*`` procs
## below are thin wrappers that raise ``LibwebpUnavailableError`` (a
## ``LibwebpEncodeError``, the facade's fallback trigger) in that case.
##
## Which library is loaded
## -----------------------
##
## Candidates are tried in this order, and the first that binds every
## symbol wins:
##
## 1. ``-d:isonimLibwebpPath=<path>``, when set, is the ONLY candidate.
##    It is an explicit, hermetic override for packagers, and the way
##    ``tests/test_webp_ffi_absent_library`` makes libwebp absent on any
##    host.
## 2. ``<libdir>/<soname>``, where ``<libdir>`` is what
##    ``pkg-config --variable=libdir libwebp`` printed at COMPILE time
##    (Linux and macOS targets). macOS's SIP strips ``DYLD_*`` from the
##    children of protected binaries, so the dev shell's
##    ``DYLD_FALLBACK_LIBRARY_PATH`` does not reach a test binary that
##    ``nim c -r`` or a shell starts; baking the absolute Nix-store path
##    is what makes the dev shell work there.
## 3. The bare soname (``libwebp.so.7``, ``libwebp.dylib``, or
##    ``libwebp.dll`` on Windows), resolved by the loader's search path
##    (``LD_LIBRARY_PATH``, the default dyld paths, the executable's
##    directory and ``PATH`` on Windows).
## 4. Well-known system install locations (Homebrew, Debian multiarch,
##    ``/usr/lib64``).
##
## Under ``repro build`` / ``repro test`` the compile edges run without
## the package's dev environment: reprobuild applies a recipe's
## ``devEnv:`` to the members of its ``test`` and ``bench`` collections
## only (reprobuild ``d9195463b``, first released in v0.2.25;
## reprobuild-pm ``spec/CLI/test.md`` § "The Dev Environment Of
## Run-Edges": "Compiles … keep the environment they had"). There the
## pkg-config probe finds nothing, candidate 2 is absent, and libwebp is
## found at run time through candidate 3, on the loader path the
## run-edge's dev environment provides. A run-edge that gets no such
## environment (a reprobuild before v0.2.25, or Windows, whose
## ``devEnv:`` arm is empty) runs with the subprocess fallback, or with
## no WebP encoder at all when ffmpeg is absent too.

import std/[dynlib, strutils]

const
  WEBP_ENCODER_ABI_VERSION* = 0x0210'i32
    ## Matches libwebp 1.5.0 / 1.6.0; passed to the *Internal init
    ## entry points.
  WEBP_PRESET_DEFAULT* = 0'i32
    ## ``WebPPreset`` value used by the inline ``WebPConfigInit``.
  WEBP_MAX_DIMENSION* = 16383
    ## Per the encode.h ``WEBP_MAX_DIMENSION`` macro; callers that
    ## attempt to encode beyond this raise upstream rather than
    ## silently producing a corrupt RIFF.

# ---------------------------------------------------------------------------
# Library candidates (see "Which library is loaded" above)
# ---------------------------------------------------------------------------

const
  isonimLibwebpPath* {.strdefine.} = ""
    ## ``-d:isonimLibwebpPath=<path>``: load libwebp from exactly this
    ## file and nowhere else. Empty (the default) means "search".

  # ``{.used.}``: with ``isonimLibwebpPath`` set, neither of the next two
  # is consulted, and that is intended.
  pkgConfigLibDir {.used.} =
    when isonimLibwebpPath.len == 0 and (defined(macosx) or defined(linux)):
      staticExec("pkg-config --variable=libdir libwebp 2>/dev/null").strip()
    else:
      ""

  defaultDynlibName {.used.} =
    when defined(macosx): "libwebp.dylib"
    elif defined(windows): "libwebp.dll"
    else: "libwebp.so.7"

  libwebpCandidates: seq[string] =
    when isonimLibwebpPath.len > 0:
      @[isonimLibwebpPath]
    else:
      var candidates: seq[string] = @[]
      if pkgConfigLibDir.len > 0:
        candidates.add(pkgConfigLibDir & "/" & defaultDynlibName)
      candidates.add(defaultDynlibName)
      when defined(macosx):
        candidates.add("/opt/homebrew/lib/libwebp.dylib")
        candidates.add("/usr/local/lib/libwebp.dylib")
      elif defined(linux):
        candidates.add("/usr/lib/x86_64-linux-gnu/libwebp.so.7")
        candidates.add("/usr/lib/aarch64-linux-gnu/libwebp.so.7")
        candidates.add("/usr/lib64/libwebp.so.7")
      candidates

# ---------------------------------------------------------------------------
# Struct layouts
# ---------------------------------------------------------------------------
#
# WebPConfig and WebPPicture are USER-ALLOCATED in the libwebp API —
# the caller passes a pointer to a stack/heap struct the library
# fills in. We must therefore match the C layout exactly.
#
# The structs are reproduced verbatim from
# ``include/webp/encode.h`` (libwebp 1.6.0). C ``int`` and ``float``
# are 32-bit on every platform Nim supports; ``size_t`` and pointers
# are word-sized; ``uint32_t`` arrays are inlined.

type
  WebPConfig* {.bycopy.} = object
    ## Compression knobs. The caller calls ``WebPConfigInit`` (or the
    ## lossless preset) immediately after stack-allocating this; the
    ## library writes the defaults into every field.
    lossless: cint            ## 1 = VP8L (we always set 1)
    quality: cfloat           ## lossless: effort 0..100
    `method`: cint            ## 0..6 — speed/size tradeoff
    image_hint: cint          ## WebPImageHint enum
    target_size: cint
    target_PSNR: cfloat
    segments: cint
    sns_strength: cint
    filter_strength: cint
    filter_sharpness: cint
    filter_type: cint
    autofilter: cint
    alpha_compression: cint
    alpha_filtering: cint
    alpha_quality: cint
    pass: cint
    show_compressed: cint
    preprocessing: cint
    partitions: cint
    partition_limit: cint
    emulate_jpeg_size: cint
    thread_level: cint
    low_memory: cint
    near_lossless: cint
    exact: cint               ## 1 = preserve transparent RGB
    use_delta_palette: cint
    use_sharp_yuv: cint
    qmin: cint
    qmax: cint

  WebPMemoryWriter* {.bycopy.} = object
    ## Output buffer the library appends bytes to. ``mem`` owned by
    ## the library; ``WebPMemoryWriterClear`` frees it.
    mem: ptr UncheckedArray[byte]
    size: csize_t
    max_size: csize_t
    pad: array[1, uint32]

  WebPPicture* {.bycopy.} = object
    ## Main input/output struct. We only touch ``use_argb``, ``width``,
    ## ``height``, ``writer`` and ``custom_ptr``; everything else is
    ## opaque padding kept here so the layout matches the C definition
    ## byte-for-byte. Order MUST stay in lockstep with encode.h.
    # INPUT — selector
    use_argb: cint
    # INPUT — YUV (unused; lossless takes ARGB)
    colorspace: cint
    width: cint
    height: cint
    y, u, v: pointer
    y_stride, uv_stride: cint
    a: pointer
    a_stride: cint
    pad1: array[2, uint32]
    # INPUT — ARGB (lossless path)
    argb: pointer
    argb_stride: cint
    pad2: array[3, uint32]
    # OUTPUT
    writer: pointer            ## WebPWriterFunction
    custom_ptr: pointer
    # OUTPUT — extra info (unused for lossless)
    extra_info_type: cint
    extra_info: pointer
    # STATS
    stats: pointer
    error_code: cint
    progress_hook: pointer
    user_data: pointer
    pad3: array[3, uint32]
    pad4, pad5: pointer
    pad6: array[8, uint32]
    # PRIVATE — match the C ``memory_`` / ``memory_argb_`` trailing
    # underscores. Nim disallows trailing underscores in identifiers,
    # so we drop them on the Nim side; the layout is positional so
    # the names are only for human reference.
    memoryRaw: pointer       ## C: ``memory_``
    memoryArgbRaw: pointer   ## C: ``memory_argb_``
    pad7: array[2, pointer]


# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------

type
  LibwebpEncodeError* = object of CatchableError
    ## Raised when the in-process encode path fails (config invalid,
    ## picture init refused, encode returned 0, or libwebp not
    ## loadable). The encoder facade treats this as "fall back to
    ## subprocess".

  LibwebpUnavailableError* = object of LibwebpEncodeError
    ## Raised by every libwebp entry point of this module when libwebp
    ## cannot be loaded on this host, or lacks a symbol this module
    ## needs. A ``LibwebpEncodeError``, so callers that fall back on
    ## that keep doing so.

# ---------------------------------------------------------------------------
# Run-time binding
# ---------------------------------------------------------------------------
#
# One typed ``{.cdecl.}`` proc pointer per C symbol. C functions do not
# raise Nim exceptions, hence ``raises: []``; they touch no Nim heap,
# hence ``gcsafe``.

type
  WebPGetEncoderVersionProc = proc (): cint {.cdecl, gcsafe, raises: [].}
  WebPConfigInitInternalProc = proc (config: ptr WebPConfig; preset: cint;
      quality: cfloat; abiVersion: cint): cint {.cdecl, gcsafe, raises: [].}
  WebPConfigLosslessPresetProc = proc (config: ptr WebPConfig;
      level: cint): cint {.cdecl, gcsafe, raises: [].}
  WebPValidateConfigProc =
    proc (config: ptr WebPConfig): cint {.cdecl, gcsafe, raises: [].}
  WebPPictureInitInternalProc = proc (pic: ptr WebPPicture;
      abiVersion: cint): cint {.cdecl, gcsafe, raises: [].}
  WebPPictureFreeProc =
    proc (pic: ptr WebPPicture) {.cdecl, gcsafe, raises: [].}
  WebPPictureImportRGBAProc = proc (pic: ptr WebPPicture;
      rgba: ptr UncheckedArray[byte];
      stride: cint): cint {.cdecl, gcsafe, raises: [].}
  WebPMemoryWriterInitProc =
    proc (writer: ptr WebPMemoryWriter) {.cdecl, gcsafe, raises: [].}
  WebPMemoryWriterClearProc =
    proc (writer: ptr WebPMemoryWriter) {.cdecl, gcsafe, raises: [].}
  WebPMemoryWriteProc = proc (data: ptr UncheckedArray[byte]; size: csize_t;
      pic: ptr WebPPicture): cint {.cdecl, gcsafe, raises: [].}
  WebPEncodeProc = proc (config: ptr WebPConfig;
      pic: ptr WebPPicture): cint {.cdecl, gcsafe, raises: [].}
  WebPFreeProc = proc (p: pointer) {.cdecl, gcsafe, raises: [].}
  WebPDecodeRGBAProc = proc (data: ptr UncheckedArray[byte];
      dataSize: csize_t;
      width, height: ptr cint): ptr UncheckedArray[byte] {.cdecl, gcsafe,
      raises: [].}

  LibwebpSymbols = object
    ## Every symbol this module calls. A library is used only when ALL
    ## of them resolve.
    getEncoderVersion: WebPGetEncoderVersionProc
    configInitInternal: WebPConfigInitInternalProc
    configLosslessPreset: WebPConfigLosslessPresetProc
    validateConfig: WebPValidateConfigProc
    pictureInitInternal: WebPPictureInitInternalProc
    pictureFree: WebPPictureFreeProc
    pictureImportRGBA: WebPPictureImportRGBAProc
    memoryWriterInit: WebPMemoryWriterInitProc
    memoryWriterClear: WebPMemoryWriterClearProc
    memoryWrite: WebPMemoryWriteProc
    encode: WebPEncodeProc
    free: WebPFreeProc
    decodeRGBA: WebPDecodeRGBAProc

# Process-wide cache. Not locked, like the probe cache it replaces:
# resolution is idempotent (every thread that races it computes the same
# answer from the same candidates), and ``libwebpResolved`` is written
# last, after the handle and the symbols it guards. A thread that loses
# the race leaves one extra reference on the library, which is never
# unloaded anyway. None of these globals holds GC'd memory.
var
  libwebpResolved = false   ## a resolution attempt has completed
  libwebpHandle: LibHandle = nil
  libwebpSyms: LibwebpSymbols

proc bindSymbols(lib: LibHandle; syms: var LibwebpSymbols): bool =
  ## Resolve every symbol of ``LibwebpSymbols`` from ``lib``. Returns
  ## false as soon as one is missing; ``syms`` is then partial and must
  ## be discarded.
  template bindOne(field: untyped; name: string) =
    let address = lib.symAddr(name)
    if address == nil:
      return false
    syms.field = cast[typeof(syms.field)](address)
  bindOne(getEncoderVersion, "WebPGetEncoderVersion")
  bindOne(configInitInternal, "WebPConfigInitInternal")
  bindOne(configLosslessPreset, "WebPConfigLosslessPreset")
  bindOne(validateConfig, "WebPValidateConfig")
  bindOne(pictureInitInternal, "WebPPictureInitInternal")
  bindOne(pictureFree, "WebPPictureFree")
  bindOne(pictureImportRGBA, "WebPPictureImportRGBA")
  bindOne(memoryWriterInit, "WebPMemoryWriterInit")
  bindOne(memoryWriterClear, "WebPMemoryWriterClear")
  bindOne(memoryWrite, "WebPMemoryWrite")
  bindOne(encode, "WebPEncode")
  bindOne(free, "WebPFree")
  bindOne(decodeRGBA, "WebPDecodeRGBA")
  true

proc resolveLibwebp(): bool =
  ## Load libwebp on first call and cache the outcome. Tries
  ## ``libwebpCandidates`` in order; a candidate that loads but lacks a
  ## symbol is unloaded again so no half-bound handle survives.
  if libwebpResolved:
    return libwebpHandle != nil
  for candidate in libwebpCandidates:
    let lib = loadLib(candidate)
    if lib == nil:
      continue
    var syms: LibwebpSymbols
    if bindSymbols(lib, syms):
      libwebpSyms = syms
      libwebpHandle = lib
      libwebpResolved = true
      return true
    unloadLib(lib)
  libwebpResolved = true
  false

proc requireLibwebp(): ptr LibwebpSymbols =
  ## The bound symbols, or ``LibwebpUnavailableError`` naming what was
  ## tried.
  if not resolveLibwebp():
    raise newException(LibwebpUnavailableError,
      "libwebp could not be loaded (tried: " &
      libwebpCandidates.join(", ") & ")")
  addr libwebpSyms

# ---------------------------------------------------------------------------
# libwebp entry points (thin wrappers over the bound symbols)
# ---------------------------------------------------------------------------
#
# Each raises ``LibwebpUnavailableError`` when libwebp is not loadable,
# and otherwise forwards to the C function unchanged.

proc WebPGetEncoderVersion*(): cint =
  ## Returns e.g. 0x010600 for libwebp 1.6.0.
  requireLibwebp().getEncoderVersion()

proc WebPConfigInitInternal(config: ptr WebPConfig; preset: cint;
                             quality: cfloat; abiVersion: cint): cint =
  requireLibwebp().configInitInternal(config, preset, quality, abiVersion)

proc WebPConfigLosslessPreset*(config: ptr WebPConfig; level: cint): cint =
  requireLibwebp().configLosslessPreset(config, level)

proc WebPValidateConfig*(config: ptr WebPConfig): cint =
  requireLibwebp().validateConfig(config)

proc WebPPictureInitInternal(pic: ptr WebPPicture; abiVersion: cint): cint =
  requireLibwebp().pictureInitInternal(pic, abiVersion)

proc WebPPictureFree*(pic: ptr WebPPicture) =
  requireLibwebp().pictureFree(pic)

proc WebPPictureImportRGBA*(pic: ptr WebPPicture;
                             rgba: ptr UncheckedArray[byte];
                             stride: cint): cint =
  requireLibwebp().pictureImportRGBA(pic, rgba, stride)

proc WebPMemoryWriterInit*(writer: ptr WebPMemoryWriter) =
  requireLibwebp().memoryWriterInit(writer)

proc WebPMemoryWriterClear*(writer: ptr WebPMemoryWriter) =
  requireLibwebp().memoryWriterClear(writer)

proc WebPMemoryWrite*(data: ptr UncheckedArray[byte]; size: csize_t;
                       pic: ptr WebPPicture): cint =
  ## Callable from Nim like the others. To install libwebp's memory
  ## writer as a ``WebPPicture.writer`` callback, use the C symbol
  ## itself (``requireLibwebp().memoryWrite``, as ``encodeWebPLossless``
  ## does), never the address of this wrapper.
  requireLibwebp().memoryWrite(data, size, pic)

proc WebPEncode*(config: ptr WebPConfig; pic: ptr WebPPicture): cint =
  requireLibwebp().encode(config, pic)

proc WebPFree*(p: pointer) =
  requireLibwebp().free(p)

proc WebPDecodeRGBA*(data: ptr UncheckedArray[byte]; dataSize: csize_t;
                      width, height: ptr cint): ptr UncheckedArray[byte] =
  ## Decoder (used by the parity / lifecycle tests so the launcher
  ## doesn't need a separate ffmpeg call to verify the lossless
  ## contract).
  requireLibwebp().decodeRGBA(data, dataSize, width, height)

# ---------------------------------------------------------------------------
# Inline helpers (mirror the C ``static inline`` wrappers)
# ---------------------------------------------------------------------------

proc webPConfigInit*(config: ptr WebPConfig): cint =
  ## Initialise a ``WebPConfig`` with the library defaults. Matches
  ## the C header's ``static inline WebPConfigInit`` which is the
  ## canonical entry point but isn't exported as a real symbol.
  WebPConfigInitInternal(config, WEBP_PRESET_DEFAULT, 75.0'f32,
                         WEBP_ENCODER_ABI_VERSION)

proc webPPictureInit*(pic: ptr WebPPicture): cint =
  ## Mirror of the C header's ``static inline WebPPictureInit``.
  WebPPictureInitInternal(pic, WEBP_ENCODER_ABI_VERSION)

# ---------------------------------------------------------------------------
# Runtime availability probe
# ---------------------------------------------------------------------------

var
  probedAvail = false       ## becomes true after the first probe call
  probedAvailResult = false ## cached "is libwebp loadable + working"

proc isLibwebpAvailable*(): bool =
  ## Probe whether libwebp's encoder is usable on this host. Never
  ## raises. Loads libwebp (see "Which library is loaded" in the module
  ## header) if that has not happened yet, then calls
  ## ``WebPGetEncoderVersion`` once and caches the result.
  ##
  ## Returns ``true`` when a candidate loads, exports every symbol this
  ## module binds, and reports a non-zero encoder version.
  if probedAvail:
    return probedAvailResult
  var available = false
  if resolveLibwebp():
    available = libwebpSyms.getEncoderVersion() > 0
  probedAvailResult = available
  probedAvail = true
  probedAvailResult

# ---------------------------------------------------------------------------
# High-level helper — the only entry point most callers need
# ---------------------------------------------------------------------------

proc encodeWebPLossless*(rgba: openArray[byte];
                          width, height, compressionLevel: int): seq[byte] =
  ## RGBA → VP8L lossless RIFF, all in-process. Allocates a fresh
  ## ``WebPConfig`` + ``WebPPicture`` per call (libwebp is stateless;
  ## no across-call carry per the FUH-M4 audit § 3.2) and returns the
  ## encoded bytes ready for the W packet payload.
  ##
  ## * ``rgba`` MUST be exactly ``width*height*4`` bytes (RGBA8888,
  ##   row-major).
  ## * ``compressionLevel`` is the libwebp ``method`` knob (0..6).
  ##   Clamped to [0, 6]. ELT-M7's recommendation is 3.
  ##
  ## Raises ``LibwebpEncodeError`` on any libwebp failure (bad config,
  ## allocation, encode), and its subtype ``LibwebpUnavailableError``
  ## when libwebp cannot be loaded. Raises ``IOError`` when ``rgba`` is
  ## the wrong size. The facade falls back to the subprocess path on
  ## ``LibwebpEncodeError`` so the launcher never crashes.
  if width <= 0 or width > WEBP_MAX_DIMENSION:
    raise newException(LibwebpEncodeError,
      "encodeWebPLossless: width " & $width & " out of range")
  if height <= 0 or height > WEBP_MAX_DIMENSION:
    raise newException(LibwebpEncodeError,
      "encodeWebPLossless: height " & $height & " out of range")
  let expected = width * height * 4
  if rgba.len != expected:
    raise newException(IOError,
      "encodeWebPLossless: rgba length " & $rgba.len &
      " != width*height*4 = " & $expected)

  # Load libwebp (or raise LibwebpUnavailableError) before touching any
  # libwebp-owned state; ``syms`` also supplies the C writer callback.
  let syms = requireLibwebp()

  var cl = compressionLevel
  if cl < 0: cl = 0
  if cl > 6: cl = 6

  # Stack-allocate; zero-init so any field we don't touch is left at
  # the pad zeros libwebp expects.
  var config: WebPConfig
  var pic: WebPPicture
  var mw: WebPMemoryWriter

  if webPConfigInit(addr config) == 0:
    raise newException(LibwebpEncodeError,
      "WebPConfigInit failed (ABI version mismatch?)")
  # Lossless preset writes ``lossless=1``, ``method=cl``, ``quality``,
  # and a couple of other lossless-specific knobs. Per the header
  # docstring the preset OVERWRITES method+quality even if we set them
  # before — so call it before any custom field tweaks.
  if WebPConfigLosslessPreset(addr config, cint(cl)) == 0:
    raise newException(LibwebpEncodeError,
      "WebPConfigLosslessPreset failed for level " & $cl)
  # Bit-exact lossless contract: preserve RGB under transparent
  # pixels (ELT-M8 § "What we cap" / FUH-M4 audit § 3.4).
  config.exact = 1
  # Single-threaded encode for predictable latency (FUH-M4 audit
  # § 1.5 quoting ELT-M7).
  config.thread_level = 0

  if WebPValidateConfig(addr config) == 0:
    raise newException(LibwebpEncodeError,
      "WebPValidateConfig refused the config (level=" & $cl & ")")

  if webPPictureInit(addr pic) == 0:
    raise newException(LibwebpEncodeError,
      "WebPPictureInit failed (ABI version mismatch?)")
  pic.use_argb = 1
  pic.width = cint(width)
  pic.height = cint(height)

  # Hand the raw RGBA in — libwebp copies into its own argb plane.
  let rgbaPtr =
    if rgba.len > 0:
      cast[ptr UncheckedArray[byte]](unsafeAddr rgba[0])
    else:
      nil
  let stride = cint(width * 4)
  if WebPPictureImportRGBA(addr pic, rgbaPtr, stride) == 0:
    WebPPictureFree(addr pic)
    raise newException(LibwebpEncodeError,
      "WebPPictureImportRGBA failed (alloc?)")

  # Wire the memory writer. libwebp calls ``pic.writer`` from C, so it
  # must be the library's own ``WebPMemoryWrite`` symbol, not the Nim
  # wrapper of the same name (which may raise, and is not the C ABI
  # ``WebPWriterFunction`` expects).
  WebPMemoryWriterInit(addr mw)
  pic.writer = cast[pointer](syms.memoryWrite)
  pic.custom_ptr = cast[pointer](addr mw)

  let ok = WebPEncode(addr config, addr pic)
  # WebPPictureFree releases the argb plane the import allocated;
  # safe to call regardless of encode success.
  WebPPictureFree(addr pic)

  if ok == 0:
    # Free the memory writer's buffer before raising.
    WebPMemoryWriterClear(addr mw)
    raise newException(LibwebpEncodeError,
      "WebPEncode returned 0 (error_code=" & $int(pic.error_code) & ")")

  # Copy out into a Nim seq, then free the library-owned buffer.
  let n = int(mw.size)
  var output = newSeq[byte](n)
  if n > 0 and mw.mem != nil:
    copyMem(addr output[0], mw.mem, n)
  WebPMemoryWriterClear(addr mw)
  output
