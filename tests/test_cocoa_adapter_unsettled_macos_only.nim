## test_cocoa_adapter_unsettled_macos_only — a Cocoa view whose capture
## never settles skips frames instead of ending the stream.
##
## isonim-cocoa's capture draws a view until two consecutive passes are
## identical and raises `CaptureNotSettledError` when five passes never
## agree. For the render stream that is a state of the view (an animation),
## not a broken capture: `CocoaFrameSource.renderFrame` turns it into
## `FrameNotReadyError`, the bridge sends nothing for that tick, and frames
## stream again once the view settles. Checked on both capture paths
## (AppKit, and Metal when the host has a Metal device), directly and
## through the bridge.
##
## The unsettled view is real: an NSView subclass whose `drawRect:` fills
## black and white on alternate draws while `flickering` is set, so no two
## consecutive passes match, and a constant colour otherwise. NO MOCKS: the
## real renderer, the real capture helpers and the real bridge on a real
## socket.
##
## Gated `when defined(macosx)`; elsewhere it skips with a single
## `check true`, as the other `*_macos_only` suites do.

import std/unittest

when defined(macosx):
  import std/[asyncdispatch, asyncnet, random]

  import isonim_cocoa/renderer
  import isonim_cocoa/objc_runtime
  import isonim_cocoa/appkit/capture

  import isonim_render_serve
  import isonim_render_serve/adapters/cocoa_adapter
  import ./ws_test_client

  var flickering = true
    ## While set, the test view draws a different colour on every draw.
  var draws = 0

  proc drawTestView(self: Id; cmd: Sel; dirty: CGRect) {.cdecl.} =
    inc draws
    let name =
      if not flickering: "redColor"
      elif draws mod 2 == 0: "whiteColor"
      else: "blackColor"
    msgSendVoid(msgSend(Id(cls("NSColor")), sel(name)), sel("set"))
    msgSendVoidCGRect(Id(cls("NSBezierPath")), sel("fillRect:"), dirty)

  proc newFlickerView(): Id =
    ## A fresh instance of the test view class (registered once).
    var klass {.global.}: Class
    if klass.isNil:
      klass = objc_allocateClassPair(cls("NSView"),
                                     "IsoNimRenderServeFlickerView")
      discard class_addMethod(klass, sel("drawRect:"),
                              cast[Imp](drawTestView), "v@:{CGRect=dddd}")
      objc_registerClassPair(klass)
    msgSend(msgSend(Id(klass), sel("alloc")), sel("init"))

  proc flickerSource(path: CocoaCapturePath): CocoaFrameSource =
    ## A frame source whose root holds one test view.
    let r = CocoaRenderer()
    let root = r.createElement("div")
    r.appendChild(root, CocoaElement(newFlickerView()))
    newCocoaFrameSource(r, root, width = 64, height = 48,
                        capturePath = path)

  proc paths(): seq[CocoaCapturePath] =
    result = @[ccpAppKit]
    if isMetalCaptureAvailable():
      result.add ccpMetal

  suite "a Cocoa view that never settles":
    setup:
      resetTree()

    test "renderFrame skips the frame on each capture path, then recovers":
      for path in paths():
        checkpoint("capture path: " & capturePathName(path))
        let src = flickerSource(path)
        check src.capturePath == path
        flickering = true
        expect FrameNotReadyError:
          discard src.renderFrame()
        check src.unsettledTicks == 1
        expect FrameNotReadyError:
          discard src.renderFrame()
        check src.unsettledTicks == 2
        # Not the capture error itself, and not a Defect: the stream's
        # owner only has to know there is no frame this tick.
        try:
          discard src.renderFrame()
          check false
        except FrameNotReadyError as e:
          check e.parent of CaptureNotSettledError
        flickering = false
        let frame = src.renderFrame()
        check frame.width == 64
        check frame.height == 48
        check frame.pixels.len == 64 * 48 * 4
        check src.unsettledTicks == 0

    test "the bridge keeps streaming through unsettled ticks":
      when defined(windows):
        skip()
      else:
        randomize()
        for path in paths():
          checkpoint("capture path: " & capturePathName(path))
          let src = flickerSource(path)
          flickering = true
          let port = pickPort()
          var cfg = makeStubConfig(port, backend = "cocoa", fps = 20)
          cfg.frameSource = src.toAny()
          discard startServer(cfg)

          proc flow(): Future[(int, bool, int)] {.async.} =
            let sock = await connectWs(port)
            let state = clientStateFor(sock)
            var binaries = 0
            var closed = false
            # The hello arrives; then, while the view flickers, no frame
            # does. A few ticks later the view settles.
            let hello = await recvOneMessage(sock, state)
            if hello.complete and hello.opcode == wsOpBinary:
              inc binaries
            await sleepAsync(400)
            let skipped = src.unsettledTicks
            flickering = false
            while binaries < 1 + 2:
              let msg = await recvOneMessage(sock, state)
              if not msg.complete or msg.opcode == wsOpClose:
                closed = true
                break
              if msg.opcode == wsOpBinary:
                inc binaries
            sock.close()
            return (binaries - 1, closed, skipped)

          let fut = flow()
          check waitFor withTimeout(fut, 10000)
          if fut.finished and not fut.failed:
            let (frames, closed, skipped) = fut.read
            # Several ticks found the view unsettled and sent nothing...
            check skipped >= 2
            # ...and once it settled, frames streamed on the same connection.
            check frames == 2
            check not closed
          check src.unsettledTicks == 0
          for i in 0 .. 5: poll(20)

else:
  suite "a Cocoa view that never settles":
    test "skipped off macOS":
      check true
