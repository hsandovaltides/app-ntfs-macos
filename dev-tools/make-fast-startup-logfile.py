#!/usr/bin/env python3
# Used by check-ntfs-bridge.sh: makes an image look like Windows shut down
# with fast startup, which only Windows can otherwise produce.
#   make-fast-startup-logfile.py <image> <logfile-byte-offset> <logfile-size>
#
# Writes a restart page of version 2.0 — what fast startup leaves — at the
# start of $LogFile. Marked as chkdsk-modified (CHKD) so it needs no update
# sequence fixups; libntfs-3g accepts it as the latest restart page.
import struct, sys
image, offset, size = sys.argv[1], int(sys.argv[2], 0), int(sys.argv[3], 0)
fs_bits, n = 0, size
while n:
    n >>= 1; fs_bits += 1
header = struct.pack("<4sHHqIIHhhH", b"CHKD", 0x1e, 0, 0, 4096, 4096, 0x30, 0, 2, 0)
area = struct.pack("<qHHHHIHHqIHHII", 0, 0, 0xffff, 0xffff, 0, 67 - fs_bits, 0x40, 0x40, size, 0, 0x30, 0x40, 0, 0)
page = header.ljust(0x30, b"\0") + area
page = page.ljust(4096, b"\0")
with open(image, "r+b") as f:
    f.seek(offset); f.write(page)
