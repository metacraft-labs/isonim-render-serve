## ws_test_client — shared helpers for the bridge integration tests.
## Spins up a server on an ephemeral port and provides a hand-rolled
## WebSocket client built on `asyncnet`.
##
## Every test reaches the bridge through `connectWs`, and reads from the
## socket through the decoder `clientStateFor(sock)` returns. The two go
## together because of how the bridge opens a connection: it writes the
## `101 Switching Protocols` response and then, at once, the `hello` M
## packet (isonim-tui-serve's handshake, then the bridge's `bridgeOnce`).
## Both often arrive in the same `recv` as the response headers, and on a
## loaded or slow host they nearly always do. The bytes after the header terminator
## are therefore the start of the frame stream, not part of the response.
## `connectWs` keeps them and feeds them to the connection's decoder
## before the test reads anything else, so the `hello` packet (and any
## frame behind it) is never lost and the decoder never starts parsing in
## the middle of a frame. `tests/test_ws_test_client_keeps_early_bytes.nim`
## checks this against a server that sends the response and two frames in
## one write.
##
## The opening handshake is RFC 6455 §4.1 (client requirements) and §4.2.2
## (the server's response):
## https://www.rfc-editor.org/rfc/rfc6455#section-4
##
## Every upgrade must present the bridge's launch token (isonim-tui-serve's
## handshake, which the bridge uses). `startServer` records each server's
## token under its port, and `connectWs` presents the token recorded for
## the port it connects to, unless it is given one.

import std/[asyncdispatch, asyncnet, base64, nativesockets, net,
            random, strutils, tables]

import isonim_render_serve

proc pickPort*(): int =
  ## Best-effort ephemeral-port selection. Bind a temporary socket
  ## to port 0; read the kernel-assigned port back; close. The
  ## bind→close→listen window is short enough for the tests.
  let s = newSocket()
  s.bindAddr(Port(0))
  let p = s.getLocalAddr()[1]
  s.close()
  int(p)

proc portBindable(port: Port; address: string; domain: Domain): bool =
  ## Whether a fresh socket can bind `address:port` right now. No
  ## SO_REUSEADDR, so any socket holding the port on an overlapping
  ## address makes it fail.
  let s = newSocket(domain)
  try:
    s.bindAddr(port, address)
    result = true
  except OSError:
    result = false
  finally:
    s.close()

const PickPortFreeOnAttempts* = 64
  ## How many ports `pickPortFreeOn` tries before it gives up. The kernel
  ## already hands out a port free on both families, so the re-check below
  ## rarely fails; the bound only turns a host with no such port into an
  ## error instead of a loop.

proc pickDualStackPort(): Port =
  ## Bind a socket to port 0 on the IPv6 wildcard and read the port back.
  ## On Linux and macOS the socket is dual-stack by default (IPV6_V6ONLY
  ## off), so it conflicts with a holder of the port on either family, and
  ## the kernel picks a port free on both. Where the default differs, the
  ## caller's re-check of both families still decides.
  let s = newSocket(Domain.AF_INET6)
  try:
    s.bindAddr(Port(0), "::")
    result = s.getLocalAddr()[1]
  finally:
    s.close()

proc pickPortFreeOn*(ipv6: bool;
                     attempts = PickPortFreeOnAttempts): int =
  ## `pickPort`, for a test that later asserts the port is still free on
  ## every address family it checks. `pickPort` proves the port free on
  ## the IPv4 wildcard only. IPv4 and IPv6 ports are separate namespaces,
  ## so another process on the host can already hold that port on IPv6,
  ## and a later "still free on `::`" check would then fail although the
  ## code under test bound nothing. Retrying `pickPort` does not help: the
  ## kernel can keep handing back the same port. With `ipv6`, the kernel
  ## picks the port for a dual-stack socket instead, and the port is
  ## returned only once binds on both the IPv4 (`0.0.0.0`) and the IPv6
  ## (`::`) wildcard succeed. Raises `OSError` when `attempts` ports were
  ## not enough.
  for _ in 0 ..< attempts:
    let p = if ipv6: pickDualStackPort() else: Port(pickPort())
    if portBindable(p, "0.0.0.0", Domain.AF_INET) and
        (not ipv6 or portBindable(p, "::", Domain.AF_INET6)):
      return int(p)
  raise newException(OSError, "pickPortFreeOn: no port free on both " &
    "the IPv4 and the IPv6 wildcard after " & $attempts & " attempts")

proc randMaskKey*(): array[4, byte] =
  for i in 0 ..< 4: result[i] = byte(rand(0 .. 255))

proc recvSome*(fd: AsyncFD; size: int): Future[string] {.async.} =
  var buf = newString(size)
  let n = await asyncdispatch.recvInto(fd, addr buf[0], size)
  if n <= 0: return ""
  buf.setLen(n)
  result = buf

const HeaderTerminator = "\r\n\r\n"

proc handshake*(s: AsyncSocket; host: string;
                port: int; protocols = ""): Future[string] {.async.} =
  ## Send the upgrade request on the connected socket `s`, wait for the
  ## complete response header and require `101`. Returns every byte the
  ## server sent after the header terminator: the beginning of the frame
  ## stream, possibly empty, possibly ending inside a frame. The caller
  ## must feed it to its frame decoder before reading from the socket;
  ## `connectWs` does that.
  let key = encode("0123456789abcdef0123")
  let req = "GET / HTTP/1.1\r\n" &
            "Host: " & host & ":" & $port & "\r\n" &
            "Upgrade: websocket\r\n" &
            "Connection: Upgrade\r\n" &
            "Sec-WebSocket-Key: " & key & "\r\n" &
            (if protocols.len > 0: "Sec-WebSocket-Protocol: " & protocols & "\r\n"
             else: "") &
            "Sec-WebSocket-Version: 13\r\n\r\n"
  await s.send(req)
  let fd = AsyncFD(getFd(s))
  var resp = ""
  while not resp.contains(HeaderTerminator):
    let chunk = await recvSome(fd, 4096)
    if chunk.len == 0: break
    resp.add(chunk)
  let terminatorAt = resp.find(HeaderTerminator)
  doAssert terminatorAt >= 0 and resp.startsWith("HTTP/1.1 101"),
    "handshake failed: " & resp
  result = resp[terminatorAt + HeaderTerminator.len .. ^1]

