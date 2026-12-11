## test_bridge_refuses_foreign_origin — which browser pages may open the
## bridge's WebSocket.
##
## A browser sends `Origin` with every WebSocket handshake (RFC 6455 §4.1,
## item 8), and a handshake is not held to the same-origin policy: without a
## check of that header, any page the developer's browser visits can open
## `ws://127.0.0.1:<port>/`, read the `hello` and the frames of the
## developer's application, and send the input packets that drive it. The
## loopback bind does not help: the browser runs on the same host.
##
## The claims:
##
##   1. A bridge started with its defaults refuses an upgrade from a foreign
##      page with `403 Forbidden` and sends nothing after the refusal: no
##      `101 Switching Protocols`, no `hello`, no frames.
##   2. It refuses the origins that come close to its own too: a DNS
##      rebinding name (the `Host` header carries the same name), a page on
##      another loopback port, its own address over `https`, an opaque origin
##      (`null`), an empty `Origin`, and an `Origin` header that names two
##      origins, one of them its own. (Two separate `Origin` lines are not a
##      case: `asynchttpserver` keeps only the last line of a repeated
##      header, and no browser sends two.)
##   3. It admits its own page, `http://127.0.0.1:<port>` and
##      `http://localhost:<port>`, and a client that sends no `Origin` (a
##      program, not a page; the loopback bind and `authCheck` bound those):
##      each gets `101` and then the `hello` M packet. These are the positive
##      controls: a bridge that refused every upgrade would fail them.
##   4. The command-line binary, started with its defaults, refuses and
##      admits the same way.
##
## Real stack, no mocks: the production bridge in-process with the stub frame
## source, real sockets, raw handshakes (the shared client in
## `ws_test_client` sends no `Origin`), and the real CLI binary compiled from
## `src/`.

import std/[asyncdispatch, asyncnet, base64, json, net, os, osproc, streams,
            strutils, times, unittest]

import isonim_render_serve
import ./ws_test_client

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits for a reply; the healthy path
    ## answers at once.

  RefusalWatchMs = 300
    ## How long a refused connection is watched for bytes after the refusal,
    ## so a `101` or a frame sent behind a `403` is caught.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_bridge_refuses_foreign_origin_cli"
    ## Matches the `tests/test_*` ignore pattern, like the other compiled
    ## test binaries.

  Backend = "origin-probe"
    ## The backend the bridges under test announce in `hello`, so an admitted
    ## upgrade is recognised by its first packet.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

type
  Outcome = object
    head: string
      ## The response header block, status line first.
    afterHead: string
      ## A refused upgrade: every byte that followed the header block while
      ## the connection was watched.
    backend: string
      ## An admitted upgrade: the `backend` of the `hello` M packet; "" when
      ## no complete first message arrived.

proc status(o: Outcome): string = o.head.split("\r\n")[0]

proc contentLength(head: string): int =
  ## The `Content-Length` of a response header block; -1 when it has none.
  result = -1
  for line in head.split("\r\n"):
    if line.toLowerAscii.startsWith("content-length:"):
      return parseInt(line.split(':', 1)[1].strip())

proc recvWithin(fd: AsyncFD; size, ms: int): Future[string] {.async.} =
  ## One `recv` of up to `size` bytes, or "" when nothing arrives within `ms`
  ## or the peer closed.
  let chunk = recvSome(fd, size)
  if not await withTimeout(chunk, ms):
    chunk.callback = proc () = discard
    return ""
  result = chunk.read()

proc upgrade(port: Port; origins: seq[string];
             host = ""): Future[Outcome] {.async.} =
  ## A WebSocket handshake to 127.0.0.1:`port` with one `Origin` line per
  ## entry of `origins` (none when it is empty) and the `Host` header `host`
  ## (the bridge's own address when ""). After a `101` it reads the first
  ## message and records the `hello` packet's backend; after anything else it
  ## watches the connection for `RefusalWatchMs` and keeps what arrives.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", port)
  let hostHeader = if host.len > 0: host else: "127.0.0.1:" & $int(port)
  var request = "GET / HTTP/1.1\r\n" &
                "Host: " & hostHeader & "\r\n" &
                "Upgrade: websocket\r\n" &
                "Connection: Upgrade\r\n" &
                "Sec-WebSocket-Key: " & encode("0123456789abcdef") & "\r\n" &
                "Sec-WebSocket-Version: 13\r\n"
  for origin in origins:
    request.add("Origin: " & origin & "\r\n")
  request.add("\r\n")
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  var data = ""
  while "\r\n\r\n" notin data:
    let got = await recvWithin(fd, 4096, ReplyTimeoutMs)
    if got.len == 0:
      break
    data.add(got)
  let headEnd = data.find("\r\n\r\n")
  if headEnd < 0:
    result.head = data
    sock.close()
    return
  result.head = data[0 ..< headEnd]
  let rest = data[headEnd + 4 .. ^1]
  if result.head.startsWith("HTTP/1.1 101"):
    var decoder = initWsFrameDecoder()
    decoder.feed(rest)
    var msg = decoder.popMessage()
    while not msg.complete:
      let got = await recvWithin(fd, 16384, ReplyTimeoutMs)
      if got.len == 0:
        break
      decoder.feed(got)
      msg = decoder.popMessage()
    if msg.complete:
      result.backend = parseJson(decodeMeta(stringToBytes(msg.payload)).json)[
        "backend"].getStr
  else:
    result.afterHead = rest
    let deadline = epochTime() + RefusalWatchMs / 1000
    while epochTime() < deadline:
      let got = await recvWithin(fd, 4096, RefusalWatchMs)
      if got.len == 0:
        break
      result.afterHead.add(got)
  sock.close()

