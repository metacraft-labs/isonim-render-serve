## test_cocoa_adapter_list_rows_macos_only — the Cocoa adapter keeps the
## frames it sets on task_app's list rows through the capture.
##
## The adapter owns the geometry of the tree it captures:
## `layoutTreeForCapture` gives every NSView a frame by hand, and each
## task row gets the 48 px its `data-fixed-height` asks for. The renderer
## maps `<ul>` to an `NSStackView`. When that stack arranges its children
## (`addArrangedSubview:`), the `layoutSubtreeIfNeeded` that both capture
## helpers run before drawing re-lays the rows out with the stack's own
## constraints and discards the adapter's frames: the first row grows to
## take the whole list and the others collapse to 0 px. The adapter
## therefore declares the captured subtree externally laid out
## (`setExternallyLaidOut`), and this test guards that the rows still come
## out 48 px tall, one below the other, after a real capture through each
## capture path.
##
## No mocks: the real task_app composition root builds the tree through
## the real `CocoaRenderer`, and the frames are read back from the live
## NSViews after `renderFrame`.
##
## The task_app ViewModel answers each save on a later turn of the event
## loop, so the test drives the loop itself (`settleWrites`) before it
## looks for rows, as the app's run-loop pump does. nim-everywhere's
## `onComplete` always queues its callback for the loop's next turn; a test
## that never drains it sees no rows at all.
##
## Gated `when defined(macosx)`; on other hosts it skips, as
## `test_cocoa_adapter_macos_only.nim` does.

import std/unittest

when defined(macosx):
  import std/algorithm

  import nim_everywhere/async_compat

  import isonim_cocoa/renderer
  import isonim_cocoa/appkit/autolayout as cocoa_autolayout

  import task_app/main_cocoa as cocoa_app

  import isonim_render_serve/adapters/cocoa_adapter

  const RowHeight = 48.0
    ## The `data-fixed-height` task_app's Cocoa leaves give every row.

  proc collectRows(r: CocoaRenderer; node: CocoaElement;
                   acc: var seq[CocoaElement]) =
    ## Every element carrying `data-task-id`, in document order.
    if pointer(node) == nil: return
    if r.getAttribute(node, "data-task-id").len > 0:
      acc.add node
    for i in 0 ..< r.childCount(node):
      collectRows(r, r.nthChild(node, i), acc)

  const MaxSettleTurns = 1000
    ## Event-loop turns `settleWrites` drives before it gives up. The
    ## stand-in answers within a few turns; the bound only turns a write
    ## that never settles into a failed check instead of a hang.

  proc settleWrites(vm: TaskAppVM; tasks: int): bool =
    ## Drive the event loop until every write has settled and the list
    ## shows `tasks` tasks. The stand-in that `newTaskAppVM()` runs over
    ## answers each save on a later turn, and the View adds a row only once
    ## the refreshed list arrives. False when `MaxSettleTurns` turns were
    ## not enough.
    for _ in 0 ..< MaxSettleTurns:
      if vm.pendingOps.val == 0 and vm.listState.val == TaskListState.ready and
          vm.tasks.val.len == tasks:
        return true
      drainPlatformCallbacks()
    false

  proc buildThreeTaskApp(): tuple[r: CocoaRenderer; root: CocoaElement;
                                  settled: bool] =
    let vm = newTaskAppVM()
    let root = cocoa_app.runTaskApp(vm)
    let r = CocoaRenderer()
    let s = cocoa_app.leavesFor(vm)
    for title in ["first", "second", "third"]:
      vm.setInputText(title)
      r.fireEvent(s.addBtn, "click")
    (r, root, settleWrites(vm, 3))

  template checkRowsAfterCapture(path: CocoaCapturePath) =
    ## A template, not a proc, so each `check` fails the enclosing test.
    let (r, root, settled) = buildThreeTaskApp()
    check settled
    var rows: seq[CocoaElement] = @[]
    collectRows(r, root, rows)
    check rows.len == 3

    let src = newCocoaFrameSource(r, root, width = 800, height = 600,
                                  capturePath = path)
    let frame = src.renderFrame()
    check frame.width == 800
    check frame.height == 600

    var ys: seq[float] = @[]
    for i, row in rows:
      let f = cocoa_autolayout.frame(row)
      checkpoint "row " & $i & ": y=" & $f.origin.y & " h=" & $f.size.height
      check float(f.size.height) == RowHeight
      check float(f.size.width) > 0.0
      ys.add float(f.origin.y)
    # NSView frames are bottom-up, so document order runs from the
    # highest y to the lowest. Each row must sit at least a row height
    # below the previous one: no overlap, no shared origin.
    check ys == ys.sorted(SortOrder.Descending)
    for i in 1 ..< ys.len:
      check ys[i - 1] - ys[i] >= RowHeight
    cocoa_app.resetCocoaLeaves()

  suite "Cocoa adapter: task_app list rows keep the adapter's frames":

    test "AppKit capture path":
      checkRowsAfterCapture(ccpAppKit)

    test "default (Metal, or its AppKit fallback) capture path":
      checkRowsAfterCapture(ccpMetal)

else:
  suite "Cocoa adapter: task_app list rows keep the adapter's frames":
    test "skipped on non-macOS hosts":
      check true
