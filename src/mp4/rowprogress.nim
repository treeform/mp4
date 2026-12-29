## Coordinates immutable reference rows between adjacent pictures in playback.
when compileOption("threads"):
  import std/[atomics, locks]
  import container

type RowProgress* = object
  when compileOption("threads"):
    lines: Atomic[int]
    lock: Lock
    changed: Cond

proc init*(p: var RowProgress) =
  when compileOption("threads"):
    initLock(p.lock)
    initCond(p.changed)

proc close*(p: var RowProgress) =
  when compileOption("threads"):
    deinitCond(p.changed)
    deinitLock(p.lock)

proc publish*(p: ptr RowProgress, lines: int) =
  when compileOption("threads"):
    if p != nil:
      withLock p.lock:
        p.lines.store(lines, moRelease)
        signal(p.changed) # A single following picture can depend on this one.

proc waitForLines*(p: ptr RowProgress, lines: int) {.inline.} =
  when compileOption("threads"):
    if p != nil and p.lines.load(moAcquire) < lines:
      withLock p.lock:
        var ready = p.lines.load(moAcquire)
        while ready >= 0 and ready < lines:
          wait(p.changed, p.lock)
          ready = p.lines.load(moAcquire)
        require(ready >= 0, "Invalid AVC reference picture")
