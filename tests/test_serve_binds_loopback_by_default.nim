## test_serve_binds_loopback_by_default — where the bridge listens, and who
## may talk to it.
##
## The claims:
##
##   1. A bridge whose config leaves `address` unset listens on loopback.
##      The verdict is read back from the listening socket itself
##      (`boundAddress`, i.e. `getsockname`), not from the config field, so
##      a default that the config reports but the bind ignores is caught.
##   2. Every form of non-loopback address (`""`, `0.0.0.0`, `::`, a
##      non-loopback IPv4 or IPv6 address, a host name other than
##      `localhost`) with no `authCheck` is refused by `listen` and by
##      `serve` with `NonLoopbackBindError` (the type is checked, so a bind
##      failure cannot pass for a refusal), and nothing is bound: the port
##      is still free afterwards. A positive control shows the probe does
##      see a port the bridge holds. Other loopback forms (`127.0.0.2`,
##      `localhost`, `::1` where available) start without a check.
##   3. With an `authCheck` configured, a non-loopback address is accepted,
##      and the check decides every request: `false` answers 403 to a plain
##      HTTP request and to a WebSocket upgrade (no `101`, no `hello`, no
##      frames); `true` lets both through and the upgrade receives `hello`.
##   4. The command-line binary refuses a non-loopback `--address` with a
##      non-zero exit and says why, and with no `--address` reports a
##      loopback "listening on" line.
##   5. `isLoopbackAddress` accepts 127.0.0.0/8, `::1` and `localhost`, and
##      nothing else.
##   6. The pages that may open the WebSocket: the bridge's own origins
##      follow the address and port read back from the socket, a listed
##      origin (`allowedOrigins`, the CLI's `--allow-origin`) is admitted in
##      whatever spelling names it, an unlisted one is refused, and an entry
##      that is not an origin is refused by `listen`, `serve` and the CLI
##      before anything is bound. `normalizeOrigin` gives an origin the form
##      a browser sends. (That a default bridge refuses a foreign page at
##      all is `test_bridge_refuses_foreign_origin`.)
##
## Real stack, no mocks: the production bridge in-process with the stub
## frame source (no renderer shim), real sockets, the shared hand-rolled
## WebSocket client, and the real CLI binary compiled from `src/`.

import std/[asyncdispatch, asynchttpserver, asyncnet, base64, json, net, os,
            osproc, streams, strutils, times, unittest]

import isonim_render_serve
import ./ws_test_client

const
  ReplyTimeoutMs = 10_000
    ## Bounds how long a failing run waits for a reply; the healthy path
    ## answers at once.

  RepoRoot = currentSourcePath().parentDir.parentDir

  CliBinary = RepoRoot / "tests" / "test_serve_binds_loopback_by_default_cli"
    ## Matches the `tests/test_*` ignore pattern, like the other compiled
    ## test binaries.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

proc pumpDispatcher(ms: int) =
  let deadline = epochTime() + float(ms) / 1000.0
  while epochTime() < deadline:
    if hasPendingOperations():
      poll(10)
    else:
      sleep(10)

proc portIsFree(port: Port; address: string;
                domain = Domain.AF_INET): bool =
  ## Whether a fresh socket can bind `address:port`. No SO_REUSEADDR, so a
  ## listener on the port (on any interface that overlaps) makes it fail.
  let s = newSocket(domain)
  try:
    s.bindAddr(port, address)
    result = true
  except OSError:
    result = false
  finally:
    s.close()

proc ipv6LoopbackAvailable(): bool =
  ## Whether this host can bind `::1` at all (IPv6 may be disabled).
  try:
    result = portIsFree(Port(0), "::1", Domain.AF_INET6)
  except CatchableError:
    result = false

const NonLoopbackForms = ["", "0.0.0.0", "::", "10.0.0.1", "192.0.2.1",
                          "2001:db8::1", "example.invalid"]
  ## Every form of a non-loopback address the refusal must cover: every
  ## interface (IPv4 and IPv6), specific non-loopback IPv4 and IPv6
  ## addresses (ones this host need not own: only the refusal's exception
  ## type is accepted, so a bind failure cannot pass for a refusal), and a
  ## host name other than `localhost`.

