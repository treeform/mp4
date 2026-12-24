## Optional single-threaded decoder traces, following the MPEG profiler.
when defined(mp4Profile):
  from fluffy/measure import measurePush, measurePop

template profileScope*(name: static string, detail: static bool = false) =
  when defined(mp4Profile) and (not detail or defined(mp4ProfileDetail)):
    measurePush(name)
    defer: measurePop()
