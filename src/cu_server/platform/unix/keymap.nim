## Native key codes (Mac virtual key codes, or X11 keysyms on Linux), plus their
## Windows VK equivalents so the shared hotkey matcher can be used unchanged.

when defined(macosx):
  const
    CharCodes: array[47, tuple[ch: char, mac: uint16, vk: int32]] = [
      ('a', 0'u16, 65'i32), ('b', 11, 66), ('c', 8, 67), ('d', 2, 68), ('e', 14, 69), ('f', 3, 70),
      ('g', 5, 71), ('h', 4, 72), ('i', 34, 73), ('j', 38, 74), ('k', 40, 75), ('l', 37, 76),
      ('m', 46, 77), ('n', 45, 78), ('o', 31, 79), ('p', 35, 80), ('q', 12, 81), ('r', 15, 82),
      ('s', 1, 83), ('t', 17, 84), ('u', 32, 85), ('v', 9, 86), ('w', 13, 87), ('x', 7, 88),
      ('y', 16, 89), ('z', 6, 90),
      ('0', 29, 48), ('1', 18, 49), ('2', 19, 50), ('3', 20, 51), ('4', 21, 52), ('5', 23, 53),
      ('6', 22, 54), ('7', 26, 55), ('8', 28, 56), ('9', 25, 57),
      (';', 41, 0xBA), ('=', 24, 0xBB), (',', 43, 0xBC), ('-', 27, 0xBD), ('.', 47, 0xBE),
      ('/', 44, 0xBF), ('`', 50, 0xC0), ('[', 33, 0xDB), ('\\', 42, 0xDC), (']', 30, 0xDD),
      ('\'', 39, 0xDE)]

    NamedCodes: array[52, tuple[name: string, mac: uint16, vk: int32]] = [
      ("backspace", 51'u16, 0x08'i32), ("bs", 51, 0x08), ("tab", 48, 0x09),
      ("enter", 36, 0x0D), ("return", 36, 0x0D),
      ("shift", 56, 0xA0), ("lshift", 56, 0xA0), ("rshift", 60, 0xA1),
      ("ctrl", 59, 0xA2), ("control", 59, 0xA2), ("lctrl", 59, 0xA2), ("rctrl", 62, 0xA3),
      ("alt", 58, 0xA4), ("lalt", 58, 0xA4), ("option", 58, 0xA4), ("ralt", 61, 0xA5),
      ("cmd", 55, 0x5B), ("command", 55, 0x5B), ("win", 55, 0x5B), ("lwin", 55, 0x5B),
      ("super", 55, 0x5B), ("meta", 55, 0x5B), ("rwin", 54, 0x5C), ("rcmd", 54, 0x5C),
      ("capslock", 57, 0x14), ("caps", 57, 0x14), ("esc", 53, 0x1B), ("escape", 53, 0x1B),
      ("space", 49, 0x20), ("pageup", 116, 0x21), ("pgup", 116, 0x21), ("pagedown", 121, 0x22),
      ("pgdn", 121, 0x22), ("end", 119, 0x23), ("home", 115, 0x24), ("left", 123, 0x25),
      ("up", 126, 0x26), ("right", 124, 0x27), ("down", 125, 0x28), ("insert", 114, 0x2D),
      ("ins", 114, 0x2D), ("delete", 117, 0x2E), ("del", 117, 0x2E),
      ("f1", 122, 0x70), ("f2", 120, 0x71), ("f3", 99, 0x72), ("f4", 118, 0x73), ("f5", 96, 0x74),
      ("f6", 97, 0x75), ("f7", 98, 0x76), ("f8", 100, 0x77), ("f9", 101, 0x78)]

    MoreNamed: array[3, tuple[name: string, mac: uint16, vk: int32]] = [
      ("f10", 109'u16, 0x79'i32), ("f11", 103, 0x7A), ("f12", 111, 0x7B)]

