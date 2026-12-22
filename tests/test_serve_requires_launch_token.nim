## test_serve_requires_launch_token — the bridge's HTTP side is
## isonim-tui-serve's server.
##
## The claims, against the production bridge in-process (stub frame
## source, `Port(0)`, bound on 127.0.0.1) and its command line:
##
##   1. A WebSocket upgrade that does not present this bridge's launch
##      token, as `isonim-tui-serve.token.<token>` in
##      `Sec-WebSocket-Protocol`, is answered `401` before the protocol
##      switch, and nothing follows: no `101`, no `hello`, no frames. That
##      covers no subprotocol, the bare `isonim-tui-serve`, a wrong token,
##      another bridge's token and two token entries. With the token the
##      `101` selects `isonim-tui-serve`, never names the token, and the
##      first message is the `hello` M packet. Each bridge has its own
##      token: 64 lowercase hex digits.
##   2. An upgrade whose `Origin` is neither the bridge's own nor in
##      `allowedOrigins` is answered `403` before the protocol switch, even
##      with the token. Its own origin, an `allowedOrigins` entry and no
##      `Origin` (a non-browser client) are admitted with the token.
##   3. Request bodies are bounded: a `Content-Length` above
##      `MaxRequestBody`, and chunks that together pass it, are each
##      answered `413` and the connection is closed.
##   4. The request head is read one way only: a second `Content-Length`,
##      a `Content-Length` list, `Content-Length` with `Transfer-Encoding`
##      and a header line with no colon are each answered `400`; a transfer
##      coding other than `chunked` is `501`.
##   5. The command line writes the token to `--token-file` (mode 0600)
##      before its listening line, prints the token nowhere when its output
##      is a pipe, and removes the file when it is stopped with SIGTERM.
##
## Real stack, no mocks: real sockets, the real CLI compiled from `src/`.

import std/[asyncdispatch, asyncnet, base64, json, nativesockets, net, os,
            osproc, streams, strutils, tempfiles, times, unittest]
from std/posix import Stat, stat

import isonim_render_serve
from isonim_tui_serve import MaxRequestBody
import ./ws_test_client

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits; the healthy path answers at once.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_requires_launch_token_cli"
    ## Matches the `tests/test_*` ignore pattern.

  Prefix = "isonim-tui-serve.token."

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc runAcceptLoop(server: Server) {.async.} =
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

proc startBridge(allowedOrigins: seq[string] = @[]): Server =
  var cfg = makeStubConfig(0, backend = "token-probe")
  cfg.allowedOrigins = allowedOrigins
  result = newServer(cfg)
  result.listen()
  doAssert result.boundAddress() == "127.0.0.1"
  asyncCheck runAcceptLoop(result)

proc converse(port: Port; request: string;
              untilClose: bool): Future[string] {.async.} =
  ## Send `request`; read until the reply's header is complete (plus what
  ## arrived with it), or, with `untilClose`, until the server closes the
  ## connection or `ReplyTimeoutMs` passes with nothing new.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", port)
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  while untilClose or "\r\n\r\n" notin result:
    let chunk = recvSome(fd, 65536)
    if not await withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0:
      break
    result.add(data)
  sock.close()

proc upgrade(port: Port; protocols = ""; origin = ""): string =
  ## An upgrade with the given `Sec-WebSocket-Protocol` and `Origin`
  ## (each omitted when empty). Reads until the server closes, or for the
  ## reply timeout: a refused upgrade gets the refusal and nothing else.
  var req = "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $int(port) & "\r\n" &
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
            "Sec-WebSocket-Key: " & encode("0123456789abcdef") & "\r\n" &
            "Sec-WebSocket-Version: 13\r\n"
  if protocols.len > 0: req.add("Sec-WebSocket-Protocol: " & protocols & "\r\n")
  if origin.len > 0: req.add("Origin: " & origin & "\r\n")
  waitFor converse(port, req & "\r\n", untilClose = false)

