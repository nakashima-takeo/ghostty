import GhosttyVt

var terminal: GhosttyTerminal?
_ = ghostty_terminal_new(nil, &terminal, 80, 24)
ghostty_terminal_vt_write(terminal, "abc", 3)
var snapshot: UnsafeMutablePointer<UInt8>?
var snapshotSize = 0
_ = ghostty_snapshot_encode_alloc(terminal, nil, &snapshot, &snapshotSize)
ghostty_free(nil, snapshot, snapshotSize)
ghostty_terminal_free(terminal)
print("vt.snapshot_size=\(snapshotSize)")
