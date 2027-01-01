## FUH-M5 — a host without libwebp still runs the bridge, and the WebP
## encoder falls back to the ffmpeg subprocess.
##
## *Claim.* A binary built with ``-d:withInProcessWebP`` (the
## ``config.nims`` default) that imports the bridge, the encoder facade
## and the libwebp binding starts and runs on a host where libwebp cannot
## be loaded. There the binding reports itself unavailable, every libwebp
## entry point raises ``LibwebpUnavailableError`` (a
## ``LibwebpEncodeError``, which the facade already treats as "use the
## subprocess"), and the facade never picks the in-process encoder.
## isonim-pm FUH-M5: "``-d:withInProcessWebP`` + binding loaded →
## in-process path; otherwise subprocess (existing path)".
##
## *What it guards.* The binding used to declare its libwebp procs with
## ``{.importc, dynlib.}``. Nim binds those in the program's start-up
## code, before any module-level statement runs, so a binary that merely
## imported the bridge exited with ``could not load: libwebp.so.7`` and
## printed nothing else: no suite, no fallback. Every bridge test failed
## that way under ``repro test`` on CI hosts whose test environment had no
## libwebp. If that regresses, this binary dies before its first suite and
## the run fails on its exit status.
##
## *Why a define, not a mock.* Nothing is faked here: the binding is the
## production code, and the library it is told to load really is missing.
## ``test_webp_ffi_absent_library.nims`` sets ``-d:isonimLibwebpPath`` to
## a path inside the checkout that never exists; that define makes the
## path the binding's ONLY candidate, so the host's own libwebp (the dev
## shell has one) cannot be found by another route. It is the same
## override a packager uses to pin the library, which is why it exists in
## the production module rather than in a test seam.
##
## The facade's ffmpeg arm is driven through ``$ISONIM_FFMPEG``, which
## ``resolveFfmpegBin`` returns without probing; no encode is attempted
## with it, so the path need not exist. The nil-handle arm can only run
## where no ffmpeg is reachable at all, and is skipped elsewhere.

import std/[os, unittest]

# The umbrella pulls in the bridge (as every bridge test does), which
# imports the encoder facade, which imports the binding: the import chain
# that used to kill every bridge test at start-up.
import isonim_render_serve
import isonim_render_serve/adapters/webp_lossless_encoder
import isonim_render_serve/adapters/webp_libwebp_ffi

suite "FUH-M5: libwebp absent at run time":

  test "the binary starts and reaches its first suite":
    # Reaching this line is the regression check: the eager binding exited
    # before any suite ran.
    check true

  test "the binding reports libwebp unavailable":
    check not isLibwebpAvailable()
    # The probe caches its answer; asking again must not change it.
    check not isLibwebpAvailable()

  test "a libwebp entry point raises LibwebpUnavailableError":
    expect LibwebpUnavailableError:
      discard WebPGetEncoderVersion()
    # Also catchable as the facade's fallback trigger.
    expect LibwebpEncodeError:
      discard WebPGetEncoderVersion()
    var config: WebPConfig
    expect LibwebpUnavailableError:
      discard webPConfigInit(addr config)

  test "encodeWebPLossless raises LibwebpUnavailableError":
    let rgba = newSeq[byte](4 * 4 * 4)
    expect LibwebpUnavailableError:
      discard encodeWebPLossless(rgba, 4, 4, 3)
    var caughtAsEncodeError = false
    try:
      discard encodeWebPLossless(rgba, 4, 4, 3)
    except LibwebpEncodeError:
      caughtAsEncodeError = true
    check caughtAsEncodeError

  test "the facade reports no in-process encoder":
    check not isInProcessWebPEncoderAvailable()

  test "with ffmpeg reachable the facade picks the subprocess encoder":
    let saved = getEnv("ISONIM_FFMPEG")
    putEnv("ISONIM_FFMPEG", getCurrentDir() / "no-such-ffmpeg")
    try:
      check isWebPEncoderAvailable()
      let h = newWebPEncoderHandle(8, 8)
      check h != nil
      if h != nil:
        check h.kind == wekFfmpegSubprocess
        check not h.inProcess
        destroy(h)
    finally:
      if saved.len > 0: putEnv("ISONIM_FFMPEG", saved)
      else: delEnv("ISONIM_FFMPEG")

  test "with no encoder at all the facade returns nil":
    if resolveFfmpegBin().len > 0:
      # An ffmpeg on PATH (or in $ISONIM_FFMPEG) makes this arm
      # unobservable; the subprocess arm above covers the selection.
      skip()
    else:
      check not isWebPEncoderAvailable()
      check newWebPEncoderHandle(8, 8) == nil