proc refused(port: Port; request: string): string =
  ## A request the server refuses: read until it closes the connection.
  waitFor converse(port, request, untilClose = true)

proc post(headerLines: string; body = ""): string =
  "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n" & headerLines & "\r\n" & body

proc helloBackend(port: Port; token: string; origin = ""): string =
  ## Upgrade with `token` (and `origin`), and return the backend the first
  ## message, the `hello` M packet, announces.
  proc run(): Future[string] {.async.} =
    let sock = newAsyncSocket()
    await sock.connect("127.0.0.1", port)
    var req = "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $int(port) & "\r\n" &
              "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
              "Sec-WebSocket-Key: " & encode("0123456789abcdef") & "\r\n" &
              "Sec-WebSocket-Protocol: " & launchTokenProtocolHeader(token) &
              "\r\nSec-WebSocket-Version: 13\r\n"
    if origin.len > 0: req.add("Origin: " & origin & "\r\n")
    await sock.send(req & "\r\n")
    let fd = AsyncFD(getFd(sock))
    var resp = ""
    while "\r\n\r\n" notin resp:
      let chunk = await recvSome(fd, 4096)
      if chunk.len == 0: break
      resp.add(chunk)
    doAssert resp.startsWith("HTTP/1.1 101"), "upgrade refused: " & resp
    let head = resp[0 ..< resp.find("\r\n\r\n")]
    doAssert "Sec-WebSocket-Protocol: isonim-tui-serve\r\n" in head & "\r\n",
      "the 101 does not select isonim-tui-serve: " & head
    doAssert token notin head, "the 101 names the token"
    var dec = initWsFrameDecoder()
    dec.feed(resp[resp.find("\r\n\r\n") + 4 .. ^1])
    var msg = dec.popMessage()
    var polls = 0
    while not msg.complete and polls < 200:
      let chunk = await recvSome(fd, 16384)
      if chunk.len == 0: break
      dec.feed(chunk)
      msg = dec.popMessage()
      inc polls
    sock.close()
    doAssert msg.complete, "no message after the upgrade"
    result = parseJson(decodeMeta(stringToBytes(msg.payload)).json)[
      "backend"].getStr
  waitFor run()

proc pumpDispatcher(ms: int) =
  let deadline = epochTime() + float(ms) / 1000.0
  while epochTime() < deadline:
    if hasPendingOperations():
      poll(10)
    else:
      sleep(10)

proc newestSourceTime(): times.Time =
  result = getLastModificationTime(RepoRoot / "src" / "isonim_render_serve.nim")
  for f in walkDirRec(RepoRoot / "src"):
    let t = getLastModificationTime(f)
    if t > result: result = t

