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

// maxVerityMerkleBytes caps in-memory Merkle tree materialization so huge sparse files
// cannot cause OOM or panics on 64-bit hosts (64 MiB Merkle tree covers up to ~8 GiB files).
const maxVerityMerkleBytes uint64 = 64 * 1024 * 1024

var zeroVerityBlockDigest = fastSHA256(make([]byte, fsVerityBlockSize))

// buildFsVerityMerkleFromInode constructs the SHA-256 4 KiB Merkle tree in bounded 64 KiB
// streaming windows (never allocating a full-file buffer) while skipping sparse holes in O(1)
// using the precomputed zero-block SHA-256 digest.
func (fs *FS) buildFsVerityMerkleFromInodeRLocked(subvolID, ino uint64, in InodeItem) (rootHash [32]byte, merkleBytes []byte, err error) {
	dataSize := in.Size
	if dataSize == 0 {
		return [32]byte{}, nil, nil
	}
	levels := computeVerityLayout(dataSize)
	var totalMerkleBytes uint64
	for _, lv := range levels {
		if lv.blockCount > (math.MaxUint64/fsVerityBlockSize) || totalMerkleBytes+lv.blockCount*fsVerityBlockSize < totalMerkleBytes {
			return [32]byte{}, nil, fmt.Errorf("%w: file size %d exceeds representable fs-verity Merkle tree", ErrNoSpace, dataSize)
		}
		totalMerkleBytes += lv.blockCount * fsVerityBlockSize
	}
	if totalMerkleBytes > maxVerityMerkleBytes {
		return [32]byte{}, nil, fmt.Errorf("%w: fs-verity Merkle tree size (%d bytes) for file size %d exceeds bounded limit (%d bytes)",
			ErrNoSpace, totalMerkleBytes, dataSize, maxVerityMerkleBytes)
	}
	// Check free space on volume before materializing the Merkle tree.
	if fs.sb.TotalBytes > fs.sb.BytesUsed {
		if avail := fs.sb.TotalBytes - fs.sb.BytesUsed; totalMerkleBytes+uint64(fs.sb.NodeSize)*4 > avail {
			return [32]byte{}, nil, fmt.Errorf("%w: insufficient filesystem space for fs-verity Merkle tree (%d bytes needed)", ErrNoSpace, totalMerkleBytes)
		}
	}

	numDataBlocks := (dataSize + fsVerityBlockSize - 1) / fsVerityBlockSize
	// Collect existing non-hole extent intervals so sparse holes avoid disk I/O and buffer fills.
	type dataSpan struct{ start, end uint64 }
	var spans []dataSpan
	if rootBytenr, ok := fs.liveSubvolRootLocked(subvolID); ok {
		minK := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}
		maxK := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: math.MaxUint64}
		_ = fs.ScanRange(rootBytenr, minK, maxK, func(item LeafItem) error {
			fe, perr := ParseFileExtent(item.Key.Offset, item.Data)
			if perr != nil {
				return perr
			}
			switch fe.Type {
			case FileExtentInline:
				if fe.RamBytes > 0 {
					spans = append(spans, dataSpan{fe.FileOffset, fe.FileOffset + fe.RamBytes})
				}
			case FileExtentReg:
				if fe.DiskBytenr != 0 && fe.NumBytes > 0 {
					spans = append(spans, dataSpan{fe.FileOffset, fe.FileOffset + fe.NumBytes})
				}
			}
			return nil
		})
	}
	spanIdx := 0
	blockHasData := func(blkStart, blkEnd uint64) bool {
		for spanIdx < len(spans) && spans[spanIdx].end <= blkStart {
			spanIdx++
		}
		return spanIdx < len(spans) && spans[spanIdx].start < blkEnd
	}

	// Stream file data in bounded 64 KiB windows (16 x 4 KiB blocks) directly into bottom-most Merkle level.
	const windowBlocks = 16
	winBuf := make([]byte, windowBlocks*fsVerityBlockSize)
	batchPtrs := make([][]byte, 0, windowBlocks)
	batchIdxs := make([]uint64, 0, windowBlocks)
	batchDigests := make([][32]byte, windowBlocks)

	if numDataBlocks == 1 {
		clear(winBuf[:fsVerityBlockSize])
		if blockHasData(0, dataSize) {
			if _, rerr := fs.readInodeDataRaw(subvolID, ino, in, winBuf[:dataSize], 0); rerr != nil {
				return [32]byte{}, nil, rerr
			}
		}
		return fastSHA256(winBuf[:fsVerityBlockSize]), nil, nil
	}

	// Allocate single contiguous top-down Merkle buffer of exact size totalMerkleBytes (checked <= maxVerityMerkleBytes).
	merkleBytes = make([]byte, totalMerkleBytes)
	// Bottom-most hash level is levels[len(levels)-1].
	bottomLv := levels[len(levels)-1]
	bottomSlice := merkleBytes[bottomLv.byteOffset : bottomLv.byteOffset+bottomLv.blockCount*fsVerityBlockSize]

	for blk := uint64(0); blk < numDataBlocks; blk += windowBlocks {
		cnt := min(uint64(windowBlocks), numDataBlocks-blk)
		winStart := blk * fsVerityBlockSize
		winEnd := min(dataSize, (blk+cnt)*fsVerityBlockSize)

		// Fast path: entire 64 KiB window is inside a sparse hole.
		if !blockHasData(winStart, winEnd) {
			for j := uint64(0); j < cnt; j++ {
				bIdx := blk + j
				copy(bottomSlice[bIdx*fsVerityDigestSize:(bIdx+1)*fsVerityDigestSize], zeroVerityBlockDigest[:])
			}
			continue
		}

		readLen := winEnd - winStart
		clear(winBuf[:cnt*fsVerityBlockSize])
		if _, rerr := fs.readInodeDataRaw(subvolID, ino, in, winBuf[:readLen], winStart); rerr != nil {
			return [32]byte{}, nil, rerr
		}
		batchPtrs = batchPtrs[:0]
		batchIdxs = batchIdxs[:0]
		for j := uint64(0); j < cnt; j++ {
			bStart := (blk + j) * fsVerityBlockSize
			bEnd := min(dataSize, bStart+fsVerityBlockSize)
			if !blockHasData(bStart, bEnd) {
				bIdx := blk + j
				copy(bottomSlice[bIdx*fsVerityDigestSize:(bIdx+1)*fsVerityDigestSize], zeroVerityBlockDigest[:])
				continue
			}
			batchPtrs = append(batchPtrs, winBuf[j*fsVerityBlockSize:(j+1)*fsVerityBlockSize])
			batchIdxs = append(batchIdxs, blk+j)
		}
		if len(batchPtrs) > 0 {
			fastBatchSHA256(batchPtrs, batchDigests[:len(batchPtrs)])
			for k, bIdx := range batchIdxs {
				copy(bottomSlice[bIdx*fsVerityDigestSize:(bIdx+1)*fsVerityDigestSize], batchDigests[k][:])
			}
		}
	}

	// Build upper levels strictly in bounded batches directly into merkleBytes (top-down order).
	for lvIdx := len(levels) - 1; lvIdx > 0; lvIdx-- {
		childLv := levels[lvIdx]
		parentLv := levels[lvIdx-1]
		childSlice := merkleBytes[childLv.byteOffset : childLv.byteOffset+childLv.blockCount*fsVerityBlockSize]
		parentSlice := merkleBytes[parentLv.byteOffset : parentLv.byteOffset+parentLv.blockCount*fsVerityBlockSize]
		for blk := uint64(0); blk < childLv.blockCount; blk += windowBlocks {
			cnt := min(uint64(windowBlocks), childLv.blockCount-blk)
			batchPtrs = batchPtrs[:0]
			for j := uint64(0); j < cnt; j++ {
				off := (blk + j) * fsVerityBlockSize
				batchPtrs = append(batchPtrs, childSlice[off:off+fsVerityBlockSize])
			}
			fastBatchSHA256(batchPtrs, batchDigests[:cnt])
			for j := uint64(0); j < cnt; j++ {
				pIdx := blk + j
				copy(parentSlice[pIdx*fsVerityDigestSize:(pIdx+1)*fsVerityDigestSize], batchDigests[j][:])
			}
		}
	}

	rootHash = fastSHA256(merkleBytes[:fsVerityBlockSize])
	return rootHash, merkleBytes, nil
}

