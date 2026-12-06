#!/usr/bin/env bash
set -euo pipefail

# Verify a Btrfs disk image using real Linux btrfs-progs and Linux kernel mount.
# Usage:
#   verify_image.sh <image_path> [--manifest <expected_entries.json>] [--rw-probe]
#
# expected_entries.json format:
#   {
#     "entries": [
#       {"path": "a/b.txt", "type": "file", "size": 12, "sha256": "..."},
#       {"path": "a", "type": "dir"},
#       {"path": "lnk", "type": "symlink", "target": "a/b.txt"}
#     ],
#     "exact": true   # optional; if true, fails on unexpected extra entries
#   }

IMG_SRC="${1:?image path required}"
shift

MANIFEST=""
RW_PROBE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --manifest)
            MANIFEST="${2:?manifest path required}"
            shift 2
            ;;
        --rw-probe)
            RW_PROBE=1
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

WORK_DIR="/tmp/btrfs-win-verify-$$"
MNT_DIR="$WORK_DIR/mnt"
IMG="$WORK_DIR/test.img"

cleanup() {
    set +e
    if mountpoint -q "$MNT_DIR" 2>/dev/null; then
        umount "$MNT_DIR"
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

exec 9>/tmp/btrfs-win-wsl-loop.lock
flock -x 9

modprobe btrfs 2>/dev/null || true
mkdir -p "$MNT_DIR"
# Copy to local Linux tmpfs/ext4 so loop mount never suffers drvfs locking issues
cp -f "$IMG_SRC" "$IMG"
chmod u+w "$IMG"

echo "=== [1] btrfs check --readonly --check-data-csum ==="
btrfs check --readonly --check-data-csum "$IMG"

echo "=== [2] Linux kernel mount -o loop,ro ==="
mount -o loop,ro -t btrfs "$IMG" "$MNT_DIR"

if [[ -n "$MANIFEST" ]]; then
    echo "=== [3] Verifying filesystem contents against manifest ==="
    python3 - "$MNT_DIR" "$MANIFEST" <<'PY'
import hashlib, json, os, stat, sys

mnt_dir, manifest_path = sys.argv[1], sys.argv[2]
with open(manifest_path, "r", encoding="utf-8") as f:
    spec = json.load(f)

expected = spec.get("entries", [])
exact = spec.get("exact", True)

actual = {}
for dirpath, dirnames, filenames in os.walk(mnt_dir, followlinks=False):
    dirnames.sort()
    filenames.sort()
    rel_dir = os.path.relpath(dirpath, mnt_dir)
    if rel_dir != ".":
        actual[rel_dir.replace("\\", "/")] = {"type": "dir"}
    # TEST-ORACLE-DIR-SYMLINK: symlinks pointing to directories appear in dirnames when
    # followlinks=False; record them via lstat and prune from dirnames so os.walk does not descend.
    real_subdirs = []
    for dn in dirnames:
        full = os.path.join(dirpath, dn)
        st = os.lstat(full)
        if stat.S_ISLNK(st.st_mode):
            rel = os.path.relpath(full, mnt_dir).replace("\\", "/")
            actual[rel] = {"type": "symlink", "target": os.readlink(full)}
        else:
            real_subdirs.append(dn)
    dirnames[:] = real_subdirs
    for fn in filenames:
        full = os.path.join(dirpath, fn)
        rel = os.path.relpath(full, mnt_dir).replace("\\", "/")
        st = os.lstat(full)
        if stat.S_ISLNK(st.st_mode):
            actual[rel] = {"type": "symlink", "target": os.readlink(full)}
        elif stat.S_ISREG(st.st_mode):
            h = hashlib.sha256()
            with open(full, "rb") as rf:
                while True:
                    b = rf.read(65536)
                    if not b:
                        break
                    h.update(b)
            actual[rel] = {"type": "file", "size": st.st_size, "sha256": h.hexdigest()}
        else:
            actual[rel] = {"type": "other", "mode": st.st_mode}

errors = []
expected_paths = set()
for item in expected:
    p = item["path"].lstrip("/")
    expected_paths.add(p)
    if p not in actual:
        errors.append(f"MISSING: {p}")
        continue
    act = actual[p]
    if act["type"] != item["type"]:
        errors.append(f"TYPE MISMATCH {p}: expected {item['type']}, got {act['type']}")
        continue
    if item["type"] == "file":
        if "size" in item and act["size"] != item["size"]:
            errors.append(f"SIZE MISMATCH {p}: expected {item['size']}, got {act['size']}")
        if "sha256" in item and act["sha256"] != item["sha256"]:
            errors.append(f"SHA256 MISMATCH {p}: expected {item['sha256']}, got {act['sha256']}")
    elif item["type"] == "symlink":
        if "target" in item and act["target"] != item["target"]:
            errors.append(f"SYMLINK MISMATCH {p}: expected {item['target']}, got {act['target']}")

if exact:
    extra = sorted(set(actual.keys()) - expected_paths)
    for p in extra:
        errors.append(f"UNEXPECTED EXTRA: {p} ({actual[p]['type']})")

if errors:
    for e in errors:
        print("FAIL:", e, file=sys.stderr)
    sys.exit(1)

print(f"OK: verified {len(expected)} entries (exact={exact})")
PY
fi

umount "$MNT_DIR"

if [[ "$RW_PROBE" -eq 1 ]]; then
    echo "=== [4] Linux kernel RW mount + write + btrfs check ==="
    mount -o loop,rw -t btrfs "$IMG" "$MNT_DIR"
    echo "linux-rw-probe-ok" > "$MNT_DIR/.linux_rw_probe"
    mkdir -p "$MNT_DIR/.linux_rw_dir"
    dd if=/dev/urandom of="$MNT_DIR/.linux_rw_dir/rand.bin" bs=4096 count=16 status=none
    sync
    umount "$MNT_DIR"
    btrfs check --readonly --check-data-csum "$IMG"
fi

echo "VERIFY_PASS"
