## test_bridge_frame_not_ready — a frame source with no frame for a tick
## skips the tick; the stream goes on.
##
## A source raises `FrameNotReadyError` from `renderFrame` when it has no
## frame it can vouch for on this tick (the Cocoa adapter does so when the
## view's capture passes never settle). That is not a failure of the
## connection: the bridge must send nothing for the tick, keep the
## connection open and ask the source again on the next tick, so frames
## flow again as soon as the source has one.
##
## Mocks, and why each is here: the frame source is a fabricated
## `AnyFrameSource` built from closures, not a renderer. Which ticks have no
## frame is the only behaviour under test, and it must be scripted exactly
## (a real unsettled view is exercised through the Cocoa adapter in
## test_cocoa_adapter_unsettled_macos_only.nim). The WebSocket is the real
## bridge on a real socket, read by the shared `ws_test_client` helpers.
##
## Negative control: with the `except FrameNotReadyError` branch removed
## from `frameLoop` (in a scratch copy) the first unready tick's exception
## escapes the frame loop, no frame reaches the client and the test process
## dies of the unhandled exception.

import std/[asyncdispatch, asyncnet, random, unittest]

import isonim_render_serve
import ./ws_test_client

type
  ScriptedSource = ref object
    ## Calls to `renderFrame` so far; call `n` (from 1) has no frame when
    ## `n` is in `notReady`.
    calls: int
    notReady: set[0 .. 63]

const
  frameWidth = 8
  frameHeight = 8

proc newScriptedSource(st: ScriptedSource): AnyFrameSource =
  newAnyFrameSource(frameWidth, frameHeight,
    renderFrameImpl = proc(): Frame {.closure, gcsafe.} =
      {.cast(gcsafe).}:
        inc st.calls
        if st.calls < 64 and st.calls in st.notReady:
          raise newException(FrameNotReadyError,
                             "no frame on call " & $st.calls)
        # Each frame's first byte is the call that rendered it, so the
        # client can tell which calls produced the frames it got.
        var px = newSeq[byte](frameWidth * frameHeight * 4)
        px[0] = byte(st.calls)
        Frame(kind: fkFull,
              flags: FrameFlags(isDiff: false, isVideo: false),
              width: frameWidth, height: frameHeight, pixels: px),
    closeImpl = proc() {.closure, gcsafe.} = discard)

suite "a frame source with no frame for a tick":

  test "the unready ticks send nothing and later frames still stream":
    when defined(windows):
      skip()
    else:
      randomize()
      let port = pickPort()
      # The first three calls (the stream's start) and two later ones have
      # no frame.
      let st = ScriptedSource(notReady: {1, 2, 3, 6, 7})
      var cfg = makeStubConfig(port, fps = 50)
      cfg.frameSource = newScriptedSource(st)
      discard startServer(cfg)

      proc flow(): Future[(int, bool)] {.async.} =
        let sock = await connectWs(port)
        let state = clientStateFor(sock)
        var binaries = 0
        var closed = false
        while binaries < 1 + 4:   # the hello, then four frames
          let msg = await recvOneMessage(sock, state)
          if not msg.complete or msg.opcode == wsOpClose:
            closed = true
            break
          if msg.opcode == wsOpBinary:
            inc binaries
        sock.close()
        return (binaries - 1, closed)

      let fut = flow()
      check waitFor withTimeout(fut, 5000)
      if fut.finished and not fut.failed:
        let (frames, closed) = fut.read
        check frames == 4
        check not closed
      # Calls 4, 5, 8 and 9 made the four frames; the unready ones were
      # asked again on the following ticks.
      check st.calls >= 9
      for i in 0 .. 5: poll(20)
