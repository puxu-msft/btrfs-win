#!/usr/bin/env bash
set -euo pipefail

# Generate deterministic golden Btrfs disk images and a JSON manifest for cross-language testing.
# Must be run inside Linux (WSL2) as root with btrfs.ko and btrfs-progs installed.

OUT_DIR="${1:-$(cd "$(dirname "$0")" && pwd)/fixtures}"
WORK_DIR="/tmp/btrfs-win-golden-$$"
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

# Deterministic content generator via python3
populate_standard_tree() {
    local root="$1"
    python3 - "$root" <<'PY'
import hashlib, os, sys

root = sys.argv[1]

def det_bytes(seed: str, length: int) -> bytes:
    out = bytearray()
    counter = 0
    while len(out) < length:
        h = hashlib.sha256(f"{seed}:{counter}".encode()).digest()
        out.extend(h)
        counter += 1
    return bytes(out[:length])

# 1. Empty file
with open(os.path.join(root, "empty.txt"), "wb") as f:
    pass

# 2. Small inline extent file
with open(os.path.join(root, "small.txt"), "wb") as f:
    f.write(b"Hello Btrfs on Windows!\nLine 2: deterministic inline extent.\n")

# 3. 4 KiB boundary file
with open(os.path.join(root, "mid_4k.bin"), "wb") as f:
    f.write(det_bytes("mid_4k", 4096))

# 4. Large 1 MiB multi-extent file
with open(os.path.join(root, "large_1m.bin"), "wb") as f:
    f.write(det_bytes("large_1m", 1024 * 1024))

# 5. Sparse file with holes
with open(os.path.join(root, "sparse.bin"), "wb") as f:
    f.write(det_bytes("sparse_head", 4096))
    f.seek(65536)
    f.write(det_bytes("sparse_mid", 8192))
    f.seek(262144)
    f.write(det_bytes("sparse_tail", 4096))
    f.truncate(327680)

# 6. Nested directories
nested = os.path.join(root, "dir1", "dir2", "dir3")
os.makedirs(nested, exist_ok=True)
with open(os.path.join(nested, "deep.txt"), "wb") as f:
    f.write(b"deeply nested content\n")

# 7. Unicode and spaces
with open(os.path.join(root, "中文文件.txt"), "wb") as f:
    f.write("你好 Btrfs Windows 测试\n".encode("utf-8"))
with open(os.path.join(root, "space name.txt"), "wb") as f:
    f.write(b"file with space in name\n")

# 8. Symlinks
os.symlink("small.txt", os.path.join(root, "link_rel"))
os.symlink("dir1/dir2/dir3/deep.txt", os.path.join(root, "link_nested"))

# 9. Hard links
hard_a = os.path.join(root, "hard_a.txt")
hard_b = os.path.join(root, "hard_b.txt")
with open(hard_a, "wb") as f:
    f.write(b"shared inode hardlink content\n")
os.link(hard_a, hard_b)
PY
}

populate_many_files() {
    local root="$1"
    python3 - "$root" <<'PY'
import os, sys
d = os.path.join(sys.argv[1], "many_files")
os.makedirs(d, exist_ok=True)
for i in range(160):
    with open(os.path.join(d, f"file_{i:04d}.txt"), "wb") as f:
        f.write(f"entry {i:04d} payload for multi-leaf btree test\n".encode())
PY
}