proc sendBinaryFrame*(sock: AsyncSocket; payload: string) {.async.} =
  let mask = randMaskKey()
  let frame = encodeWsClientFrame(wsOpBinary, payload, mask)
  await sock.send(frame)

type
  WsClientState* = ref object
    dec*: WsFrameDecoder

proc newWsClientState(): WsClientState =
  WsClientState(dec: initWsFrameDecoder())

# A recv() on the socket can return MORE bytes than the frames a single
# drain consumes (the bridge streams 256×256 F frames of ~256 KB while
# the client reads in 16 KiB chunks), and the handshake's last recv can
# carry the first frames too (see the module header). Those surplus bytes
# live in the `WsFrameDecoder.buf` of the connection's `WsClientState`. A
# decoder created anywhere else would start without them: it would miss
# the `hello` packet, or start parsing mid-frame and mis-read payload
# bytes as a frame header (whose 4-bit opcode has no `WsOpcode`
# representant → RangeDefect). So the decoder state is created by
# `connectWs`, keyed on the socket, and lives for the connection's
# lifetime; `newWsClientState` is private to keep it that way.
var perSocketState = initTable[int, WsClientState]()

var tokenByPort = initTable[int, string]()
  ## The launch token of each server `startServer` started, by port.

proc rememberToken*(server: Server) =
  ## Record `server`'s launch token under its bound port, for `connectWs`.
  tokenByPort[int(server.boundPort())] = server.launchToken()

proc connectWs*(port: int; token = ""): Future[AsyncSocket] {.async.} =
  ## Connect to `127.0.0.1:port` and complete the opening handshake,
  ## presenting `token`, or the token `rememberToken` recorded for `port`.
  ## The connection's decoder (`clientStateFor`) starts out holding the
  ## frame bytes that arrived together with the `101` response.
  let presented = if token.len > 0: token else: tokenByPort.getOrDefault(port)
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", Port(port))
  let early = await handshake(sock, "127.0.0.1", port,
                              launchTokenProtocolHeader(presented))
  let state = newWsClientState()
  state.dec.feed(early)
  # A fresh entry REPLACES whatever an earlier, closed socket with the
  # same file descriptor left behind: the kernel reuses descriptor
  # numbers, and a stale decoder would hand that connection's leftover
  # bytes to this one.
  perSocketState[int(getFd(sock))] = state
  result = sock

proc clientStateFor*(sock: AsyncSocket): WsClientState =
  ## Return the `WsClientState` bound to `sock` by `connectWs`. Reusing it
  ## across successive `recvOneMessage` / drain calls preserves the
  ## decoder's byte buffer, so no frame is dropped or split at a drain
  ## boundary. Keyed on the socket's raw file descriptor (an
  ## `AsyncSocket` is a ref with no `hash`).
  result = perSocketState.getOrDefault(int(getFd(sock)))
  doAssert not result.isNil,
    "no decoder for this socket: open it with connectWs"

proc recvOneMessage*(sock: AsyncSocket;
                     state: WsClientState;
                     timeoutPolls: int = 200): Future[WsMessage] {.async.} =
  let fd = AsyncFD(getFd(sock))
  var msg = state.dec.popMessage()
  if msg.complete: return msg
  var attempts = 0
  while not msg.complete and attempts < timeoutPolls:
    let chunk = await recvSome(fd, 16384)
    if chunk.len == 0: break
    state.dec.feed(chunk)
    msg = state.dec.popMessage()
    inc attempts
  result = msg

proc startServer*(cfg: BridgeConfig): Server =
  ## Spawn the server task on the dispatcher; return the server
  ## handle so the caller can shut it down.
  let server = newServer(cfg)
  proc task() {.async.} =
    try: await server.serve() except CatchableError: discard
  asyncCheck task()
  # Drive the dispatcher long enough for the listen socket to bind.
  for i in 0 .. 5: poll(50)
  rememberToken(server)
  server

proc makeStubConfig*(port: int; backend = "stub"; fps = 20;
                     maxFrames = 0): BridgeConfig =
  BridgeConfig(
    port: Port(port),
    staticDir: ".",
    backend: backend,
    frameIntervalMs: max(1, 1000 div fps),
    maxFrames: maxFrames,
    inputSink: newBufferedInputSink().toAny(),
    frameSource: newStubFrameSource(256, 256).toAny())

proc makeStubConfigWithSink*(port: int; sink: BufferedInputSink;
                             backend = "stub"; fps = 20;
                             maxFrames = 0): BridgeConfig =
  ## Variant of `makeStubConfig` that lets the test keep a typed
  ## handle on the underlying `BufferedInputSink` so it can assert
  ## the captured event log directly (the broadened
  ## `BridgeConfig.inputSink` field hides the concrete sink behind a
  ## polymorphic wrapper).
  BridgeConfig(
    port: Port(port),
    staticDir: ".",
    backend: backend,
    frameIntervalMs: max(1, 1000 div fps),
    maxFrames: maxFrames,
    inputSink: sink.toAny(),
    frameSource: newStubFrameSource(256, 256).toAny())
