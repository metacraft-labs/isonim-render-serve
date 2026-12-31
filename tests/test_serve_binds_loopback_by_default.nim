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
##      `localhost`) with no `authCheck` is refused by `requireBindAllowed`
##      with `NonLoopbackBindError`. `listen` and `serve` refuse one the
##      same way before any socket exists (the type is checked, so a bind
##      failure cannot pass for a refusal), and nothing is bound: the port
##      is still free afterwards. A positive control shows the probe does
##      see a port the bridge holds. Other loopback forms (`127.0.0.2`
##      where the host can bind it, `localhost`, `::1` where available)
##      start without a check. Where the host cannot bind `127.0.0.2`
##      (macOS), `listen` must still not refuse it: only the bind's own
##      `EADDRNOTAVAIL` is accepted there, never `NonLoopbackBindError`.
##   3. With an `authCheck` configured, `requireBindAllowed` accepts a
##      non-loopback address, and the check decides every request: `false`
##      answers 403 to a plain HTTP request and to a WebSocket upgrade (no
##      `101`, no `hello`, no frames). The check adds to the launch token
##      and replaces it nowhere: with `true`, the page is served, an upgrade
##      without the token is still answered `401`, and the upgrade with it
##      receives `hello`.
##   4. The command-line binary refuses a non-loopback `--address` with a
##      non-zero exit and says why, and with no `--address` reports a
##      loopback "listening on" line.
##
## No test here listens beyond loopback, even when the code under test is
## wrong: `listen`, `serve` and the command line are only ever given
## non-loopback addresses this host cannot bind (a TEST-NET address, a
## documentation IPv6 address, an `.invalid` name), so a missing refusal
## fails the bind instead of listening; the every-interface forms are
## checked through `requireBindAllowed`, which opens no socket; and the
## widened configuration of claim 3 is bound on 127.0.0.1.
##   5. `isLoopbackAddress` accepts 127.0.0.0/8, `::1` and `localhost`, and
##      nothing else.
##
## Real stack, no mocks: the production bridge in-process with the stub
## frame source (no renderer shim), real sockets, the shared hand-rolled
## WebSocket client, and the real CLI binary compiled from `src/`.

import std/[asyncdispatch, asynchttpserver, asyncnet, base64, json, net, os,
            osproc, streams, strutils, times, unittest]

import isonim_render_serve
import ./ws_test_client

when not defined(windows):
  from std/posix import EADDRNOTAVAIL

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

const SecondLoopbackV4 = "127.0.0.2"
  ## A loopback address in 127.0.0.0/8 other than 127.0.0.1.

proc secondLoopbackV4Available(): bool =
  ## Whether this host can bind `SecondLoopbackV4` at all. Linux routes all
  ## of 127.0.0.0/8 to the loopback interface, so the bind succeeds. macOS
  ## configures only 127.0.0.1 on `lo0` unless an alias is added
  ## (`ifconfig lo0 alias 127.0.0.2`), so there `bind` fails with
  ## `EADDRNOTAVAIL`, whatever the bridge's own address policy says.
  try:
    result = portIsFree(Port(0), SecondLoopbackV4)
  except CatchableError:
    result = false

const NonLoopbackForms = ["", "0.0.0.0", "::", "10.0.0.1", "192.0.2.1",
                          "2001:db8::1", "example.invalid"]
  ## Every form of a non-loopback address the refusal must cover: every
  ## interface (IPv4 and IPv6), specific non-loopback IPv4 and IPv6
  ## addresses, and a host name other than `localhost`. Given to
  ## `requireBindAllowed` only, which opens no socket.

