package btrfs

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"strconv"
	"strings"
)

var (
	// ErrVerityCorrupt indicates an fs-verity Merkle tree or file data integrity verification failure.
	ErrVerityCorrupt = errors.New("btrfs: fs-verity integrity verification failed")
	// ErrNotVerity indicates the target file does not have fs-verity enabled.
	ErrNotVerity = errors.New("btrfs: file does not have fs-verity enabled")
)

const (
	fsVerityVersion        uint8  = 1
	fsVerityHashAlgSHA256  uint8  = 1
	fsVerityLogBlockSize   uint8  = 12
	fsVerityBlockSize      uint64 = 1 << fsVerityLogBlockSize // 4096
	fsVerityDigestSize     uint64 = 32
	fsVerityHashesPerBlock uint64 = fsVerityBlockSize / fsVerityDigestSize // 128
	fsVerityDescriptorSize        = 256
	verityDescItemSize            = 24
)

// FsVerityDescriptor represents Linux struct fsverity_descriptor (256 bytes).
type FsVerityDescriptor struct {
	Version       uint8
	HashAlgorithm uint8
	LogBlockSize  uint8
	SaltSize      uint8
	DataSize      uint64
	RootHash      [32]byte
	Salt          [32]byte
	Raw           [fsVerityDescriptorSize]byte
}

func MarshalFsVerityDescriptor(dataSize uint64, rootHash [32]byte) [fsVerityDescriptorSize]byte {
	var raw [fsVerityDescriptorSize]byte
	raw[0] = fsVerityVersion
	raw[1] = fsVerityHashAlgSHA256
	raw[2] = fsVerityLogBlockSize
	raw[3] = 0 // salt_size = 0
	binary.LittleEndian.PutUint64(raw[8:16], dataSize)
	copy(raw[16:48], rootHash[:])
	return raw
}

func ParseFsVerityDescriptor(b []byte) (FsVerityDescriptor, error) {
	if len(b) < fsVerityDescriptorSize {
		return FsVerityDescriptor{}, fmt.Errorf("%w: descriptor too short (%d)", ErrVerityCorrupt, len(b))
	}
	var d FsVerityDescriptor
	copy(d.Raw[:], b[:fsVerityDescriptorSize])
	d.Version = b[0]
	d.HashAlgorithm = b[1]
	d.LogBlockSize = b[2]
	d.SaltSize = b[3]
	d.DataSize = binary.LittleEndian.Uint64(b[8:16])
	copy(d.RootHash[:], b[16:48])
	copy(d.Salt[:], b[80:112])
	if d.Version != fsVerityVersion {
		return FsVerityDescriptor{}, fmt.Errorf("%w: unsupported version %d", ErrVerityCorrupt, d.Version)
	}
	if d.HashAlgorithm != fsVerityHashAlgSHA256 {
		return FsVerityDescriptor{}, fmt.Errorf("%w: unsupported hash algorithm %d", ErrVerityCorrupt, d.HashAlgorithm)
	}
	if d.LogBlockSize != fsVerityLogBlockSize {
		return FsVerityDescriptor{}, fmt.Errorf("%w: unsupported log_blocksize %d", ErrVerityCorrupt, d.LogBlockSize)
	}
	return d, nil
}

// computeMerkleTreeLevels calculates standard Linux fs-verity SHA-256 Merkle tree geometry for dataSize bytes.
// Returns top-down level block counts (level 0 in returned slice = top level at offset 0 of Merkle stream)
// and their byte offsets within the concatenated Merkle tree stream.
type verityLevelInfo struct {
	blockCount uint64
	byteOffset uint64
}

func computeVerityLayout(dataSize uint64) []verityLevelInfo {
	if dataSize <= fsVerityBlockSize {
		return nil // 0 Merkle tree blocks needed
	}
	numDataBlocks := (dataSize + fsVerityBlockSize - 1) / fsVerityBlockSize
	// Build bottom-up counts first: bottom = level hashing data blocks.
	var bottomUp []uint64
	cur := numDataBlocks
	for cur > 1 {
		next := (cur + fsVerityHashesPerBlock - 1) / fsVerityHashesPerBlock
		bottomUp = append(bottomUp, next)
		cur = next
	}
	// Reverse to top-down (root-most level at byteOffset 0, matching Linux fs/verity).
	levels := make([]verityLevelInfo, len(bottomUp))
	var off uint64
	for i := 0; i < len(bottomUp); i++ {
		cnt := bottomUp[len(bottomUp)-1-i]
		levels[i] = verityLevelInfo{blockCount: cnt, byteOffset: off}
		off += cnt * fsVerityBlockSize
	}
	return levels
}

