## isonim-render-serve — top-level facade.
##
## Re-exports the four building blocks:
##
##   * `packet`            — F/M/I wire codec (RS-M0 byte layout).
##   * `ws_frame`          — RFC 6455 frame codec (isonim-tui-serve's
##                           `wsframe`, plus the bridge's Close payload).
##   * `event_dispatch`    — `InputEvent` variant + I JSON decode +
##                           `BufferedInputSink` reference impl.
##   * `stub_frame_source` — animated gradient `FrameSource`.
##   * `bridge`            — WS server + hello/F/M/I loop.
##
## Plus a tiny CLI that boots the bridge against the stub source on
## a configurable port.

import ./isonim_render_serve/packet
import ./isonim_render_serve/packet_video
import ./isonim_render_serve/packet_webp
import ./isonim_render_serve/ws_frame
import ./isonim_render_serve/event_dispatch
import ./isonim_render_serve/frame_source
import ./isonim_render_serve/diff_region
import ./isonim_render_serve/stub_frame_source
import ./isonim_render_serve/element_tree_attrs
import ./isonim_render_serve/element_tree_delta
import ./isonim_render_serve/story_dispatch
import ./isonim_render_serve/launcher_sinks
import ./isonim_render_serve/adapters/h264_videotoolbox_encoder

export packet, packet_video, packet_webp, ws_frame, event_dispatch,
       frame_source, diff_region, stub_frame_source,
       element_tree_attrs, element_tree_delta, story_dispatch,
       launcher_sinks, h264_videotoolbox_encoder

# ELT-M8: gate the WebP encoder adapter behind the
# ``-d:withCodecWebP`` define per the campaign brief's
# "dormant-code-on-loss" principle. WebP is the SHIP tier so the
# default for the editor's launcher build is ON. Setting
# ``-d:withCodecWebP=false`` (or just not passing the define and
# building with ``--define:noWebP``) drops the adapter from the
# binary; ``EncoderKind`` still carries the ``ekWebP`` variant
# (so the bridge's selector can degrade it gracefully) but no
# encoder facade is reachable.
#
# The adapter uses ``std/osproc`` + ``std/streams`` for the ffmpeg
# subprocess shell-out; both are native-only. The JS target (the
# editor's browser bundle) never invokes the launcher-side encoder,
# so we also gate on ``not defined(js)`` to keep the editor bundle
# free of subprocess-spawning code paths it could never reach.
when defined(withCodecWebP) and not defined(js):
  import ./isonim_render_serve/adapters/webp_lossless_encoder
  export webp_lossless_encoder

# The `bridge` module pulls `asyncdispatch` / `asynchttpserver` /
# `nativesockets` / `os` and other POSIX-only symbols. `nim js`
# cannot compile any of those, so we omit it under the JS target.
# JS callers (e.g. the IsoNim Editor bundle) only need the codec
# surfaces re-exported above; the bridge server logic is intrinsically
# native-only.
when not defined(js):
  import ./isonim_render_serve/bridge
  export bridge