const UnbindableNonLoopbackForms = ["192.0.2.1", "2001:db8::1",
                                    "example.invalid"]
  ## The non-loopback addresses `listen`, `serve` and the command line are
  ## given: TEST-NET-1, the IPv6 documentation prefix and an `.invalid`
  ## name, which no host owns or resolves. Only the refusal's exception type
  ## is accepted, so the bind failure a missing refusal would meet cannot
  ## pass for one.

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
  ## An upgrade that presents no launch token.
  waitFor exchange(port, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n" &
                         "Upgrade: websocket\r\nConnection: Upgrade\r\n" &
                         "Sec-WebSocket-Key: " &
                         encode("0123456789abcdef") & "\r\n" &
                         "Sec-WebSocket-Version: 13\r\n\r\n",
                   untilClose = false)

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
      for address in NonLoopbackForms:
        checkpoint("address: \"" & address & "\"")
        var cfg = makeStubConfig(0)
        cfg.address = address
        expect NonLoopbackBindError:
          requireBindAllowed(cfg)
      let probeV6 = ipv6LoopbackAvailable()
      for address in UnbindableNonLoopbackForms:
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
      # the bound socket. Linux routes all of 127.0.0.0/8 to loopback, but
      # macOS configures only 127.0.0.1 on `lo0`, so `127.0.0.2` joins the
      # list only where the host can bind it, and `::1` only where the host
      # has IPv6 loopback.
      check isLoopbackAddress(SecondLoopbackV4)
      let secondV4 = secondLoopbackV4Available()
      var forms = @[("localhost", "127.0.0.1"), ("LOCALHOST", "127.0.0.1")]
      if secondV4:
        forms.add((SecondLoopbackV4, SecondLoopbackV4))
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
      if not secondV4:
        # The host cannot bind `127.0.0.2` (macOS), yet the bridge must not
        # refuse it for lack of an auth check. Tell the bridge's refusal
        # (`NonLoopbackBindError`, raised before any socket exists) apart
        # from the kernel's bind failure (`OSError`, `EADDRNOTAVAIL`): only
        # the latter is accepted.
        checkpoint("address: " & SecondLoopbackV4 & " (not bindable here)")
        var cfg = makeStubConfig(0)
        cfg.address = SecondLoopbackV4
        try:
          requireBindAllowed(cfg)
        except NonLoopbackBindError as e:
          checkpoint("requireBindAllowed refused: " & e.msg)
          fail()
        let server = newServer(cfg)
        try:
          server.listen()
          # The probe said no but the bind worked: hold it to the same
          # read-back as the forms above.
          check server.boundAddress() == SecondLoopbackV4
          check int(server.boundPort()) != 0
        except NonLoopbackBindError as e:
          checkpoint("listen refused: " & e.msg)
          fail()
        except OSError as e:
          checkpoint("bind failed: " & e.msg)
          check e.errorCode == EADDRNOTAVAIL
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
      cfg.staticDir = staticDir
      cfg.authCheck = gatedCheck(gate)
      # The widened configuration is accepted ...
      var widened = cfg
      widened.address = "0.0.0.0"
      requireBindAllowed(widened)
      # ... and is exercised bound on loopback (see the module comment).
      cfg.address = "127.0.0.1"
      let server = newServer(cfg)
      server.listen()
      check server.boundAddress() == "127.0.0.1"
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

      # Admitted by the check: the page is served; an upgrade without the
      # launch token is still refused before the protocol switch; the
      # upgrade with it completes and receives the `hello` M packet first.
      gate.allow = true
      let served = httpGet(port)
      check served.startsWith("HTTP/1.1 200")
      check served.endsWith("served")
      let noToken = wsUpgradeRaw(port)
      check noToken.startsWith("HTTP/1.1 401")
      check "101 Switching" notin noToken
      proc hello(): Future[string] {.async.} =
        let sock = await connectWs(int(port), server.launchToken())
        let msg = await recvOneMessage(sock, clientStateFor(sock))
        sock.close()
        doAssert msg.complete, "no message after the upgrade"
        return parseJson(decodeMeta(stringToBytes(msg.payload)).json)[
          "backend"].getStr
      check waitFor(hello()) == "auth-probe"
      check gate.checks == 5
      pumpDispatcher(200)
      server.close()

  test "test_serve_cli_refuses_non_loopback_and_reports_loopback":
    when defined(windows):
      skip()
    else:
      let exe = cliBinary()
      for address in UnbindableNonLoopbackForms:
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