populate_prealloc() {
    local root="$1"
    python3 - "$root" <<'PY'
import os, sys
p = os.path.join(sys.argv[1], "prealloc.bin")
fd = os.open(p, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
try:
    os.posix_fallocate(fd, 0, 65536)
    os.pwrite(fd, b"PREALLOC_HEADER_DATA", 0)
    os.pwrite(fd, b"PREALLOC_MID_DATA", 32768)
finally:
    os.close(fd)
PY
}

create_image() {
    local name="$1"
    shift
    local img="$WORK_DIR/${name}.img"
    truncate -s 128M "$img"
    mkfs.btrfs -q -L "${name:0:32}" "$@" "$img"
    echo "$img"
}

finalize_image() {
    local src="$1"
    local name="$2"
    btrfs check --readonly --check-data-csum "$src" >/dev/null
    cp -f "$src" "$OUT_DIR/${name}.img"
}

echo "[1/10] default_crc32c..."
img=$(create_image "default_crc32c")
mount -o loop "$img" "$MNT_DIR"
populate_standard_tree "$MNT_DIR"
populate_many_files "$MNT_DIR"
populate_prealloc "$MNT_DIR"
btrfs subvolume create "$MNT_DIR/subvol_a" >/dev/null
echo "subvol_a file content" > "$MNT_DIR/subvol_a/sv_file.txt"
btrfs subvolume create "$MNT_DIR/subvol_a/nested_sv" >/dev/null
echo "nested subvolume content" > "$MNT_DIR/subvol_a/nested_sv/inner.txt"
btrfs subvolume snapshot -r "$MNT_DIR/subvol_a" "$MNT_DIR/snap_a" >/dev/null
sync
umount "$MNT_DIR"
finalize_image "$img" "default_crc32c"

echo "[2/10] bgt_crc32c (block-group-tree)..."
img=$(create_image "bgt_crc32c" -O block-group-tree)
mount -o loop "$img" "$MNT_DIR"
populate_standard_tree "$MNT_DIR"
btrfs subvolume create "$MNT_DIR/subvol_bgt" >/dev/null
echo "block-group-tree subvol" > "$MNT_DIR/subvol_bgt/hello.txt"
sync
umount "$MNT_DIR"
finalize_image "$img" "bgt_crc32c"

echo "[3/10] classic_v1 (no fst, no no-holes, no skinny-metadata)..."
img=$(create_image "classic_v1" -O ^free-space-tree,^no-holes,^skinny-metadata)
mount -o loop "$img" "$MNT_DIR"
populate_standard_tree "$MNT_DIR"
sync
umount "$MNT_DIR"
finalize_image "$img" "classic_v1"

for csum in xxhash sha256 blake2; do
    echo "[csum] csum_${csum}..."
    img=$(create_image "csum_${csum}" --csum "$csum")
    mount -o loop "$img" "$MNT_DIR"
    populate_standard_tree "$MNT_DIR"
    sync
    umount "$MNT_DIR"
    finalize_image "$img" "csum_${csum}"
done

echo "[7/10] compressed (zlib, zstd, lzo)..."
img=$(create_image "compressed")
for algo in zlib zstd lzo; do
    mount -o "loop,compress-force=${algo}" "$img" "$MNT_DIR"
    python3 - "$MNT_DIR" "$algo" <<'PY'
import hashlib, os, sys
root, algo = sys.argv[1], sys.argv[2]
d = os.path.join(root, algo)
os.makedirs(d, exist_ok=True)

# Small compressible file
with open(os.path.join(d, "small.txt"), "wb") as f:
    f.write((f"[{algo}] repeated pattern line 0123456789abcdef\n" * 40).encode())

# Multi-page 256 KiB compressible file
with open(os.path.join(d, "large_text.txt"), "wb") as f:
    for i in range(4096):
        f.write(f"line={i:05d} algo={algo} AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n".encode())

# Mixed compressible + incompressible random + compressible
def det_rand(seed, n):
    out = bytearray()
    c = 0
    while len(out) < n:
        out.extend(hashlib.sha256(f"{seed}:{c}".encode()).digest())
        c += 1
    return bytes(out[:n])

with open(os.path.join(d, "mixed.bin"), "wb") as f:
    f.write((b"COMPRESSIBLE_BLOCK_" * 4096)[:65536])
    f.write(det_rand(f"mixed_{algo}", 65536))
    f.write((b"TRAILING_TEXT_BLOCK_" * 4096)[:65536])

# Sparse + compressed
with open(os.path.join(d, "sparse_comp.bin"), "wb") as f:
    f.write((b"SPARSE_COMP_HEAD_" * 1024)[:16384])
    f.seek(131072)
    f.write((b"SPARSE_COMP_TAIL_" * 1024)[:24576])
    f.truncate(196608)
PY
    sync
    umount "$MNT_DIR"
done
finalize_image "$img" "compressed"

echo "[8/10] rw_base_default..."
img=$(create_image "rw_base_default")
mount -o loop "$img" "$MNT_DIR"
echo "initial readme" > "$MNT_DIR/init.txt"
mkdir -p "$MNT_DIR/existing_dir"
echo "existing child" > "$MNT_DIR/existing_dir/child.txt"
sync
umount "$MNT_DIR"
finalize_image "$img" "rw_base_default"

echo "[9/10] rw_base_bgt..."
img=$(create_image "rw_base_bgt" -O block-group-tree)
mount -o loop "$img" "$MNT_DIR"
echo "initial bgt readme" > "$MNT_DIR/init.txt"
mkdir -p "$MNT_DIR/existing_dir"
echo "existing bgt child" > "$MNT_DIR/existing_dir/child.txt"
sync
umount "$MNT_DIR"
finalize_image "$img" "rw_base_bgt"

echo "[10/10] rw_base_classic..."
img=$(create_image "rw_base_classic" -O ^free-space-tree,^no-holes,^skinny-metadata)
mount -o loop "$img" "$MNT_DIR"
echo "initial classic readme" > "$MNT_DIR/init.txt"
mkdir -p "$MNT_DIR/existing_dir"
echo "existing classic child" > "$MNT_DIR/existing_dir/child.txt"
sync
umount "$MNT_DIR"
finalize_image "$img" "rw_base_classic"

echo "Building manifest.json from real Linux kernel mounts..."
python3 - "$OUT_DIR" "$MNT_DIR" <<'PY'
import hashlib, json, os, stat, subprocess, sys

out_dir, mnt_dir = sys.argv[1], sys.argv[2]

images = [
    "default_crc32c",
    "bgt_crc32c",
    "classic_v1",
    "csum_xxhash",
    "csum_sha256",
    "csum_blake2",
    "compressed",
    "rw_base_default",
    "rw_base_bgt",
    "rw_base_classic",
]

manifest = {"images": {}}

for name in images:
    img_path = os.path.join(out_dir, f"{name}.img")
    # Parse superblock info via dump-super
    dump = subprocess.check_output(["btrfs", "inspect-internal", "dump-super", img_path], text=True)
    meta = {}
    for line in dump.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0] in ("csum_type", "sectorsize", "nodesize", "generation", "incompat_flags", "compat_ro_flags", "label"):
            meta[parts[0]] = " ".join(parts[1:])

    subprocess.check_call(["mount", "-o", "loop,ro", img_path, mnt_dir])
    try:
        entries = []
        for dirpath, dirnames, filenames in os.walk(mnt_dir, followlinks=False):
            dirnames.sort()
            filenames.sort()
            rel_dir = os.path.relpath(dirpath, mnt_dir)
            if rel_dir != ".":
                st = os.lstat(dirpath)
                entries.append({
                    "path": rel_dir.replace("\\", "/"),
                    "type": "dir",
                    "mode": stat.S_IMODE(st.st_mode),
                    "ino": st.st_ino,
                })
            for fn in filenames:
                full = os.path.join(dirpath, fn)
                rel = os.path.relpath(full, mnt_dir).replace("\\", "/")
                st = os.lstat(full)
                if stat.S_ISLNK(st.st_mode):
                    entries.append({
                        "path": rel,
                        "type": "symlink",
                        "target": os.readlink(full),
                        "mode": stat.S_IMODE(st.st_mode),
                        "ino": st.st_ino,
                    })
                elif stat.S_ISREG(st.st_mode):
                    h = hashlib.sha256()
                    with open(full, "rb") as f:
                        while True:
                            chunk = f.read(65536)
                            if not chunk:
                                break
                            h.update(chunk)
                    entries.append({
                        "path": rel,
                        "type": "file",
                        "size": st.st_size,
                        "sha256": h.hexdigest(),
                        "mode": stat.S_IMODE(st.st_mode),
                        "nlink": st.st_nlink,
                        "ino": st.st_ino,
                    })
        # Also record subvolume list
        sv_out = subprocess.check_output(["btrfs", "subvolume", "list", mnt_dir], text=True)
        subvols = [line.strip() for line in sv_out.splitlines() if line.strip()]
    finally:
        subprocess.check_call(["umount", mnt_dir])

    entries.sort(key=lambda e: e["path"])
    manifest["images"][name] = {
        "file": f"{name}.img",
        "superblock": meta,
        "subvolumes": subvols,
        "entries": entries,
    }

with open(os.path.join(out_dir, "manifest.json"), "w", encoding="utf-8") as f:
    json.dump(manifest, f, indent=2, ensure_ascii=False)

print(f"Generated {len(images)} golden images and manifest.json in {out_dir}")
PY
