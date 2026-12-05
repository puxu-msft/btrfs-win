#!/usr/bin/env bash
set -euo pipefail

# Generate deterministic benchmark Btrfs images (bench_ro.img and bench_rw.img) and bench_manifest.json.
# Must be run inside Linux (WSL2) as root with btrfs.ko and btrfs-progs installed.

OUT_DIR="${1:-$(cd "$(dirname "$0")" && pwd)/fixtures}"
WORK_DIR="/tmp/btrfs-win-bench-fixtures-$$"
MNT_DIR="$WORK_DIR/mnt"

cleanup() {
    set +e
    if mountpoint -q "$MNT_DIR" 2>/dev/null; then
        umount "$MNT_DIR"
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

modprobe btrfs 2>/dev/null || true
mkdir -p "$OUT_DIR" "$MNT_DIR"

echo "[1/2] Generating bench_ro.img (256 MiB)..."
RO_IMG="$WORK_DIR/bench_ro.img"
truncate -s 256M "$RO_IMG"
mkfs.btrfs -q -L "bench_ro" "$RO_IMG"

mount -o loop "$RO_IMG" "$MNT_DIR"
python3 - "$MNT_DIR" <<'PY'
import hashlib, os, struct, sys

root = sys.argv[1]

def write_det_file(path: str, seed: str, size: int):
    # Fast deterministic pseudo-random stream using repeated blake2b/sha256 blocks
    os.makedirs(os.path.dirname(path), exist_ok=True)
    chunk_size = 1024 * 1024
    with open(path, "wb") as f:
        written = 0
        block_idx = 0
        while written < size:
            # Generate 64 KiB blocks deterministically via xorshift64* seeded from sha256
            seed_bytes = hashlib.sha256(f"{seed}:{block_idx}".encode()).digest()
            state = struct.unpack("<Q", seed_bytes[:8])[0] | 1
            take = min(chunk_size, size - written)
            words = (take + 7) // 8
            buf = bytearray(words * 8)
            # Fast batch generation in Python
            vals = []
            mask = 0xFFFFFFFFFFFFFFFF
            mul = 2685821657736338717
            for _ in range(words):
                state ^= (state >> 12) & mask
                state ^= (state << 25) & mask
                state ^= (state >> 27) & mask
                vals.append((state * mul) & mask)
            struct.pack_into(f"<{words}Q", buf, 0, *vals)
            f.write(memoryview(buf)[:take])
            written += take
            block_idx += 1

write_det_file(os.path.join(root, "seq_32m.bin"), "bench_seq_32m_a", 32 * 1024 * 1024)
write_det_file(os.path.join(root, "seq_32m_b.bin"), "bench_seq_32m_b", 32 * 1024 * 1024)

nested = os.path.join(root, "nested", "level1", "level2")
os.makedirs(nested, exist_ok=True)
with open(os.path.join(nested, "marker.txt"), "wb") as f:
    f.write(b"btrfs-win benchmark nested marker\n")
PY
sync
umount "$MNT_DIR"

for algo in zlib zstd lzo; do
    echo "  adding compressed 2 MiB file ($algo)..."
    mount -o "loop,compress-force=${algo}" "$RO_IMG" "$MNT_DIR"
    python3 - "$MNT_DIR" "$algo" <<'PY'
import os, sys
root, algo = sys.argv[1], sys.argv[2]
d = os.path.join(root, "comp")
os.makedirs(d, exist_ok=True)
target = 2 * 1024 * 1024
path = os.path.join(d, f"{algo}_2m.bin")
with open(path, "wb") as f:
    written = 0
    line_no = 0
    while written < target:
        chunk = f"[{algo}] line={line_no:06d} BTRFS_WIN_BENCH_REPEAT_PATTERN_0123456789abcdef\n".encode()
        if written + len(chunk) > target:
            chunk = chunk[:target - written]
        f.write(chunk)
        written += len(chunk)
        line_no += 1
PY
    sync
    umount "$MNT_DIR"
done

btrfs check --readonly --check-data-csum "$RO_IMG" >/dev/null
cp -f "$RO_IMG" "$OUT_DIR/bench_ro.img"

echo "[2/2] Generating bench_rw.img (256 MiB)..."
RW_IMG="$WORK_DIR/bench_rw.img"
truncate -s 256M "$RW_IMG"
mkfs.btrfs -q -L "bench_rw" "$RW_IMG"
mount -o loop "$RW_IMG" "$MNT_DIR"
echo "bench_rw_seed" > "$MNT_DIR/seed.txt"
sync
umount "$MNT_DIR"
btrfs check --readonly --check-data-csum "$RW_IMG" >/dev/null
cp -f "$RW_IMG" "$OUT_DIR/bench_rw.img"

echo "Building bench_manifest.json..."
mount -o loop,ro "$OUT_DIR/bench_ro.img" "$MNT_DIR"
python3 - "$MNT_DIR" "$OUT_DIR/bench_manifest.json" <<'PY'
import hashlib, json, os, sys

mnt, out_json = sys.argv[1], sys.argv[2]
files = {}
for rel in ["seq_32m.bin", "seq_32m_b.bin", "comp/zlib_2m.bin", "comp/zstd_2m.bin", "comp/lzo_2m.bin", "nested/level1/level2/marker.txt"]:
    full = os.path.join(mnt, rel)
    st = os.stat(full)
    h = hashlib.sha256()
    with open(full, "rb") as f:
        while True:
            b = f.read(1024 * 1024)
            if not b:
                break
            h.update(b)
    files[rel] = {"size": st.st_size, "sha256": h.hexdigest()}

with open(out_json, "w", encoding="utf-8") as f:
    json.dump({"bench_ro": files}, f, indent=2)
print("Wrote", out_json)
PY
umount "$MNT_DIR"
echo "BENCH_FIXTURES_DONE"