// EnableVerity builds the SHA-256 4 KiB Merkle tree and 256-byte fsverity_descriptor for regular file p,
// writes VERITY_DESC_ITEM (36) / VERITY_MERKLE_ITEM (37), sets InodeROVerity and CompatROVerity,
// and returns the standard "sha256:<64-hex>" file measurement.
func (fs *FS) EnableVerity(p string) (string, error) {
	// Phase 1: flush any pending dirty data and snapshot inode identity under commitMu -> mu.
	fs.commitMu.Lock()
	fs.mu.Lock()
	if fs.commitBroken {
		err := fs.commitBrokenErr
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		return "", err
	}
	if fs.wbErr != nil {
		err := fs.wbErr
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		return "", err
	}
	if fs.readOnly {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		return "", ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			fs.mu.Unlock()
			fs.commitMu.Unlock()
			return "", err
		}
	}
	res, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		return "", err
	}
	if !res.item.IsRegular() {
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		return "", fmt.Errorf("btrfs: verity only supported on regular files: %s", p)
	}
	if res.item.Flags&InodeROVerity != 0 {
		digest, merr := fs.measureVerityLocked(res.subvolID, res.ino, res.item)
		fs.mu.Unlock()
		fs.commitMu.Unlock()
		return digest, merr
	}
	snapSubvol, snapIno, snapSize, snapGen, snapSeq := res.subvolID, res.ino, res.item.Size, res.item.Generation, res.item.Sequence
	fs.mu.Unlock()
	fs.commitMu.Unlock()

	// Phase 2: stream-read and compute bounded Merkle tree under RLock (does not block concurrent readers).
	fs.mu.RLock()
	curIn, gerr := fs.getInode(snapSubvol, snapIno)
	if gerr != nil {
		fs.mu.RUnlock()
		return "", gerr
	}
	if curIn.Size != snapSize || curIn.Generation != snapGen || curIn.Sequence != snapSeq {
		fs.mu.RUnlock()
		return "", fmt.Errorf("btrfs: file %s changed concurrently during verity computation", p)
	}
	rootHash, merkleBytes, err := fs.buildFsVerityMerkleFromInodeRLocked(snapSubvol, snapIno, curIn)
	fs.mu.RUnlock()
	if err != nil {
		return "", err
	}

	descRaw := MarshalFsVerityDescriptor(snapSize, rootHash)
	fileDigest := fastSHA256(descRaw[:])

	// Phase 3: re-acquire commitMu -> mu, verify file is unchanged, and publish verity metadata atomically.
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.commitBroken {
		return "", fs.commitBrokenErr
	}
	if fs.wbErr != nil {
		return "", fs.wbErr
	}
	if fs.readOnly {
		return "", ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return "", err
		}
	}
	res2, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		return "", err
	}
	if res2.subvolID != snapSubvol || res2.ino != snapIno ||
		res2.item.Size != snapSize || res2.item.Generation != snapGen || res2.item.Sequence != snapSeq {
		return "", fmt.Errorf("btrfs: file %s modified concurrently before verity publish", p)
	}
	if res2.item.Flags&InodeROVerity != 0 {
		return fs.measureVerityLocked(res2.subvolID, res2.ino, res2.item)
	}

	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return "", err
	}
	fsTree, err := t.tree(snapSubvol)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}

	// Write VERITY_DESC_ITEM offset 0 (24B header: size=256, reserved[2]=0) and offset 1 (256B descriptor).
	var descHdr [verityDescItemSize]byte
	binary.LittleEndian.PutUint64(descHdr[0:8], fsVerityDescriptorSize)
	if err := fsTree.Put(DiskKey{ObjectID: snapIno, Type: VerityDescItemKey, Offset: 0}, descHdr[:]); err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}
	if err := fsTree.Put(DiskKey{ObjectID: snapIno, Type: VerityDescItemKey, Offset: 1}, descRaw[:]); err != nil {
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
		if err := fsTree.Put(DiskKey{ObjectID: snapIno, Type: VerityMerkleItemKey, Offset: off}, merkleBytes[off:end]); err != nil {
			fs.rollbackFailedCommitLocked()
			return "", err
		}
	}

	// Set InodeROVerity on inode and CompatROVerity on superblock.
	inode, err := t.getInodeTx(fsTree, snapIno)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}
	inode.Flags |= InodeROVerity
	inode.TransID = t.gen
	inode.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: snapIno, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(inode)); err != nil {
		fs.rollbackFailedCommitLocked()
		return "", err
	}
	t.usedVerity = true

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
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
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.readOnly {
		return 0, ErrReadOnlyFS
	}
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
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

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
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