// buildFsVerityMerkle constructs the standard Linux SHA-256 fs-verity Merkle tree & root hash for data.
// Uses our multi-core AVX2 fastBatchSHA256 for large files!
func buildFsVerityMerkle(data []byte) (rootHash [32]byte, merkleBytes []byte) {
	dataSize := uint64(len(data))
	if dataSize == 0 {
		return [32]byte{}, nil
	}
	numDataBlocks := (dataSize + fsVerityBlockSize - 1) / fsVerityBlockSize
	blocks := make([][]byte, numDataBlocks)
	for i := uint64(0); i < numDataBlocks; i++ {
		start := i * fsVerityBlockSize
		end := start + fsVerityBlockSize
		if end <= dataSize {
			blocks[i] = data[start:end]
		} else {
			pad := make([]byte, fsVerityBlockSize)
			copy(pad, data[start:dataSize])
			blocks[i] = pad
		}
	}
	digests := make([][32]byte, numDataBlocks)
	fastBatchSHA256(blocks, digests)

	if numDataBlocks == 1 {
		return digests[0], nil
	}

	// Build bottom-up levels of 4 KiB hash blocks until a single top block remains.
	var bottomUpLevels [][]byte
	curDigests := digests
	for {
		numBlocks := (uint64(len(curDigests)) + fsVerityHashesPerBlock - 1) / fsVerityHashesPerBlock
		levelBuf := make([]byte, numBlocks*fsVerityBlockSize)
		for i, d := range curDigests {
			copy(levelBuf[uint64(i)*fsVerityDigestSize:uint64(i+1)*fsVerityDigestSize], d[:])
		}
		bottomUpLevels = append(bottomUpLevels, levelBuf)
		if numBlocks == 1 {
			rootHash = fastSHA256(levelBuf)
			break
		}
		parentBlocks := make([][]byte, numBlocks)
		for i := uint64(0); i < numBlocks; i++ {
			parentBlocks[i] = levelBuf[i*fsVerityBlockSize : (i+1)*fsVerityBlockSize]
		}
		nextDigests := make([][32]byte, numBlocks)
		fastBatchSHA256(parentBlocks, nextDigests)
		curDigests = nextDigests
	}

	// Concatenate top-down (root-most level first at offset 0).
	totalLen := 0
	for _, lv := range bottomUpLevels {
		totalLen += len(lv)
	}
	merkleBytes = make([]byte, 0, totalLen)
	for i := len(bottomUpLevels) - 1; i >= 0; i-- {
		merkleBytes = append(merkleBytes, bottomUpLevels[i]...)
	}
	return rootHash, merkleBytes
}

// ComputeFsVerityDigest returns the standard Linux fs-verity file measurement ("sha256:<64-hex>")
// for raw data (pure reference calculation matching fsverity digest / FS_IOC_MEASURE_VERITY).
func ComputeFsVerityDigest(data []byte) string {
	rootHash, _ := buildFsVerityMerkle(data)
	desc := MarshalFsVerityDescriptor(uint64(len(data)), rootHash)
	fileDigest := fastSHA256(desc[:])
	return "sha256:" + hex.EncodeToString(fileDigest[:])
}

