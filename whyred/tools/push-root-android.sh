#!/bin/bash
# Android-adapted copy of whyred/tools/push-root.sh:
# copy the iOS root image into a reserved file on Android's /data, record its
# extents and verify the raw eMMC sectors hold the image (what XNU will read).
#   whyred/tools/push-root-android.sh [IMAGE]     (default whyred/ipsw/ios16-root.img)
# Requires: rooted Android (adb root shell via `su -c`), ext4 /data (not FBE-encrypted
# for this to be usable by XNU), enough free space on /data for the image.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
IMG=${1:-$ROOT/whyred/ipsw/ios16-root.img}
ADB=${ADB:-adb}
DST=/data/iosroot.img
EXT=$ROOT/whyred/out/root-extents.json
SU="$ADB shell su -c"

size=$(stat -c %s "$IMG")
rsize=$("$ADB" shell su -c "stat -c %s $DST" | tr -d '\r')
[ "$size" = "$rsize" ] || { echo "size mismatch: image $size, phone file $rsize" >&2; exit 1; }

echo "local sha256..."
want=$(sha256sum "$IMG" | cut -d' ' -f1)
echo "  $want"

echo "copying $((size >> 20)) MiB ..."
t0=$(date +%s)
gzip -1 -c "$IMG" | "$ADB" shell su -c "gunzip -c | dd of=$DST bs=4M conv=notrunc 2>/dev/null; sync"
echo "  copied in $(( $(date +%s) - t0 )) s"

mkdir -p "$(dirname "$EXT")"
PHONE_CMD="filefrag" python3 - "$EXT" "$DST" <<'EOF'
import json, os, re, subprocess, sys
ADB = os.environ.get('ADB', 'adb')
out, path = sys.argv[1], sys.argv[2]
text = subprocess.run([ADB, 'shell', 'su', '-c', f'sync; filefrag -v {path}'],
                      check=True, capture_output=True, text=True).stdout
m = re.search(r'is (\d+) \((\d+) blocks of (\d+) bytes\)', text)
if not m:
    sys.exit('unexpected filefrag output:\n' + text)
size, nblocks, bsize = map(int, m.groups())
spb = bsize // 512
ext, expect = [], 0
for line in text.splitlines():
    r = re.match(r'\s*\d+:\s+(\d+)\.\.\s*(\d+):\s+(\d+)\.\.\s*(\d+):\s+(\d+):(.*)', line)
    if not r:
        continue
    lstart, lend, pstart, pend, length = map(int, r.groups()[:5])
    flags = r.group(6)
    if lstart != expect or lend - lstart + 1 != length or pend - pstart + 1 != length:
        sys.exit(f'gap or inconsistency at: {line}')
    if 'unwritten' in flags:
        sys.exit(f'unwritten extent: {line}')
    expect = lend + 1
    ext.append((pstart * spb, length * spb))
merged = []
for sec, n in ext:
    if merged and merged[-1][0] + merged[-1][1] == sec:
        merged[-1] = (merged[-1][0], merged[-1][1] + n)
    else:
        merged.append((sec, n))
if sum(n for _, n in merged) != nblocks * spb:
    sys.exit('extents do not cover the whole file')
json.dump([[s, n] for s, n in merged], open(out, 'w'))
print(f'wrote {out}: {len(merged)} extents, {sum(n for _, n in merged)} sectors')
EOF

echo "raw eMMC sha256..."
got=$(python3 - "$EXT" <<'EOF' | "$ADB" shell su -c 'sh -s'
import json, sys
ext = json.load(open(sys.argv[1]))
cmds = ' ; '.join(f'dd if=/dev/block/bootdevice/by-name/userdata bs=4096 skip={s // 8} count={n // 8} iflag=direct 2>/dev/null'
                  for s, n in ext)
print(f'( {cmds} ) | sha256sum | cut -d" " -f1')
EOF
)
got=$(echo "$got" | tr -d '\r')
echo "  $got"
if [ "$got" != "$want" ]; then
	echo "raw sectors differ: forcing an ext4 journal checkpoint, checking again"
	"$ADB" shell su -c 'sync; echo 3 > /proc/sys/vm/drop_caches; sync'
	got=$(python3 - "$EXT" <<'EOF' | "$ADB" shell su -c 'sh -s'
import json, sys
ext = json.load(open(sys.argv[1]))
cmds = ' ; '.join(f'dd if=/dev/block/bootdevice/by-name/userdata bs=4096 skip={s // 8} count={n // 8} iflag=direct 2>/dev/null'
                  for s, n in ext)
print(f'( {cmds} ) | sha256sum | cut -d" " -f1')
EOF
)
	got=$(echo "$got" | tr -d '\r')
	echo "  $got"
fi
[ "$got" = "$want" ] && echo "OK: raw eMMC sectors match the image" || { echo "MISMATCH" >&2; exit 1; }
