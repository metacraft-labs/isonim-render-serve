## test_listen_failure_frees_socket — a failed bind must not leak a socket.
##
## `asynchttpserver.listen` creates its socket and stores it on the server
## before `bindAddr`. When that bind raises (`EADDRINUSE`, and the same
## path for `EADDRNOTAVAIL`), `Server.listening` stays false. `close`
## used to release resources only `if s.listening`, so the descriptor was
## never closed, and a retry overwrote the field and leaked another one.
##
## On Linux this counts entries in `/proc/self/fd`:
##
##   * Hold a port with another listener, call `listen` on it several
##     times (each must raise the original `OSError`), then `close`.
##     The descriptor count must be back at its starting value.
##   * Control: a successful `listen` allocates one socket, and `close`
##     frees it and the port.
##
## The process-lifetime epoll descriptor is opened once, before the
## starting count, so the comparison is only the sockets `listen`
## allocates. The directory descriptor `/proc/self/fd` itself is open
## during each count and closed before the function returns, so both
## counts include it the same way.

import std/[asyncnet, nativesockets, net, os, unittest]
from std/posix import EADDRINUSE

import isonim_render_serve
import ./ws_test_client

when defined(linux):
  proc openFdCount(): int =
    ## Entries in `/proc/self/fd`, including the directory being walked.
    for kind, path in walkDir("/proc/self/fd"):
      inc result

  proc warmAsyncDispatcher() =
    ## The first async socket registers the process-lifetime epoll fd.
    ## Open and close one so that fd is already in the starting count.
    let sock = newAsyncSocket()
    sock.close()

proc portIsFree(port: Port; address: string): bool =
  ## Whether a fresh socket can bind `address:port`. No SO_REUSEADDR, so
  ## a listener on that exact address makes it fail.
  let s = newSocket()
  try:
    s.bindAddr(port, address)
    result = true
  except OSError:
    result = false
  finally:
    s.close()

suite "isonim-render-serve: failed listen frees its socket":

  test "test_listen_failure_frees_socket":
    when not defined(linux):
      skip()
    else:
      const Attempts = 5
      warmAsyncDispatcher()
      let holder = newSocket()
      holder.bindAddr(Port(0), "127.0.0.1")
      let port = holder.getLocalAddr()[1]
      holder.listen()
      defer: holder.close()
      let before = openFdCount()
      var cfg = makeStubConfig(int(port))
      let server = newServer(cfg)
      for i in 1 .. Attempts:
        checkpoint("attempt " & $i)
        var raised = false
        try:
          server.listen()
        except OSError as e:
          raised = true
          # The bind error must surface unchanged: same code, same text
          # the stdlib raises for EADDRINUSE.
          check int32(e.errorCode) == EADDRINUSE
          check e.msg == "Address already in use"
        check raised
      server.close()
      let after = openFdCount()
      check after == before

  test "test_listen_success_close_frees_socket":
    when not defined(linux):
      skip()
    else:
      warmAsyncDispatcher()
      let before = openFdCount()
      let server = newServer(makeStubConfig(0))
      server.listen()
      # One listening socket, and it really is bound.
      check openFdCount() == before + 1
      let port = server.boundPort()
      check int(port) != 0
      check server.boundAddress() == "127.0.0.1"
      check not portIsFree(port, "127.0.0.1")
      server.close()
      check openFdCount() == before
      check portIsFree(port, "127.0.0.1")
