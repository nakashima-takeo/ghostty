import GhosttyKit
import GhosttyVt

let kit = ghostty_info()
let kitMode =
  switch kit.build_mode {
  case GHOSTTY_BUILD_MODE_DEBUG: "Debug"
  case GHOSTTY_BUILD_MODE_RELEASE_SAFE: "ReleaseSafe"
  case GHOSTTY_BUILD_MODE_RELEASE_FAST: "ReleaseFast"
  case GHOSTTY_BUILD_MODE_RELEASE_SMALL: "ReleaseSmall"
  default: "unknown"
  }
let kitVersion = String(
  decoding: UnsafeRawBufferPointer(start: kit.version, count: Int(kit.version_len)), as: UTF8.self)
print("kit.build_mode=\(kitMode)")
print("kit.version=\(kitVersion)")

var vtOptimize = GHOSTTY_OPTIMIZE_DEBUG
_ = ghostty_build_info(GHOSTTY_BUILD_INFO_OPTIMIZE, &vtOptimize)
let vtMode =
  switch vtOptimize {
  case GHOSTTY_OPTIMIZE_DEBUG: "Debug"
  case GHOSTTY_OPTIMIZE_RELEASE_SAFE: "ReleaseSafe"
  case GHOSTTY_OPTIMIZE_RELEASE_FAST: "ReleaseFast"
  case GHOSTTY_OPTIMIZE_RELEASE_SMALL: "ReleaseSmall"
  default: "unknown"
  }
var vtVersion = GhosttyString()
_ = ghostty_build_info(GHOSTTY_BUILD_INFO_VERSION_STRING, &vtVersion)
print("vt.build_mode=\(vtMode)")
print("vt.version=\(String(decoding: UnsafeBufferPointer(start: vtVersion.ptr, count: vtVersion.len), as: UTF8.self))")

var terminal: GhosttyTerminal?
_ = ghostty_terminal_new(nil, &terminal, 80, 24)
ghostty_terminal_vt_write(terminal, "abc", 3)
var cursorX: UInt16 = 0
_ = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursorX)
ghostty_terminal_free(terminal)
print("vt.cursor_x=\(cursorX)")