proc exchange(port: Port; request: string;
              untilClose: bool): Future[string] {.async.} =
  ## Send `request` to 127.0.0.1:`port`. Return the reply up to the end of
  ## its header (plus whatever arrived with it), or, with `untilClose`,
  ## everything until the server closes the connection.
  let sock = newAsyncSocket()
  await sock.connect("127.0.0.1", port)
  await sock.send(request)
  let fd = AsyncFD(getFd(sock))
  var resp = ""
  while untilClose or "\r\n\r\n" notin resp:
    let chunk = recvSome(fd, 4096)
    if not await withTimeout(chunk, ReplyTimeoutMs):
      chunk.callback = proc () = discard
      break
    let data = chunk.read()
    if data.len == 0:
      break
    resp.add(data)
  sock.close()
  result = resp

proc httpGet(port: Port): string =
  waitFor exchange(port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                         "Connection: close\r\n\r\n", untilClose = true)

proc wsUpgradeRaw(port: Port): string =
  waitFor exchange(port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                         "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
                         "Sec-WebSocket-Key: " &
                         encode("0123456789abcdef") & "\r\n" &
                         "Sec-WebSocket-Version: 13\r\n\r\n",
                   untilClose = false)

proc wsUpgradeFrom(port: Port; origin: string): string =
  ## The reply to a WebSocket upgrade sent by a page of `origin`, up to the
  ## end of its header.
  waitFor exchange(port, "GET / HTTP/1.1\r\nHost: 127.0.0.1:" & $int(port) &
                         "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" &
                         "Sec-WebSocket-Key: " &
                         encode("0123456789abcdef") & "\r\n" &
                         "Sec-WebSocket-Version: 13\r\n" &
                         "Origin: " & origin & "\r\n\r\n",
                   untilClose = false)

proc reportedPort(line: string): Port =
  ## The port in the CLI's "listening on" line.
  const Prefix = "isonim-render-serve listening on http://127.0.0.1:"
  doAssert line.startsWith(Prefix), "unexpected first line: " & line
  let portEnd = line.find(' ', Prefix.len)
  doAssert portEnd > Prefix.len, "no port in: " & line
  Port(parseInt(line[Prefix.len ..< portEnd]))

proc runAcceptLoop(server: Server) {.async.} =
  ## The accept loop, with the failure `close` causes swallowed.
  try:
    await server.acceptLoop()
  except CatchableError:
    discard

type
  Gate = ref object
    allow: bool
    checks: int

proc gatedCheck(gate: Gate): AuthCheck =
  ## An authentication check that counts its calls and answers `gate.allow`.
  ## Built in a proc so the closure captures a parameter rather than a
  ## test-level global, which would not be GC-safe.
  result = proc (req: Request): bool {.closure, gcsafe.} =
    inc gate.checks
    gate.allow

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

