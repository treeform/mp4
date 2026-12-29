## Bounded lookahead for sequential software playback. The calling thread owns
## the queue and joins every decoder before releasing its input or surfaces.
import std/locks
import avc, container, rowprogress
when defined(windows): from std/winlean import closeHandle

type
  SharedPictureObj = object
    surface: Surface
    rows: RowProgress
  SharedPicture = ref SharedPictureObj

  DecodeTask = object
    config: AvcConfig
    sample: string
    error: array[256, char]
    failed: bool
    reference: Surface
    previous, output: SharedPicture
    worker: ref DecoderWorker
  DecoderWorker = object
    thread: Thread[ptr DecoderWorker]
    lock: Lock
    changed: Cond
    job: ptr DecodeTask
    stopping: bool

  PlaybackQueue* = object
    tasks: seq[ref DecodeTask]
    idle: seq[ref DecoderWorker]

proc `=destroy`(picture: var SharedPictureObj) =
  picture.rows.close()
  `=destroy`(picture.surface)

proc complete(queue: var PlaybackQueue, task: ref DecodeTask) =
  withLock task.worker.lock:
    while task.worker.job != nil:
      wait(task.worker.changed, task.worker.lock)
  queue.idle.add(move(task.worker))

proc clear*(queue: var PlaybackQueue) =
  for task in queue.tasks: queue.complete(task)
  queue.tasks.setLen(0)

proc `=destroy`(queue: var PlaybackQueue) {.raises: [].} =
  queue.clear()
  for worker in queue.idle:
    withLock worker.lock:
      worker.stopping = true
      signal(worker.changed)
    joinThread(worker.thread)
    when defined(windows):
      # Nim's Windows joinThread waits without closing the owning handle.
      discard closeHandle(worker.thread.handle)
    deinitCond(worker.changed)
    deinitLock(worker.lock)
  # All jobs have been joined and removed. Only the sequence storage remains.
  {.cast(raises: []).}:
    `=destroy`(queue.idle)
    `=destroy`(queue.tasks)

proc decode(task: ptr DecodeTask) =
  try:
    let previous = if task.previous == nil: nil else: task.previous.rows.addr
    task.config.decodeInto(task.sample, task.reference, task.output.surface,
                           previous, task.output.rows.addr)
  except Exception as error:
    task.failed = true
    for i in 0..<min(task.error.high, error.msg.len): task.error[i] = error.msg[i]
    task.output.rows.addr.publish(-1)

proc run(worker: ptr DecoderWorker) {.thread.} =
  while true:
    var task: ptr DecodeTask
    withLock worker.lock:
      while worker.job == nil and not worker.stopping:
        wait(worker.changed, worker.lock)
      if worker.stopping: return
      task = worker.job
    decode(task)
    withLock worker.lock:
      worker.job = nil
      signal(worker.changed)

proc len*(queue: PlaybackQueue): int = queue.tasks.len

proc submit*(queue: var PlaybackQueue, config: AvcConfig, sample: sink string,
             current: Surface, sync: bool): bool =
  let task = new(DecodeTask)
  task.config = config
  task.sample = move(sample)
  task.output = SharedPicture(surface: config.newSurface())
  task.output.rows.init()
  if not sync:
    if queue.tasks.len > 0:
      task.previous = queue.tasks[^1].output
      task.reference = task.previous.surface
    else:
      task.reference = current
  if queue.idle.len > 0:
    task.worker = queue.idle.pop()
  else:
    let worker = new(DecoderWorker)
    initLock(worker.lock)
    initCond(worker.changed)
    try:
      createThread(worker.thread, run, worker[].addr)
    except ResourceExhaustedError:
      deinitCond(worker.changed)
      deinitLock(worker.lock)
      return false
    task.worker = worker
  queue.tasks.add(task)
  withLock task.worker.lock:
    task.worker.job = task[].addr
    signal(task.worker.changed)
  true

proc take*(queue: var PlaybackQueue): Surface =
  let task = queue.tasks[0]
  queue.complete(task)
  queue.tasks.delete(0)
  if task.failed:
    queue.clear()
    raise newException(Mp4Error, $cast[cstring](task.error[0].addr))
  task.output.surface