# The two below are templates, not procs: `check` marks the enclosing `test`
# failed only when it expands inside it.

template checkRefused(outcome: Outcome) =
  ## A plain `403` and nothing behind it: the declared body is all that
  ## followed the header, so no `101`, no `hello` and no frame were sent.
  let o = outcome
  check o.status.startsWith("HTTP/1.1 403")
  check "101 Switching" notin o.head
  check o.backend == ""
  check o.afterHead.len == contentLength(o.head)

template checkAdmitted(outcome: Outcome) =
  ## Switched to WebSocket, and the first message is this bridge's `hello`.
  let o = outcome
  check o.status.startsWith("HTTP/1.1 101")
  check o.backend == Backend

proc otherPort(port: Port): int =
  ## A loopback port that is not the bridge's.
  if int(port) < 65535: int(port) + 1 else: int(port) - 1

proc refusalCases(port: Port): seq[(string, seq[string], string)] =
  ## (what, `Origin` values, `Host` header) for every upgrade a bridge on
  ## 127.0.0.1:`port`, started with its defaults, must refuse.
  let own = "http://127.0.0.1:" & $int(port)
  @[
    ("a foreign site", @["http://evil.example"], ""),
    ("a foreign site over https", @["https://evil.example"], ""),
    ("a DNS rebinding name", @["http://rebind.example:" & $int(port)],
     "rebind.example:" & $int(port)),
    ("a page on another loopback port",
     @["http://127.0.0.1:" & $otherPort(port)], ""),
    ("localhost on another port",
     @["http://localhost:" & $otherPort(port)], ""),
    ("its own address over https", @["https://127.0.0.1:" & $int(port)], ""),
    ("an opaque origin", @["null"], ""),
    ("an empty Origin", @[""], ""),
    ("its own and a foreign origin, comma-separated",
     @[own & ", http://evil.example"], ""),
    ("a foreign and its own origin, space-separated",
     @["http://evil.example " & own], ""),
  ]

proc admissionCases(port: Port): seq[(string, seq[string])] =
  ## (what, `Origin` values) for every upgrade such a bridge must admit.
  @[
    ("its own page", @["http://127.0.0.1:" & $int(port)]),
    ("its own page reached as localhost", @["http://localhost:" & $int(port)]),
    ("a client that sends no Origin", newSeq[string]()),
  ]

proc runAcceptLoop(server: Server) {.async.} =
  ## The accept loop, with the failure `close` causes swallowed.
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

proc pumpDispatcher(ms: int) =
  let deadline = epochTime() + float(ms) / 1000.0
  while epochTime() < deadline:
    if hasPendingOperations():
      poll(10)
    else:
      sleep(10)

proc newestSourceTime(): Time =
  result = getLastModificationTime(RepoRoot / "src" / "isonim_render_serve.nim")
  for f in walkDirRec(RepoRoot / "src"):
    let t = getLastModificationTime(f)
    if t > result: result = t

proc cliBinary(): string =
  ## The CLI compiled from this checkout's `src/` (the repo's `config.nims`
  ## applies), rebuilt whenever a source file is newer than the binary (it
  ## is untracked build output that survives a branch switch).
  if not fileExists(CliBinary) or
     newestSourceTime() > getLastModificationTime(CliBinary):
    let cmd = "nim c -d:release --threads:on --hints:off --warnings:off " &
              "--path:" & RepoRoot / "src" & " -o:" & CliBinary & " " &
              RepoRoot / "src" / "isonim_render_serve.nim"
    let exit = execShellCmd(cmd)
    doAssert exit == 0, "failed to build the CLI: " & cmd
  CliBinary

proc startCli(exe: string; args: openArray[string]): (Process, Port) =
  ## Start the CLI and read the port it reports on its first line.
  const Prefix = "isonim-render-serve listening on http://127.0.0.1:"
  let p = startProcess(exe, args = args, options = {poStdErrToStdOut})
  let line = p.outputStream.readLine()
  doAssert line.startsWith(Prefix), "unexpected first line: " & line
  let portEnd = line.find(' ', Prefix.len)
  doAssert portEnd > Prefix.len, "no port in: " & line
  (p, Port(parseInt(line[Prefix.len ..< portEnd])))

proc stopCli(p: Process) =
  p.terminate()
  discard p.waitForExit()
  p.close()

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-render-serve: refuses a WebSocket upgrade from a foreign origin":

  test "test_bridge_refuses_foreign_origin":
    when defined(windows):
      skip()
    else:
      # `makeStubConfig` sets neither `address` nor anything about who may
      # connect: the defaults apply.
      let server = newServer(makeStubConfig(0, backend = Backend,
                                            maxFrames = 1))
      server.listen()
      let port = server.boundPort()
      asyncCheck runAcceptLoop(server)
      for (what, origins, host) in refusalCases(port):
        checkpoint("refused: " & what & " " & $origins)
        checkRefused(waitFor upgrade(port, origins, host))
      for (what, origins) in admissionCases(port):
        checkpoint("admitted: " & what & " " & $origins)
        checkAdmitted(waitFor upgrade(port, origins))
      pumpDispatcher(200)
      server.close()

  test "test_bridge_cli_refuses_foreign_origin":
    when defined(windows):
      skip()
    else:
      let (p, port) = startCli(cliBinary(), ["--port", "0", "--backend",
                                             Backend, "--fps", "50"])
      for (what, origins, host) in refusalCases(port):
        checkpoint("refused: " & what & " " & $origins)
        checkRefused(waitFor upgrade(port, origins, host))
      for (what, origins) in admissionCases(port):
        checkpoint("admitted: " & what & " " & $origins)
        checkAdmitted(waitFor upgrade(port, origins))
      stopCli(p)