proc runCliToExit(exe: string; args: openArray[string]): tuple[
    output: string, exitCode: int] =
  ## Run the CLI and collect its combined output. Bounded: a CLI that keeps
  ## running (one that bound the socket instead of refusing) is stopped and
  ## reported with exit code 0, which the caller's checks reject.
  let p = startProcess(exe, args = args, options = {poStdErrToStdOut})
  let deadline = epochTime() + float(ReplyTimeoutMs) / 1000.0
  var code = p.peekExitCode()
  while code == -1 and epochTime() < deadline:
    sleep(20)
    code = p.peekExitCode()
  if code == -1:
    p.terminate()
    discard p.waitForExit()
    code = 0
  result = (p.outputStream.readAll(), code)
  p.close()

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "isonim-render-serve: binds loopback by default":

  test "test_serve_binds_loopback_by_default":
    when defined(windows):
      skip()
    else:
      # `makeStubConfig` does not set `address`: the default applies.
      let server = newServer(makeStubConfig(0))
      server.listen()
      # Read back from the socket, not from `cfg.address`.
      check server.boundAddress() == "127.0.0.1"
      check int(server.boundPort()) != 0
      # Positive control for the probe used by the refusal test below: a
      # port the bridge holds is not free.
      check not portIsFree(server.boundPort(), "127.0.0.1")
      server.close()

  test "test_serve_default_address_is_loopback_in_every_construction":
    check BridgeConfig().address == "127.0.0.1"
    check BridgeConfig(port: Port(8765), staticDir: "static").address ==
      "127.0.0.1"
    check default(BridgeConfig).address == "127.0.0.1"
    # A config that is declared but never constructed is zero-initialised
    # (Nim applies field defaults to constructors and `default`, not to a
    # bare `var`): its address is "", which `listen` refuses rather than
    # binding every interface.
    var declared: BridgeConfig
    expect NonLoopbackBindError:
      requireBindAllowed(declared)
    check DefaultAddress == "127.0.0.1"

  test "test_serve_refuses_non_loopback_without_auth_check":
    when defined(windows):
      skip()
    else:
      let probeV6 = ipv6LoopbackAvailable()
      for address in NonLoopbackForms:
        checkpoint("address: \"" & address & "\"")
        # The port must start free on every family checked below, or a
        # port another process holds on IPv6 would fail the "still free"
        # check although the bridge bound nothing.
        let port = Port(pickPortFreeOn(ipv6 = probeV6))
        var cfg = makeStubConfig(int(port))
        cfg.address = address
        let server = newServer(cfg)
        expect NonLoopbackBindError:
          server.listen()
        # Should the refusal ever be missing, release the socket so the
        # checks below fail instead of the port staying taken.
        server.close()
        # Nothing was bound: the port is still free on every interface.
        check portIsFree(port, "0.0.0.0")
        if probeV6:
          check portIsFree(port, "::", Domain.AF_INET6)
        # `serve` refuses as well, synchronously: the future it returns has
        # already failed. Never `waitFor` it, which would accept forever
        # should the refusal be missing.
        let served = server.serve()
        check served.failed
        if served.failed:
          expect NonLoopbackBindError:
            served.read()
        else:
          served.callback = proc () = discard
          server.close()
        check portIsFree(port, "0.0.0.0")

  test "test_serve_loopback_forms_start_without_auth_check":
    when defined(windows):
      skip()
    else:
      # Other loopback forms need no check either; each is read back from
      # the bound socket. Linux routes all of 127.0.0.0/8 to loopback;
      # `::1` is tried only when the host has IPv6 loopback.
      var forms = @[("127.0.0.2", "127.0.0.2"), ("localhost", "127.0.0.1"),
                    ("LOCALHOST", "127.0.0.1")]
      if ipv6LoopbackAvailable():
        forms.add(("::1", "::1"))
      for (address, expected) in forms:
        checkpoint("address: " & address)
        var cfg = makeStubConfig(0)
        cfg.address = address
        let server = newServer(cfg)
        server.listen()
        check server.boundAddress() == expected
        check int(server.boundPort()) != 0
        server.close()

  test "test_serve_non_loopback_with_auth_check_gates_every_request":
    when defined(windows):
      skip()
    else:
      let gate = Gate(allow: false)
      let staticDir = getTempDir() / ("isonim_render_serve_auth_" &
                                      $getCurrentProcessId())
      createDir(staticDir)
      writeFile(staticDir / "index.html", "served")
      defer: removeDir(staticDir)
      var cfg = makeStubConfig(0, backend = "auth-probe")
      cfg.address = "0.0.0.0"
      cfg.staticDir = staticDir
      cfg.authCheck = gatedCheck(gate)
      let server = newServer(cfg)
      server.listen()
      check server.boundAddress() == "0.0.0.0"
      let port = server.boundPort()
      asyncCheck runAcceptLoop(server)

      # Rejected: a plain request and an upgrade both get 403, and the
      # upgrade gets nothing after it (no `101`, no `hello`, no frames).
      let denied = httpGet(port)
      check denied.startsWith("HTTP/1.1 403")
      let deniedWs = wsUpgradeRaw(port)
      check deniedWs.startsWith("HTTP/1.1 403")
      check "101 Switching" notin deniedWs
      check gate.checks == 2

      # Admitted: the page is served, and the upgrade completes and
      # receives the `hello` M packet first.
      gate.allow = true
      let served = httpGet(port)
      check served.startsWith("HTTP/1.1 200")
      check served.endsWith("served")
      proc hello(): Future[string] {.async.} =
        let sock = await connectWs(int(port))
        let msg = await recvOneMessage(sock, clientStateFor(sock))
        sock.close()
        doAssert msg.complete, "no message after the upgrade"
        return parseJson(decodeMeta(stringToBytes(msg.payload)).json)[
          "backend"].getStr
      check waitFor(hello()) == "auth-probe"
      check gate.checks == 4
      pumpDispatcher(200)
      server.close()

  test "test_serve_cli_refuses_non_loopback_and_reports_loopback":
    when defined(windows):
      skip()
    else:
      let exe = cliBinary()
      for address in ["0.0.0.0", ""]:
        let (output, exitCode) = runCliToExit(
          exe, ["--address", address, "--port", "0"])
        check exitCode != 0
        check "requires an authentication check" in output
        check "listening on http" notin output

      let help = execCmdEx(quoteShellCommand([exe, "--help"]))
      check help.exitCode == 0
      check "authentication check" in help.output

      let p = startProcess(exe, args = ["--port", "0"],
                           options = {poStdErrToStdOut})
      let line = p.outputStream.readLine()
      check line.startsWith(
        "isonim-render-serve listening on http://127.0.0.1:")
      check " (stub " in line
      check ":0 " notin line
      p.terminate()
      discard p.waitForExit()
      p.close()

  test "test_serve_is_loopback_address":
    for a in ["127.0.0.1", "127.1.2.3", "127.255.255.255", "::1",
              "localhost", "LocalHost"]:
      check isLoopbackAddress(a)
    for a in ["", "0.0.0.0", "::", "192.168.1.10", "10.0.0.1",
              "128.0.0.1", "::2", "example.com", "localhost.example.com"]:
      check not isLoopbackAddress(a)