// EnableVerity builds the SHA-256 4 KiB Merkle tree and 256-byte fsverity_descriptor for regular file p,
// writes VERITY_DESC_ITEM (36) / VERITY_MERKLE_ITEM (37), sets InodeROVerity and CompatROVerity,
// and returns the standard "sha256:<64-hex>" file measurement.
func (fs *FS) EnableVerity(p string) (string, error) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return "", ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitLocked(); err != nil {
			return "", err
		}
	}

	res, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return "", err
	}
	if !res.item.IsRegular() {
		return "", fmt.Errorf("btrfs: verity only supported on regular files: %s", p)
	}
	if res.item.Flags&InodeROVerity != 0 {
		return fs.measureVerityLocked(res.subvolID, res.ino, res.item)
	}

	// Read full file contents (verifying Btrfs data CSUMs if present).
	var fileData []byte
	if res.item.Size > 0 {
		fileData = make([]byte, res.item.Size)
		if _, err := fs.readInodeDataRaw(res.subvolID, res.ino, res.item, fileData, 0); err != nil {
			return "", err
		}
	}

	rootHash, merkleBytes := buildFsVerityMerkle(fileData)
	descRaw := MarshalFsVerityDescriptor(res.item.Size, rootHash)
	fileDigest := fastSHA256(descRaw[:])

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return "", err
	}
	fsTree, err := t.tree(res.subvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}

	// Write VERITY_DESC_ITEM offset 0 (24B header: size=256, reserved[2]=0) and offset 1 (256B descriptor).
	var descHdr [verityDescItemSize]byte
	binary.LittleEndian.PutUint64(descHdr[0:8], fsVerityDescriptorSize)
	if err := fsTree.Put(DiskKey{ObjectID: res.ino, Type: VerityDescItemKey, Offset: 0}, descHdr[:]); err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}
	if err := fsTree.Put(DiskKey{ObjectID: res.ino, Type: VerityDescItemKey, Offset: 1}, descRaw[:]); err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}

	// Write VERITY_MERKLE_ITEM chunks (4096B on 16 KiB nodes; 2048B on 4 KiB mixed-bg nodes).
	chunkSz := uint64(fsVerityBlockSize)
	maxLeaf := uint64(fs.sb.NodeSize) - HeaderSize - ItemSize - 128
	if chunkSz > maxLeaf {
		chunkSz = 2048
	}
	for off := uint64(0); off < uint64(len(merkleBytes)); off += chunkSz {
		end := min(off+chunkSz, uint64(len(merkleBytes)))
		if err := fsTree.Put(DiskKey{ObjectID: res.ino, Type: VerityMerkleItemKey, Offset: off}, merkleBytes[off:end]); err != nil {
			fs.rollbackFailedCommitLocked()
			return "", err
		}
	}

	// Set InodeROVerity on inode and CompatROVerity on superblock.
	inode, err := t.getInodeTx(fsTree, res.ino)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}
	inode.Flags |= InodeROVerity
	inode.TransID = t.gen
	inode.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: res.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode)); err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}
	t.usedVerity = true

	if err := fs.commitLocked(); err != nil {
		return "", err
	}
	return "sha256:" + hex.EncodeToString(fileDigest[:]), nil
}

// MeasureVerity verifies the full Merkle tree and data integrity of verity-enabled file p
// and returns its standard "sha256:<64-hex>" measurement.
func (fs *FS) MeasureVerity(p string) (string, error) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	res, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return "", err
	}
	if res.item.Flags&InodeROVerity == 0 {
		return "", fmt.Errorf("%w: %s", ErrNotVerity, p)
	}
	return fs.measureVerityLocked(res.subvolID, res.ino, res.item)
}

func (fs *FS) loadVerityDescriptorLocked(subvolID, ino uint64) (FsVerityDescriptor, error) {
	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return FsVerityDescriptor{}, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	hdrItem, found, err := fs.Search(rootBytenr, DiskKey{ObjectID: ino, Type: VerityDescItemKey, Offset: 0})
	if err != nil {
		return FsVerityDescriptor{}, err
	}
	if !found || len(hdrItem.Data) < verityDescItemSize {
		return FsVerityDescriptor{}, fmt.Errorf("%w: missing VERITY_DESC_ITEM header for ino=%d", ErrVerityCorrupt, ino)
	}
	descSize := binary.LittleEndian.Uint64(hdrItem.Data[0:8])
	if descSize < fsVerityDescriptorSize {
		return FsVerityDescriptor{}, fmt.Errorf("%w: invalid descriptor size %d", ErrVerityCorrupt, descSize)
	}
	descItem, found, err := fs.Search(rootBytenr, DiskKey{ObjectID: ino, Type: VerityDescItemKey, Offset: 1})
	if err != nil {
		return FsVerityDescriptor{}, err
	}
	if !found {
		return FsVerityDescriptor{}, fmt.Errorf("%w: missing VERITY_DESC_ITEM payload for ino=%d", ErrVerityCorrupt, ino)
	}
	return ParseFsVerityDescriptor(descItem.Data)
}