proc cliBinary(): string =
  ## The CLI compiled from this checkout's `src/`, rebuilt whenever a source
  ## file is newer than the binary.
  if not fileExists(CliBinary) or
     newestSourceTime() > getLastModificationTime(CliBinary):
    let cmd = "nim c -d:release --threads:on --hints:off --warnings:off " &
              "--path:" & RepoRoot / "src" & " -o:" & CliBinary & " " &
              RepoRoot / "src" / "isonim_render_serve.nim"
    let exit = execShellCmd(cmd)
    doAssert exit == 0, "failed to build the CLI: " & cmd
  CliBinary

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-render-serve: the launch token and isonim-tui-serve's checks":

  test "test_serve_upgrade_without_the_launch_token_is_refused":
    let server = startBridge()
    let other = startBridge()
    let port = server.boundPort()
    let token = server.launchToken()
    check token.len == 64
    check token == token.toLowerAscii()
    for c in token: check c in HexDigits
    check other.launchToken() != token
    for protocols in ["", "isonim-tui-serve",
                      launchTokenProtocolHeader("0".repeat(64)),
                      launchTokenProtocolHeader(other.launchToken()),
                      launchTokenProtocolHeader(token) & ", " & Prefix & token]:
      checkpoint("protocols: " & protocols)
      let reply = upgrade(port, protocols)
      check reply.startsWith("HTTP/1.1 401")
      check "101 Switching" notin reply
      check "hello" notin reply
      check token notin reply
    check helloBackend(port, token) == "token-probe"
    pumpDispatcher(100)
    server.close()
    other.close()

  test "test_serve_upgrade_from_a_foreign_origin_is_refused":
    let server = startBridge(@["http://pages.example:8443"])
    let port = server.boundPort()
    let token = server.launchToken()
    for origin in ["http://evil.example", "null",
                   "http://127.0.0.1:" & $(int(port) + 1),
                   "http://pages.example:8444"]:
      checkpoint("origin: " & origin)
      let reply = upgrade(port, launchTokenProtocolHeader(token), origin)
      check reply.startsWith("HTTP/1.1 403")
      check "101 Switching" notin reply
    for origin in ["http://127.0.0.1:" & $int(port),
                   "http://localhost:" & $int(port),
                   "http://pages.example:8443", ""]:
      checkpoint("origin: " & origin)
      check helloBackend(port, token, origin) == "token-probe"
    pumpDispatcher(100)
    server.close()

  test "test_serve_request_bodies_are_bounded":
    let server = startBridge()
    let port = server.boundPort()
    let tooLong = refused(port, post("Content-Length: " &
                                     $(MaxRequestBody + 1) & "\r\n"))
    check tooLong.startsWith("HTTP/1.1 413")
    let half = MaxRequestBody div 2 + 1
    let chunks = refused(port, post("Transfer-Encoding: chunked\r\n",
                                    toHex(half).strip(chars = {'0'},
                                      trailing = false) & "\r\n" &
                                    "a".repeat(half) & "\r\n" &
                                    toHex(half).strip(chars = {'0'},
                                      trailing = false) & "\r\n"))
    check chunks.startsWith("HTTP/1.1 413")
    pumpDispatcher(100)
    server.close()

  test "test_serve_request_head_is_read_one_way":
    let server = startBridge()
    let port = server.boundPort()
    for (lines, status) in [
        ("Content-Length: 5\r\nContent-Length: 5\r\n", "400"),
        ("Content-Length: 5, 10\r\n", "400"),
        ("Content-Length: 5\r\nTransfer-Encoding: chunked\r\n", "400"),
        ("no colon here\r\nContent-Length: 5\r\n", "400"),
        ("Transfer-Encoding: gzip\r\n", "501")]:
      checkpoint("head: " & lines.escape)
      let reply = refused(port, post(lines, "hello"))
      check reply.startsWith("HTTP/1.1 " & status)
    pumpDispatcher(100)
    server.close()

  test "test_serve_cli_writes_the_token_file_and_never_prints_the_token":
    when defined(windows):
      skip()
    else:
      let exe = cliBinary()
      let dir = createTempDir("render-serve-token-", "")
      defer: removeDir(dir)
      let tokenFile = dir / "launch.token"
      let p = startProcess(exe, args = ["--port", "0", "--token-file",
                                        tokenFile],
                           options = {poStdErrToStdOut})
      let line = p.outputStream.readLine()
      check line.startsWith(
        "isonim-render-serve listening on http://127.0.0.1:")
      check fileExists(tokenFile)
      let text = readFile(tokenFile)
      check text.len == 65 and text.endsWith("\n")
      let token = text.strip()
      check token notin line
      var st: Stat
      check stat(tokenFile.cstring, st) == 0
      check (int(st.st_mode) and 0o777) == 0o600
      let second = p.outputStream.readLine()
      check second == "isonim-render-serve launch token in " & tokenFile
      # The token the file holds is the one the bridge requires.
      let port = Port(parseInt(line.split(':')[2].split(' ')[0]))
      check helloBackend(port, token) == "stub"
      check upgrade(port).startsWith("HTTP/1.1 401")
      p.terminate()
      discard p.waitForExit()
      let rest = p.outputStream.readAll()
      check token notin rest
      check not fileExists(tokenFile)
      p.close()