else:
  const
    CharCodes: array[47, tuple[ch: char, mac: uint16, vk: int32]] = [
      ('a', 97'u16, 65'i32),
      ('b', 98'u16, 66'i32),
      ('c', 99'u16, 67'i32),
      ('d', 100'u16, 68'i32),
      ('e', 101'u16, 69'i32),
      ('f', 102'u16, 70'i32),
      ('g', 103'u16, 71'i32),
      ('h', 104'u16, 72'i32),
      ('i', 105'u16, 73'i32),
      ('j', 106'u16, 74'i32),
      ('k', 107'u16, 75'i32),
      ('l', 108'u16, 76'i32),
      ('m', 109'u16, 77'i32),
      ('n', 110'u16, 78'i32),
      ('o', 111'u16, 79'i32),
      ('p', 112'u16, 80'i32),
      ('q', 113'u16, 81'i32),
      ('r', 114'u16, 82'i32),
      ('s', 115'u16, 83'i32),
      ('t', 116'u16, 84'i32),
      ('u', 117'u16, 85'i32),
      ('v', 118'u16, 86'i32),
      ('w', 119'u16, 87'i32),
      ('x', 120'u16, 88'i32),
      ('y', 121'u16, 89'i32),
      ('z', 122'u16, 90'i32),
      ('0', 48'u16, 48'i32),
      ('1', 49'u16, 49'i32),
      ('2', 50'u16, 50'i32),
      ('3', 51'u16, 51'i32),
      ('4', 52'u16, 52'i32),
      ('5', 53'u16, 53'i32),
      ('6', 54'u16, 54'i32),
      ('7', 55'u16, 55'i32),
      ('8', 56'u16, 56'i32),
      ('9', 57'u16, 57'i32),
      (';', 59'u16, 0xBA'i32),
      ('=', 61'u16, 0xBB'i32),
      (',', 44'u16, 0xBC'i32),
      ('-', 45'u16, 0xBD'i32),
      ('.', 46'u16, 0xBE'i32),
      ('/', 47'u16, 0xBF'i32),
      ('`', 96'u16, 0xC0'i32),
      ('[', 91'u16, 0xDB'i32),
      ('\\', 92'u16, 0xDC'i32),
      (']', 93'u16, 0xDD'i32),
      ('\'', 39'u16, 0xDE'i32)]

    NamedCodes: array[55, tuple[name: string, mac: uint16, vk: int32]] = [
      ("backspace", 65288'u16, 0x08'i32),
      ("bs", 65288'u16, 0x08'i32),
      ("tab", 65289'u16, 0x09'i32),
      ("enter", 65293'u16, 0x0D'i32),
      ("return", 65293'u16, 0x0D'i32),
      ("shift", 65505'u16, 0xA0'i32),
      ("lshift", 65505'u16, 0xA0'i32),
      ("rshift", 65506'u16, 0xA1'i32),
      ("ctrl", 65507'u16, 0xA2'i32),
      ("control", 65507'u16, 0xA2'i32),
      ("lctrl", 65507'u16, 0xA2'i32),
      ("rctrl", 65508'u16, 0xA3'i32),
      ("alt", 65513'u16, 0xA4'i32),
      ("lalt", 65513'u16, 0xA4'i32),
      ("option", 65513'u16, 0xA4'i32),
      ("ralt", 65514'u16, 0xA5'i32),
      ("cmd", 65515'u16, 0x5B'i32),
      ("command", 65515'u16, 0x5B'i32),
      ("win", 65515'u16, 0x5B'i32),
      ("lwin", 65515'u16, 0x5B'i32),
      ("super", 65515'u16, 0x5B'i32),
      ("meta", 65515'u16, 0x5B'i32),
      ("rwin", 65516'u16, 0x5C'i32),
      ("rcmd", 65516'u16, 0x5C'i32),
      ("capslock", 65509'u16, 0x14'i32),
      ("caps", 65509'u16, 0x14'i32),
      ("esc", 65307'u16, 0x1B'i32),
      ("escape", 65307'u16, 0x1B'i32),
      ("space", 32'u16, 0x20'i32),
      ("pageup", 65365'u16, 0x21'i32),
      ("pgup", 65365'u16, 0x21'i32),
      ("pagedown", 65366'u16, 0x22'i32),
      ("pgdn", 65366'u16, 0x22'i32),
      ("end", 65367'u16, 0x23'i32),
      ("home", 65360'u16, 0x24'i32),
      ("left", 65361'u16, 0x25'i32),
      ("up", 65362'u16, 0x26'i32),
      ("right", 65363'u16, 0x27'i32),
      ("down", 65364'u16, 0x28'i32),
      ("insert", 65379'u16, 0x2D'i32),
      ("ins", 65379'u16, 0x2D'i32),
      ("delete", 65535'u16, 0x2E'i32),
      ("del", 65535'u16, 0x2E'i32),
      ("f1", 65470'u16, 0x70'i32),
      ("f2", 65471'u16, 0x71'i32),
      ("f3", 65472'u16, 0x72'i32),
      ("f4", 65473'u16, 0x73'i32),
      ("f5", 65474'u16, 0x74'i32),
      ("f6", 65475'u16, 0x75'i32),
      ("f7", 65476'u16, 0x76'i32),
      ("f8", 65477'u16, 0x77'i32),
      ("f9", 65478'u16, 0x78'i32),
      ("f10", 65479'u16, 0x79'i32),
      ("f11", 65480'u16, 0x7A'i32),
      ("f12", 65481'u16, 0x7B'i32)]

    MoreNamed: array[1, tuple[name: string, mac: uint16, vk: int32]] = [
      ("ralt", 0xFE03'u16, 0xA5'i32)]

# Punctuation by name, as the Windows server accepts it ("cmd+shift+period").
const Spelled = {"period": "." , "dot": ".", "comma": ",", "minus": "-", "hyphen": "-", "equal": "=",
                 "equals": "=", "plus": "=", "slash": "/", "backslash": "\\", "semicolon": ";",
                 "quote": "'", "apostrophe": "'", "backtick": "`", "grave": "`",
                 "bracketleft": "[", "bracketright": "]"}

proc keyCodeFor*(given: string): int32 =
  ## Mac key code for a lower-case key name, or -1.
  var name = given
  for (word, ch) in Spelled:
    if given == word: name = ch
  for e in NamedCodes:
    if e.name == name: return int32(e.mac)
  for e in MoreNamed:
    if e.name == name: return int32(e.mac)
  if name.len == 1:
    for e in CharCodes:
      if e.ch == name[0]: return int32(e.mac)
  -1

proc vkForKeyCode*(code: int32): int32 =
  for e in CharCodes:
    if int32(e.mac) == code: return e.vk
  for e in NamedCodes:
    if int32(e.mac) == code: return e.vk
  for e in MoreNamed:
    if int32(e.mac) == code: return e.vk
  0

proc flagFor*(code: int32): uint64 =
  when not defined(macosx): return 0
  case code
  of 56, 60: 0x20000'u64
  of 59, 62: 0x40000'u64
  of 58, 61: 0x80000'u64
  of 55, 54: 0x100000'u64
  else: 0'u64
