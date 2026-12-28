## "cmd+shift+period" once failed on macOS with "Unknown key name: period".
import std/unittest
when not defined(windows):
  import ../src/cu_server/platform/unix/keymap
  suite "key names":
    test "punctuation can be spelled out":
      check keyCodeFor("period") == keyCodeFor(".")
      check keyCodeFor("comma") == keyCodeFor(",")
      check keyCodeFor("equals") == keyCodeFor("=")
      check keyCodeFor("minus") >= 0
      check keyCodeFor("nonsense") == -1
