## The handful of Win32 event calls the power timer uses, for macOS and Linux,
## so that file stays one code path. Events are manual-reset and reference
## counted, so a duplicated handle keeps the event alive.

import std/[atomics, monotimes, os, times]

type
  DWORD* = uint32
  EventObj = object
    refs, set: Atomic[int32]
  HANDLE* = int

const
  TRUE* = 1
  WAIT_TIMEOUT* = 258'u32
  DUPLICATE_SAME_ACCESS* = 2

proc ev(h: HANDLE): ptr EventObj {.inline.} = cast[ptr EventObj](h)

proc createCancelEvent*(): HANDLE {.gcsafe, raises: [].} =
  let e = createShared(EventObj)
  e.refs.store(1)
  cast[HANDLE](e)

proc duplicateEvent*(h: HANDLE): HANDLE {.gcsafe, raises: [].} =
  discard h.ev.refs.fetchAdd(1)
  h

proc SetEvent*(h: HANDLE): cint {.gcsafe, raises: [].} =
  h.ev.set.store(1)
  1

proc CloseHandle*(h: HANDLE): cint {.gcsafe, raises: [].} =
  if h != 0 and h.ev.refs.fetchSub(1) == 1:
    deallocShared(h.ev)
  1

proc WaitForSingleObject*(h: HANDLE, ms: DWORD): DWORD {.gcsafe, raises: [].} =
  let deadline = getMonoTime() + initDuration(milliseconds = int(ms))
  while true:
    if h.ev.set.load() != 0: return 0
    if getMonoTime() >= deadline: return WAIT_TIMEOUT
    sleep(10)

proc interlockedDec*(addend: ptr int32): int32 {.gcsafe, raises: [].} =
  atomicSubFetch(addend, 1, ATOMIC_SEQ_CST)
proc interlockedXchg*(target: ptr int32, val: int32): int32 {.gcsafe, raises: [].} =
  atomicExchangeN(target, val, ATOMIC_SEQ_CST)
proc interlockedOr*(target: ptr int32, val: int32): int32 {.gcsafe, raises: [].} =
  atomicFetchOr(target, val, ATOMIC_SEQ_CST)