func (fs *FS) readVerityMerkleBlockLocked(subvolID, ino, byteOffset uint64) ([]byte, error) {
	rootBytenr, ok := fs.liveSubvolRootLocked(subvolID)
	if !ok {
		return nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	// Fast path: exact 4 KiB item at byteOffset (standard 16 KiB nodes).
	if item, found, err := fs.Search(rootBytenr, DiskKey{ObjectID: ino, Type: VerityMerkleItemKey, Offset: byteOffset}); err != nil {
		return nil, err
	} else if found && uint64(len(item.Data)) == fsVerityBlockSize {
		return item.Data, nil
	}
	// Multi-item assembly (for 4 KiB nodes where Merkle blocks are split into 2 KiB items).
	out := make([]byte, fsVerityBlockSize)
	var filled uint64
	minKey := DiskKey{ObjectID: ino, Type: VerityMerkleItemKey, Offset: byteOffset}
	maxKey := DiskKey{ObjectID: ino, Type: VerityMerkleItemKey, Offset: byteOffset + fsVerityBlockSize - 1}
	if err := fs.ScanRange(rootBytenr, minKey, maxKey, func(item LeafItem) error {
		rel := item.Key.Offset - byteOffset
		if rel >= fsVerityBlockSize {
			return errStopScan
		}
		n := copy(out[rel:], item.Data)
		filled += uint64(n)
		return nil
	}); err != nil {
		return nil, err
	}
	if filled != fsVerityBlockSize {
		return nil, fmt.Errorf("%w: truncated VERITY_MERKLE_ITEM at offset %d (got %d/%d)", ErrVerityCorrupt, byteOffset, filled, fsVerityBlockSize)
	}
	return out, nil
}

// verifyVerityBlocksLocked verifies every 4 KiB data block [startBlock..endBlock) against the on-disk Merkle tree.
func (fs *FS) verifyVerityBlocksLocked(subvolID, ino uint64, inode InodeItem, startBlock, endBlock uint64, alignedData []byte) error {
	desc, err := fs.loadVerityDescriptorLocked(subvolID, ino)
	if err != nil {
		return err
	}
	if desc.DataSize != inode.Size {
		return fmt.Errorf("%w: descriptor data_size=%d != inode size=%d", ErrVerityCorrupt, desc.DataSize, inode.Size)
	}
	if desc.DataSize == 0 {
		var zero [32]byte
		if desc.RootHash != zero {
			return fmt.Errorf("%w: non-zero root hash for empty file", ErrVerityCorrupt)
		}
		return nil
	}

	levels := computeVerityLayout(desc.DataSize)
	if len(levels) == 0 {
		// Single-block file (size <= 4096): root_hash == SHA256(block 0).
		if startBlock == 0 && endBlock >= 1 {
			h := fastSHA256(alignedData[:fsVerityBlockSize])
			if h != desc.RootHash {
				return fmt.Errorf("%w: block 0 digest mismatch", ErrVerityCorrupt)
			}
		}
		return nil
	}

	// Cache verified Merkle blocks during this call to avoid re-hashing shared ancestors.
	verifiedBlocks := make(map[uint64][]byte)
	var getVerifiedMerkleBlock func(levelIdx int, blkIdx uint64) ([]byte, error)
	getVerifiedMerkleBlock = func(levelIdx int, blkIdx uint64) ([]byte, error) {
		lv := levels[levelIdx]
		if blkIdx >= lv.blockCount {
			return nil, fmt.Errorf("%w: merkle block %d out of bounds at level %d", ErrVerityCorrupt, blkIdx, levelIdx)
		}
		byteOff := lv.byteOffset + blkIdx*fsVerityBlockSize
		if b, ok := verifiedBlocks[byteOff]; ok {
			return b, nil
		}
		raw, err := fs.readVerityMerkleBlockLocked(subvolID, ino, byteOff)
		if err != nil {
			return nil, err
		}
		h := fastSHA256(raw)
		if levelIdx == 0 {
			if h != desc.RootHash {
				return nil, fmt.Errorf("%w: merkle root block hash mismatch", ErrVerityCorrupt)
			}
		} else {
			parentBlkIdx := blkIdx / fsVerityHashesPerBlock
			slot := blkIdx % fsVerityHashesPerBlock
			parentRaw, err := getVerifiedMerkleBlock(levelIdx-1, parentBlkIdx)
			if err != nil {
				return nil, err
			}
			exp := parentRaw[slot*fsVerityDigestSize : (slot+1)*fsVerityDigestSize]
			if !bytes.Equal(h[:], exp) {
				return nil, fmt.Errorf("%w: merkle block (level=%d idx=%d) hash mismatch", ErrVerityCorrupt, levelIdx, blkIdx)
			}
		}
		verifiedBlocks[byteOff] = raw
		return raw, nil
	}

	leafLevelIdx := len(levels) - 1
	numBlocks := endBlock - startBlock
	blocks := make([][]byte, numBlocks)
	for i := uint64(0); i < numBlocks; i++ {
		blocks[i] = alignedData[i*fsVerityBlockSize : (i+1)*fsVerityBlockSize]
	}
	digests := make([][32]byte, numBlocks)
	fastBatchSHA256(blocks, digests)

	for i := uint64(0); i < numBlocks; i++ {
		dataBlkIdx := startBlock + i
		leafBlkIdx := dataBlkIdx / fsVerityHashesPerBlock
		slot := dataBlkIdx % fsVerityHashesPerBlock
		leafRaw, err := getVerifiedMerkleBlock(leafLevelIdx, leafBlkIdx)
		if err != nil {
			return err
		}
		exp := leafRaw[slot*fsVerityDigestSize : (slot+1)*fsVerityDigestSize]
		if !bytes.Equal(digests[i][:], exp) {
			return fmt.Errorf("%w: data block %d hash mismatch (ino=%d)", ErrVerityCorrupt, dataBlkIdx, ino)
		}
	}
	return nil
}

func (fs *FS) measureVerityLocked(subvolID, ino uint64, inode InodeItem) (string, error) {
	desc, err := fs.loadVerityDescriptorLocked(subvolID, ino)
	if err != nil {
		return "", err
	}
	if desc.DataSize != inode.Size {
		return "", fmt.Errorf("%w: descriptor data_size=%d != inode size=%d", ErrVerityCorrupt, desc.DataSize, inode.Size)
	}
	if desc.DataSize > 0 {
		numBlocks := (desc.DataSize + fsVerityBlockSize - 1) / fsVerityBlockSize
		alignedBuf := make([]byte, numBlocks*fsVerityBlockSize)
		if _, err := fs.readInodeDataRaw(subvolID, ino, inode, alignedBuf[:desc.DataSize], 0); err != nil {
			return "", err
		}
		if err := fs.verifyVerityBlocksLocked(subvolID, ino, inode, 0, numBlocks, alignedBuf); err != nil {
			return "", err
		}
	} else {
		var zero [32]byte
		if desc.RootHash != zero {
			return "", fmt.Errorf("%w: empty file has non-zero root hash", ErrVerityCorrupt)
		}
	}
	fileDigest := fastSHA256(desc.Raw[:])
	return "sha256:" + hex.EncodeToString(fileDigest[:]), nil
}

// --- Default subvolume get/set ---

// SetDefaultSubvol sets the filesystem's default subvolume (accepting numeric ID like "5"/"256" or path like "/sv1").
func (fs *FS) SetDefaultSubvol(idOrPath string) (uint64, error) {
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitLocked(); err != nil {
			return 0, err
		}
	}

	var targetID uint64
	s := strings.TrimSpace(idOrPath)
	if id, err := strconv.ParseUint(s, 10, 64); err == nil {
		if _, ok := fs.subvols[id]; !ok {
			return 0, fmt.Errorf("%w: subvolume id %d", ErrNotFound, id)
		}
		targetID = id
	} else {
		// Resolve path starting from top-level root tree (5) so nested/non-default subvolumes always resolve cleanly.
		res, err := fs.resolvePath(FSTreeObjectID, s)
		if err != nil {
			return 0, err
		}
		ri, ok := fs.subvols[res.subvolID]
		if !ok || res.ino != ri.RootDirID {
			return 0, fmt.Errorf("btrfs: %q is not a subvolume root", idOrPath)
		}
		targetID = res.subvolID
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return 0, err
	}
	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	defHash := NameHash([]byte("default"))
	defKey := DiskKey{ObjectID: fs.sb.RootDirObjectID, Type: DirItemKey, Offset: defHash}
	di := DirItem{
		Location: DiskKey{ObjectID: targetID, Type: RootItemKey, Offset: 0},
		TransID:  0,
		Type:     FTDir,
		Name:     "default",
	}
	if err := rootTree.Put(defKey, MarshalDirItems([]DirItem{di})); err != nil {
		fs.rollbackFailedCommitLocked()
		return 0, err
	}

	if err := fs.commitLocked(); err != nil {
		return 0, err
	}
	fs.defaultSubvol = targetID
	return targetID, nil
}

// deleteVerityItemsTx removes any VERITY_DESC_ITEM / VERITY_MERKLE_ITEM keys for ino when deleting an inode.
func deleteVerityItemsTx(fsTree *cowTree, ino uint64) error {
	var toDel []DiskKey
	minKey := DiskKey{ObjectID: ino, Type: VerityDescItemKey, Offset: 0}
	maxKey := DiskKey{ObjectID: ino, Type: VerityMerkleItemKey, Offset: math.MaxUint64}
	if err := fsTree.ScanRange(minKey, maxKey, func(item LeafItem) error {
		if item.Key.Type == VerityDescItemKey || item.Key.Type == VerityMerkleItemKey {
			toDel = append(toDel, item.Key)
		}
		return nil
	}); err != nil {
		return err
	}
	for _, k := range toDel {
		if _, err := fsTree.Delete(k); err != nil {
			return err
		}
	}
	return nil
}