when isMainModule:
  import std/[asyncdispatch, nativesockets, os, posix, strutils]
  from isonim_tui_serve import defaultLaunchTokenFile, publishLaunchToken,
    removeLaunchTokenFile, TokenFileError
  const Usage = """
Usage: isonim_render_serve [options]

  --port <n>         port to listen on (default 8765; 0 lets the kernel pick)
  --address <ip>     interface to listen on (default 127.0.0.1). Loopback by
                     default; listening on other interfaces requires an
                     authentication check, which only a program embedding
                     the bridge can configure (BridgeConfig.authCheck), so
                     this command refuses any non-loopback address.
  --static <dir>     directory of static files to serve (default static)
  --width <px>       frame width (default 256)
  --height <px>      frame height (default 256)
  --fps <n>          frames per second (default 5)
  --backend <name>   backend identifier announced in hello (default stub)
  --token-file [path]
                     write this launch's token to <path>, mode 0600, and
                     remove it when the bridge ends (SIGINT, SIGTERM,
                     SIGHUP, SIGQUIT or an error). An existing path is
                     refused, unless it is a token file left by a bridge
                     that no longer runs; a symlink is always refused.
                     Without a path:
                     $XDG_RUNTIME_DIR/isonim-render-serve-<pid>.token.
  --no-print-url     do not print the page URL (it carries the token) even
                     when standard output is a terminal
  --help             show this help

Every WebSocket client must present the bridge's launch token
(isonim-tui-serve's handshake). When standard output is a terminal, the page
URL with the token in its fragment is printed for a local human to open,
unless --no-print-url is given. Otherwise the token is written only to the
--token-file.
"""
  proc main() =
    ## RS-M7: the stub CLI now accepts `--backend <name>` so the
    ## IsoNim Editor's streaming-preview widget can spawn the bridge
    ## as a child process per the selected preview mode (stub /
    ## gpui / freya / cocoa / android) and confirm via the hello M
    ## packet that the bridge launched with the expected backend
    ## identifier. The flag is the same identifier the per-back-end
    ## adapter binaries (when shipped from `isonim-examples`)
    ## announce in their own hello packets.
    var port = 8765
    var address = DefaultAddress
    var staticDir = "static"
    var width = 256
    var height = 256
    var fps = 5
    var backend = "stub"
    var tokenFile = ""
    var wantTokenFile = false
    var printUrl = true
    proc quitOption(option, detail: string) =
      quit("isonim-render-serve: " & option & ": " & detail, 1)

    proc takeValue(i: var int; option: string): string =
      if i >= paramCount():
        quitOption(option, "missing value")
      inc i
      paramStr(i)

    proc parseWhole(option, raw: string): int =
      try:
        parseInt(raw)
      except ValueError:
        quitOption(option, "not a whole number: " & raw)
        0

    proc parsePort(raw: string): int =
      result = parseWhole("--port", raw)
      if result < 0 or result > 65535:
        quitOption("--port", "must be from 0 to 65535: " & raw)

    proc parsePositive(option, raw: string): int =
      result = parseWhole(option, raw)
      if result < 1:
        quitOption(option, "must be from 1 up: " & raw)

    var i = 1
    while i <= paramCount():
      let arg = paramStr(i)
      case arg
      of "--port":
        port = parsePort(takeValue(i, "--port"))
      of "--address":
        address = takeValue(i, "--address")
      of "--help", "-h":
        stdout.write(Usage)
        quit(0)
      of "--static":
        staticDir = takeValue(i, "--static")
      of "--width":
        width = parsePositive("--width", takeValue(i, "--width"))
      of "--height":
        height = parsePositive("--height", takeValue(i, "--height"))
      of "--fps":
        fps = parsePositive("--fps", takeValue(i, "--fps"))
      of "--backend":
        backend = takeValue(i, "--backend")
      of "--token-file":
        wantTokenFile = true
        if i < paramCount() and not paramStr(i + 1).startsWith("--"):
          inc i
          tokenFile = paramStr(i)
      of "--no-print-url":
        printUrl = false
      else:
        quit("unknown arg: " & arg, 1)
      inc i
    if wantTokenFile and tokenFile.len == 0:
      try:
        tokenFile = defaultLaunchTokenFile("isonim-render-serve")
      except TokenFileError as e:
        quit("isonim-render-serve: --token-file: " & e.msg, 1)
    let sink = newBufferedInputSink()
    let source = newStubFrameSource(width, height)
    let cfg = BridgeConfig(
      port: Port(port),
      address: address,
      staticDir: staticDir,
      backend: backend,
      frameIntervalMs: max(1, 1000 div fps),
      maxFrames: 0,
      inputSink: sink.toAny(),
      frameSource: source.toAny())
    let s = newServer(cfg)
    # Listen first, so the line below reports the address and port the
    # socket was actually bound to (`--port 0` included).
    try:
      s.listen()
    except NonLoopbackBindError as e:
      # The command line has no way to configure `authCheck`, so a
      # non-loopback `--address` always ends here.
      quit("isonim-render-serve: " & e.msg &
           "; the command line cannot configure one", 1)
    # The token file exists before the listening line is printed, so a
    # supervisor that waits for the line can read it at once.
    if tokenFile.len > 0:
      try:
        # A command-line program: the library's process-wide signal
        # handlers remove the file when the bridge is stopped.
        publishLaunchToken(tokenFile, s.launchToken(), onSignals = true)
      except TokenFileError as e:
        quit("isonim-render-serve: " & e.msg, 1)
    let bound = s.boundAddress()
    let host = if ':' in bound: "[" & bound & "]" else: bound
    echo "isonim-render-serve listening on http://", host, ":",
         int(s.boundPort()),
         " (", backend, " ", width, "x", height, " @ ", fps, " fps)"
    if tokenFile.len > 0:
      echo "isonim-render-serve launch token in ", tokenFile
    # The URL with the token goes to a terminal only, for a local human.
    if printUrl and isatty(STDOUT_FILENO) == 1:
      echo "isonim-render-serve open ", s.pageUrl()
    flushFile(stdout)
    try:
      waitFor s.acceptLoop()
    finally:
      removeLaunchTokenFile()
  main()
