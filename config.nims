import std/os


--mm:orc
--threads:on

# Use local clones of the sibling libraries when they are present in libs/.
for lib in ["nim-mcp", "nim-wincap", "nim-winuia", "nim-winoffice", "mummyx"]:
  let src = thisDir() & "/libs/" & lib & "/src"   # "/" would follow the target OS
  if dirExists(src):
    switch("path", src)

when defined(release):
  --exceptions:goto
  # Nim 2.2.0 with panics on loses ordinary errors raised inside tool handlers and
  # the whole server dies (seen on Linux), so only newer compilers turn it on.
  when (NimMajor, NimMinor) >= (2, 4):
    --panics:on
  --passC:"-ffunction-sections -fdata-sections"

# GNU linker flags. Apple's linker does not accept them.
if defined(release):
  if defined(macosx):
    switch("passL", "-Wl,-dead_strip")
  else:
    switch("passL", "-Wl,--gc-sections -s")

# GCC 14+ makes this an error. The Win32 Interlocked calls pass `ptr int32`
# where C expects `LONG*`, which is the same size on Windows.
if defined(windows) and not defined(vcc):
  switch("passC", "-Wno-incompatible-pointer-types")

# Office automation is COM-based, so it only builds on Windows for now.
if not defined(windows):
  switch("define", "noOffice")