suite "isonim-render-serve: pages that may open the WebSocket":

  test "test_serve_normalize_origin":
    # The form a browser sends is kept as it is.
    for origin in ["http://127.0.0.1:8765", "http://localhost:8091",
                   "https://editor.example", "http://[::1]:8765",
                   "http://[2001:db8::1:0:0:1]", "tauri://localhost",
                   "http://my_host.local:1"]:
      checkpoint(origin)
      check normalizeOrigin(origin) == origin
    # Another spelling of the same origin gets the browser's.
    for (written, canonical) in [
        ("HTTP://LocalHost:8091", "http://localhost:8091"),
        ("http://localhost:8091/", "http://localhost:8091"),
        ("  http://localhost:8091\t", "http://localhost:8091"),
        ("http://localhost:80", "http://localhost"),
        ("https://editor.example:443", "https://editor.example"),
        ("http://editor.example:443", "http://editor.example:443"),
        ("http://localhost:08091", "http://localhost:8091"),
        ("http://[0:0:0:0:0:0:0:1]:8765", "http://[::1]:8765"),
        ("http://[2001:DB8:0:0:1:0:0:1]", "http://[2001:db8::1:0:0:1]")]:
      checkpoint(written)
      check normalizeOrigin(written) == canonical
    # Not an origin.
    for written in ["", "null", "localhost:8091", "//localhost:8091",
                    "1http://localhost", "http://", "http://:8091",
                    "http://localhost:", "http://localhost:0",
                    "http://localhost:65536", "http://localhost:123456",
                    "http://localhost:80a", "http://localhost:8091/editor",
                    "http://localhost:8091?x=1", "http://localhost:8091#top",
                    "http://user@localhost:8091", "http://*.example",
                    "http://*", "http://local host", "http://localhost%2f:1",
                    "http://::1:8765", "http://[::1", "http://[::1]8765",
                    "http://[127.0.0.1]:8765", "http://a:1:2"]:
      checkpoint(written)
      check normalizeOrigin(written) == ""

  test "test_serve_own_origins_follow_the_bound_socket":
    when defined(windows):
      skip()
    else:
      # (address, the hosts of the bridge's own page). `localhost` binds
      # 127.0.0.1, read back from the socket like every other form.
      var forms = @[("127.0.0.1", @["127.0.0.1", "localhost"]),
                    ("localhost", @["127.0.0.1", "localhost"]),
                    ("127.0.0.2", @["127.0.0.2"])]
      if ipv6LoopbackAvailable():
        forms.add(("::1", @["[::1]", "localhost"]))
      for (address, hosts) in forms:
        checkpoint("address: " & address)
        var cfg = makeStubConfig(0)
        cfg.address = address
        let server = newServer(cfg)
        check server.admittedOrigins().len == 0
        server.listen()
        var expected: seq[string]
        for host in hosts:
          expected.add("http://" & host & ":" & $int(server.boundPort()))
        check server.admittedOrigins() == expected
        server.close()
        check server.admittedOrigins().len == 0
      # Every interface (which needs an authentication check): its own page
      # is the one reached on loopback; a page under any other name, a LAN
      # address of this host for instance, must be listed.
      var cfg = makeStubConfig(0)
      cfg.address = "0.0.0.0"
      cfg.authCheck = gatedCheck(Gate(allow: true))
      let server = newServer(cfg)
      server.listen()
      let port = $int(server.boundPort())
      check server.admittedOrigins() == @["http://127.0.0.1:" & port,
                                          "http://localhost:" & port]
      server.close()

  test "test_serve_allowed_origins_admit_listed_pages_only":
    when defined(windows):
      skip()
    else:
      var cfg = makeStubConfig(0, backend = "origin-list", maxFrames = 1)
      # Listed as a person might write them: case, a trailing `/`, the
      # default port, and the same origin twice.
      cfg.allowedOrigins = @["http://localhost:8091", "HTTPS://Editor.Example/",
                             "http://LOCALHOST:8091", "https://editor.example:443"]
      let server = newServer(cfg)
      server.listen()
      let port = server.boundPort()
      check server.admittedOrigins() == @[
        "http://127.0.0.1:" & $int(port), "http://localhost:" & $int(port),
        "http://localhost:8091", "https://editor.example"]
      asyncCheck runAcceptLoop(server)
      for origin in ["http://localhost:8091", "https://editor.example",
                     "http://127.0.0.1:" & $int(port)]:
        checkpoint("admitted: " & origin)
        check wsUpgradeFrom(port, origin).startsWith("HTTP/1.1 101")
      # A listed host on another port or scheme is another origin.
      for origin in ["http://localhost:8092", "http://editor.example",
                     "https://editor.example:8443", "https://evil.example"]:
        checkpoint("refused: " & origin)
        let reply = wsUpgradeFrom(port, origin)
        check reply.startsWith("HTTP/1.1 403")
        check "101 Switching" notin reply
      pumpDispatcher(200)
      server.close()

  test "test_serve_refuses_an_allowed_origin_that_is_not_one":
    when defined(windows):
      skip()
    else:
      for entry in ["", "null", "localhost:8091", "http://localhost:8091/app",
                    "http://*.example", "ws://"]:
        checkpoint("entry: \"" & entry & "\"")
        let port = Port(pickPortFreeOn(ipv6 = false))
        var cfg = makeStubConfig(int(port))
        cfg.allowedOrigins = @["http://localhost:8091", entry]
        let server = newServer(cfg)
        expect InvalidOriginError:
          server.listen()
        # Should the refusal ever be missing, release the socket so the
        # check below fails instead of the port staying taken.
        server.close()
        check portIsFree(port, "0.0.0.0")
        # `serve` refuses as well, synchronously (see the bind refusal above
        # for why the future is never awaited).
        let served = server.serve()
        check served.failed
        if served.failed:
          expect InvalidOriginError:
            served.read()
        else:
          served.callback = proc () = discard
          server.close()
        check portIsFree(port, "0.0.0.0")

  test "test_serve_cli_allow_origin":
    when defined(windows):
      skip()
    else:
      let exe = cliBinary()
      let help = execCmdEx(quoteShellCommand([exe, "--help"]))
      check help.exitCode == 0
      check "--allow-origin" in help.output

      let p = startProcess(exe, args = ["--port", "0", "--allow-origin",
                                        "http://localhost:8091"],
                           options = {poStdErrToStdOut})
      let port = reportedPort(p.outputStream.readLine())
      check wsUpgradeFrom(port, "http://localhost:8091").startsWith(
        "HTTP/1.1 101")
      check wsUpgradeFrom(port, "http://127.0.0.1:" & $int(port)).startsWith(
        "HTTP/1.1 101")
      check wsUpgradeFrom(port, "http://localhost:8092").startsWith(
        "HTTP/1.1 403")
      p.terminate()
      discard p.waitForExit()
      p.close()

      # A value that is not an origin stops the command before it binds.
      let (output, exitCode) = runCliToExit(
        exe, ["--port", "0", "--allow-origin", "localhost:8091"])
      check exitCode != 0
      check "--allow-origin" in output
      check "not an origin" in output
      check "listening on http" notin output
