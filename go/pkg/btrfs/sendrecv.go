package btrfs

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"math"
	"path"
	"sort"
	"strings"
	"time"
)

// btrfs-stream protocol constants (verified against Linux 6.18 & btrfs-progs 6.6.3).
const (
	sendStreamMagic = "btrfs-stream\x00"
	sendHeaderSize  = 17 // 13B magic + 4B uint32 version
	sendCmdHdrSize  = 10 // 4B len + 2B cmd + 4B crc32c
)

// Command IDs (btrfs_send_cmd).
const (
	sendCmdUnspec       uint16 = 0
	sendCmdSubvol       uint16 = 1
	sendCmdSnapshot     uint16 = 2
	sendCmdMkfile       uint16 = 3
	sendCmdMkdir        uint16 = 4
	sendCmdMknod        uint16 = 5
	sendCmdMkfifo       uint16 = 6
	sendCmdMksock       uint16 = 7
	sendCmdSymlink      uint16 = 8
	sendCmdRename       uint16 = 9
	sendCmdLink         uint16 = 10
	sendCmdUnlink       uint16 = 11
	sendCmdRmdir        uint16 = 12
	sendCmdSetXattr     uint16 = 13
	sendCmdRemoveXattr  uint16 = 14
	sendCmdWrite        uint16 = 15
	sendCmdClone        uint16 = 16
	sendCmdTruncate     uint16 = 17
	sendCmdChmod        uint16 = 18
	sendCmdChown        uint16 = 19
	sendCmdUtimes       uint16 = 20
	sendCmdEnd          uint16 = 21
	sendCmdUpdateExtent uint16 = 22
	sendCmdFallocate    uint16 = 23
	sendCmdFileattr     uint16 = 24
	sendCmdEncodedWrite uint16 = 25
	sendCmdEnableVerity uint16 = 26
)

// TLV Attribute IDs (btrfs_send_attr).
const (
	sendAttrUUID             uint16 = 1
	sendAttrCTransID         uint16 = 2
	sendAttrIno              uint16 = 3
	sendAttrRdev             uint16 = 4
	sendAttrMode             uint16 = 5
	sendAttrUID              uint16 = 6
	sendAttrGID              uint16 = 7
	sendAttrSize             uint16 = 8
	sendAttrAtime            uint16 = 9
	sendAttrMtime            uint16 = 10
	sendAttrCtime            uint16 = 11
	sendAttrOtime            uint16 = 12
	sendAttrXattrName        uint16 = 13
	sendAttrXattrData        uint16 = 14
	sendAttrPath             uint16 = 15
	sendAttrPathTo           uint16 = 16
	sendAttrPathLink         uint16 = 17
	sendAttrFileOffset       uint16 = 18
	sendAttrData             uint16 = 19
	sendAttrCloneUUID        uint16 = 20
	sendAttrCloneCTransID    uint16 = 21
	sendAttrClonePath        uint16 = 22
	sendAttrCloneOffset      uint16 = 23
	sendAttrCloneLen         uint16 = 24
	sendAttrFallocateMode    uint16 = 25
	sendAttrFileattr         uint16 = 26
	sendAttrUnencodedFileLen uint16 = 27
	sendAttrUnencodedLen     uint16 = 28
	sendAttrUnencodedOffset  uint16 = 29
	sendAttrCompression      uint16 = 30
	sendAttrEncryption       uint16 = 31
)

// BTRFS_ENCODED_IO_COMPRESSION values in protocol v2 ENCODED_WRITE (note: ZSTD=2, LZO_4K=3!).
const (
	encodedCompNone  uint32 = 0
	encodedCompZlib  uint32 = 1
	encodedCompZstd  uint32 = 2
	encodedCompLZO4K uint32 = 3
	encodedCompLZO8K uint32 = 4
	encodedCompLZO16K uint32 = 5
	encodedCompLZO32K uint32 = 6
	encodedCompLZO64K uint32 = 7
)

func diskCompToEncodedIO(diskAlgo uint8, sectorSize uint32) uint32 {
	switch diskAlgo {
	case CompressZlib:
		return encodedCompZlib
	case CompressZstd:
		return encodedCompZstd
	case CompressLZO:
		switch sectorSize {
		case 8192:
			return encodedCompLZO8K
		case 16384:
			return encodedCompLZO16K
		case 32768:
			return encodedCompLZO32K
		case 65536:
			return encodedCompLZO64K
		default:
			return encodedCompLZO4K
		}
	default:
		return encodedCompNone
	}
}

func encodedIOToDiskComp(enc uint32) (uint8, int, error) {
	switch enc {
	case encodedCompNone:
		return CompressNone, 4096, nil
	case encodedCompZlib:
		return CompressZlib, 4096, nil
	case encodedCompZstd:
		return CompressZstd, 4096, nil
	case encodedCompLZO4K:
		return CompressLZO, 4096, nil
	case encodedCompLZO8K:
		return CompressLZO, 8192, nil
	case encodedCompLZO16K:
		return CompressLZO, 16384, nil
	case encodedCompLZO32K:
		return CompressLZO, 32768, nil
	case encodedCompLZO64K:
		return CompressLZO, 65536, nil
	default:
		return 0, 0, fmt.Errorf("btrfs: unsupported encoded_write compression %d", enc)
	}
}

// sendStreamCRC32C computes Linux btrfs-stream CRC32C: raw crc32c_le(seed=0, buf) with no final invert.
func sendStreamCRC32C(frameWithZeroCRC []byte) uint32 {
	// hash/crc32.Update(crc, tab, p) returns ^raw_crc32c(^crc, p); passing ^0 gives ^raw_crc32c(0, p).
	return ^crc32.Update(0xffffffff, crc32cTable, frameWithZeroCRC)
}

// SendOptions controls btrfs-stream generation.
type SendOptions struct {
	ParentPath string // optional parent subvolume path for incremental send (-p)
	Proto      uint32 // 1 or 2 (default 1; auto-upgraded to 2 when Compressed == true)
	Compressed bool   // emit protocol v2 ENCODED_WRITE for compressed extents
}

// ReceiveReport summarizes the subvolume created by Receive.
type ReceiveReport struct {
	SubvolID      uint64
	SubvolName    string
	SubvolPath    string
	Proto         uint32
	CommandsCount int
}

type sendWriter struct {
	w     io.Writer
	proto uint32
	buf   bytes.Buffer
}

func newSendWriter(w io.Writer, proto uint32) (*sendWriter, error) {
	if proto != 1 && proto != 2 {
		return nil, fmt.Errorf("btrfs: unsupported send protocol version %d (expected 1 or 2)", proto)
	}
	var hdr [sendHeaderSize]byte
	copy(hdr[:13], sendStreamMagic)
	binary.LittleEndian.PutUint32(hdr[13:17], proto)
	if _, err := w.Write(hdr[:]); err != nil {
		return nil, err
	}
	return &sendWriter{w: w, proto: proto}, nil
}

func (sw *sendWriter) beginCmd() {
	sw.buf.Reset()
	var zero [sendCmdHdrSize]byte
	sw.buf.Write(zero[:])
}

func (sw *sendWriter) putBytes(attr uint16, val []byte) {
	var th [4]byte
	binary.LittleEndian.PutUint16(th[0:2], attr)
	binary.LittleEndian.PutUint16(th[2:4], uint16(len(val)))
	sw.buf.Write(th[:])
	sw.buf.Write(val)
}

func (sw *sendWriter) putString(attr uint16, s string) {
	sw.putBytes(attr, []byte(s))
}

func (sw *sendWriter) putU64(attr uint16, v uint64) {
	var b [8]byte
	binary.LittleEndian.PutUint64(b[:], v)
	sw.putBytes(attr, b[:])
}

func (sw *sendWriter) putU32(attr uint16, v uint32) {
	var b [4]byte
	binary.LittleEndian.PutUint32(b[:], v)
	sw.putBytes(attr, b[:])
}

func (sw *sendWriter) putTimespec(attr uint16, ts Timespec) {
	var b [12]byte
	PutTimespec(b[:], ts)
	sw.putBytes(attr, b[:])
}

func (sw *sendWriter) putData(val []byte) {
	if sw.proto >= 2 {
		// Protocol v2 unbounded final DATA attribute: 2-byte type ONLY, no 2-byte length!
		var th [2]byte
		binary.LittleEndian.PutUint16(th[0:2], sendAttrData)
		sw.buf.Write(th[:])
		sw.buf.Write(val)
	} else {
		sw.putBytes(sendAttrData, val)
	}
}

func (sw *sendWriter) finishCmd(cmd uint16) error {
	raw := sw.buf.Bytes()
	payloadLen := uint32(len(raw) - sendCmdHdrSize)
	binary.LittleEndian.PutUint32(raw[0:4], payloadLen)
	binary.LittleEndian.PutUint16(raw[4:6], cmd)
	binary.LittleEndian.PutUint32(raw[6:10], 0)
	crc := sendStreamCRC32C(raw)
	binary.LittleEndian.PutUint32(raw[6:10], crc)
	_, err := sw.w.Write(raw)
	return err
}

type sendNodeSnap struct {
	relPath string
	ino     uint64
	item    InodeItem
	target  string // symlink target
	xattrs  map[string][]byte
	extents []FileExtent
}

// snapshotSubvolTree collects all entries of subvolID sorted in parent-before-child path order.
func (fs *FS) snapshotSubvolTreeLocked(subvolID uint64) (map[string]*sendNodeSnap, []string, error) {
	ri, ok := fs.subvols[subvolID]
	if !ok {
		return nil, nil, fmt.Errorf("%w: subvolume %d", ErrNotFound, subvolID)
	}
	rootBytenr := ri.Bytenr
	nodes := make(map[string]*sendNodeSnap)
	var order []string

	readXattrs := func(ino uint64) (map[string][]byte, error) {
		xm := make(map[string][]byte)
		minK := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: 0}
		maxK := DiskKey{ObjectID: ino, Type: XattrItemKey, Offset: math.MaxUint64}
		err := fs.ScanRange(rootBytenr, minK, maxK, func(item LeafItem) error {
			dis, err := ParseDirItems(item.Data)
			if err != nil {
				return err
			}
			for _, di := range dis {
				cp := make([]byte, len(di.Data))
				copy(cp, di.Data)
				xm[di.Name] = cp
			}
			return nil
		})
		return xm, err
	}

	readExtents := func(ino uint64) ([]FileExtent, error) {
		var exts []FileExtent
		minK := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: 0}
		maxK := DiskKey{ObjectID: ino, Type: ExtentDataKey, Offset: math.MaxUint64}
		err := fs.ScanRange(rootBytenr, minK, maxK, func(item LeafItem) error {
			fe, err := ParseFileExtent(item.Key.Offset, item.Data)
			if err != nil {
				return err
			}
			exts = append(exts, fe)
			return nil
		})
		return exts, err
	}

	var walk func(relPath string, ino uint64) error
	walk = func(relPath string, ino uint64) error {
		in, err := fs.getInode(subvolID, ino)
		if err != nil {
			return err
		}
		xm, err := readXattrs(ino)
		if err != nil {
			return err
		}
		sn := &sendNodeSnap{
			relPath: relPath,
			ino:     ino,
			item:    in,
			xattrs:  xm,
		}
		if in.IsRegular() {
			exts, err := readExtents(ino)
			if err != nil {
				return err
			}
			sn.extents = exts
		} else if in.IsSymlink() {
			if in.Size > 0 {
				buf := make([]byte, in.Size)
				n, err := fs.readInodeData(subvolID, ino, in, buf, 0)
				if err != nil && !errors.Is(err, io.EOF) {
					return err
				}
				sn.target = string(buf[:n])
			}
		}
		nodes[relPath] = sn
		order = append(order, relPath)

		if !in.IsDir() {
			return nil
		}
		entries, err := fs.readDirByIno(subvolID, ino)
		if err != nil {
			return err
		}
		sort.Slice(entries, func(i, j int) bool { return entries[i].Name < entries[j].Name })
		for _, e := range entries {
			// Skip nested subvolumes / empty placeholders (matching Linux btrfs send behavior).
			if e.IsSubvol || e.SubvolID != subvolID || e.Ino == emptySubvolDirObjectID {
				continue
			}
			childRel := e.Name
			if relPath != "" {
				childRel = relPath + "/" + e.Name
			}
			if err := walk(childRel, e.Ino); err != nil {
				return err
			}
		}
		return nil
	}

	if err := walk("", ri.RootDirID); err != nil {
		return nil, nil, err
	}
	return nodes, order, nil
}

func (fs *FS) resolveSubvolRootPathLocked(p string) (uint64, RootItem, string, error) {
	res, err := fs.resolvePath(fs.defaultSubvol, p)
	if err != nil {
		// Fall back to resolving from top-level root (5) if defaultSubvol != 5.
		if fs.defaultSubvol != FSTreeObjectID {
			res, err = fs.resolvePath(FSTreeObjectID, p)
		}
		if err != nil {
			return 0, RootItem{}, "", err
		}
	}
	ri, ok := fs.subvols[res.subvolID]
	if !ok || res.ino != ri.RootDirID {
		return 0, RootItem{}, "", fmt.Errorf("btrfs: %q is not a subvolume root", p)
	}
	name := res.name
	if name == "/" || name == "" {
		name = fmt.Sprintf("subvol_%d", res.subvolID)
	}
	return res.subvolID, ri, name, nil
}

// Send serializes subvolPath into a standard Linux btrfs-stream (v1 or v2, full or incremental -p).
func (fs *FS) Send(subvolPath string, w io.Writer, opts SendOptions) error {
	if !fs.readOnly {
		if err := fs.Sync(); err != nil {
			return err
		}
	}
	fs.mu.RLock()
	defer fs.mu.RUnlock()

	proto := opts.Proto
	if proto == 0 {
		if opts.Compressed {
			proto = 2
		} else {
			proto = 1
		}
	}
	if opts.Compressed && proto < 2 {
		proto = 2
	}

	svID, svRI, svName, err := fs.resolveSubvolRootPathLocked(subvolPath)
	if err != nil {
		return err
	}
	svUUID := svRI.UUID
	var zeroUUID [16]byte
	if svUUID == zeroUUID {
		svUUID = fs.sb.FSID
	}
	svCTransID := svRI.CTransID
	if svCTransID == 0 {
		svCTransID = svRI.Generation
	}

	var hasParent bool
	var parentID uint64
	var parentRI RootItem
	var parentNodes map[string]*sendNodeSnap
	var parentOrder []string
	var parentUUID [16]byte
	var parentCTransID uint64

	if opts.ParentPath != "" {
		hasParent = true
		parentID, parentRI, _, err = fs.resolveSubvolRootPathLocked(opts.ParentPath)
		if err != nil {
			return fmt.Errorf("btrfs: send parent %q: %w", opts.ParentPath, err)
		}
		parentNodes, parentOrder, err = fs.snapshotSubvolTreeLocked(parentID)
		if err != nil {
			return err
		}
		if parentRI.ReceivedUUID != zeroUUID {
			parentUUID = parentRI.ReceivedUUID
			parentCTransID = parentRI.STransID
		} else {
			parentUUID = parentRI.UUID
			parentCTransID = parentRI.CTransID
			if parentCTransID == 0 {
				parentCTransID = parentRI.Generation
			}
		}
	}

	targetNodes, targetOrder, err := fs.snapshotSubvolTreeLocked(svID)
	if err != nil {
		return err
	}

	sw, err := newSendWriter(w, proto)
	if err != nil {
		return err
	}

	// 1. Emit SUBVOL or SNAPSHOT header command.
	sw.beginCmd()
	sw.putString(sendAttrPath, svName)
	sw.putBytes(sendAttrUUID, svUUID[:])
	sw.putU64(sendAttrCTransID, svCTransID)
	if hasParent {
		sw.putBytes(sendAttrCloneUUID, parentUUID[:])
		sw.putU64(sendAttrCloneCTransID, parentCTransID)
		if err := sw.finishCmd(sendCmdSnapshot); err != nil {
			return err
		}
	} else {
		if err := sw.finishCmd(sendCmdSubvol); err != nil {
			return err
		}
	}

	emitChown := func(rel string, in InodeItem) error {
		sw.beginCmd()
		sw.putString(sendAttrPath, rel)
		sw.putU64(sendAttrUID, uint64(in.UID))
		sw.putU64(sendAttrGID, uint64(in.GID))
		return sw.finishCmd(sendCmdChown)
	}
	emitChmod := func(rel string, in InodeItem) error {
		sw.beginCmd()
		sw.putString(sendAttrPath, rel)
		sw.putU64(sendAttrMode, uint64(in.Mode&0o7777))
		return sw.finishCmd(sendCmdChmod)
	}
	emitUtimes := func(rel string, in InodeItem) error {
		sw.beginCmd()
		sw.putString(sendAttrPath, rel)
		sw.putTimespec(sendAttrAtime, in.ATime)
		sw.putTimespec(sendAttrMtime, in.MTime)
		sw.putTimespec(sendAttrCtime, in.CTime)
		if proto >= 2 {
			sw.putTimespec(sendAttrOtime, in.OTime)
		}
		return sw.finishCmd(sendCmdUtimes)
	}
	emitXattrDiff := func(rel string, oldX, newX map[string][]byte) error {
		if oldX != nil {
			var remKeys []string
			for k := range oldX {
				if _, keep := newX[k]; !keep {
					remKeys = append(remKeys, k)
				}
			}
			sort.Strings(remKeys)
			for _, k := range remKeys {
				sw.beginCmd()
				sw.putString(sendAttrPath, rel)
				sw.putString(sendAttrXattrName, k)
				if err := sw.finishCmd(sendCmdRemoveXattr); err != nil {
					return err
				}
			}
		}
		var setKeys []string
		for k, v := range newX {
			if oldX == nil || !bytes.Equal(oldX[k], v) {
				setKeys = append(setKeys, k)
			}
		}
		sort.Strings(setKeys)
		for _, k := range setKeys {
			sw.beginCmd()
			sw.putString(sendAttrPath, rel)
			sw.putString(sendAttrXattrName, k)
			sw.putBytes(sendAttrXattrData, newX[k])
			if err := sw.finishCmd(sendCmdSetXattr); err != nil {
				return err
			}
		}
		return nil
	}

	// Track emitted physical extents for intra-stream & parent CLONE optimization.
	type extentSrc struct {
		cloneUUID     [16]byte
		cloneCTransID uint64
		relPath       string
		fileOffset    uint64
		numBytes      uint64
		extOffset     uint64
	}
	knownExtents := make(map[uint64]extentSrc)
	if hasParent {
		for _, rel := range parentOrder {
			if rel == "" {
				continue
			}
			pn := parentNodes[rel]
			if !pn.item.IsRegular() {
				continue
			}
			for _, fe := range pn.extents {
				if fe.Type == FileExtentReg && fe.DiskBytenr != 0 && fe.Offset == 0 {
					if _, exists := knownExtents[fe.DiskBytenr]; !exists {
						knownExtents[fe.DiskBytenr] = extentSrc{
							cloneUUID:     parentUUID,
							cloneCTransID: parentCTransID,
							relPath:       rel,
							fileOffset:    fe.FileOffset,
							numBytes:      fe.NumBytes,
							extOffset:     fe.Offset,
						}
					}
				}
			}
		}
	}

	sectorSize := uint64(fs.sb.SectorSize)
	const maxWriteChunk = 48 * 1024

	emitFileContents := func(sn *sendNodeSnap) error {
		var writtenEnd uint64
		verifyCsum := (sn.item.Flags & InodeNoDataSum) == 0

		for _, fe := range sn.extents {
			if fe.FileOffset >= sn.item.Size {
				continue
			}
			validLen := fe.NumBytes
			if fe.FileOffset+validLen > sn.item.Size {
				validLen = sn.item.Size - fe.FileOffset
			}
			if validLen == 0 {
				continue
			}

			switch fe.Type {
			case FileExtentPrealloc:
				continue
			case FileExtentInline:
				var plain []byte
				if fe.Compression != CompressNone {
					var err error
					plain, err = DecompressExtent(fe.Compression, fe.InlineData, int(fe.RamBytes), int(sectorSize))
					if err != nil {
						return err
					}
				} else {
					plain = fe.InlineData
				}
				if uint64(len(plain)) > validLen {
					plain = plain[:validLen]
				}
				for off := uint64(0); off < uint64(len(plain)); off += maxWriteChunk {
					end := min(off+maxWriteChunk, uint64(len(plain)))
					chunk := plain[off:end]
					if IsAllZero(chunk) {
						continue
					}
					sw.beginCmd()
					sw.putString(sendAttrPath, sn.relPath)
					sw.putU64(sendAttrFileOffset, fe.FileOffset+off)
					sw.putData(chunk)
					if err := sw.finishCmd(sendCmdWrite); err != nil {
						return err
					}
					if fe.FileOffset+end > writtenEnd {
						writtenEnd = fe.FileOffset + end
					}
				}

			case FileExtentReg:
				if fe.DiskBytenr == 0 {
					continue
				}
				// Check if an identical physical extent is already available for zero-copy CLONE.
				if src, ok := knownExtents[fe.DiskBytenr]; ok &&
					fe.Offset == src.extOffset &&
					fe.NumBytes == src.numBytes &&
					fe.FileOffset%sectorSize == 0 &&
					src.fileOffset%sectorSize == 0 &&
					(validLen%sectorSize == 0 || fe.FileOffset+validLen == sn.item.Size) {
					cloneLen := validLen
					if cloneLen%sectorSize != 0 {
						cloneLen = alignUp(cloneLen, sectorSize)
					}
					if cloneLen <= src.numBytes {
						sw.beginCmd()
						sw.putU64(sendAttrFileOffset, fe.FileOffset)
						sw.putU64(sendAttrCloneLen, cloneLen)
						sw.putString(sendAttrPath, sn.relPath)
						sw.putBytes(sendAttrCloneUUID, src.cloneUUID[:])
						sw.putU64(sendAttrCloneCTransID, src.cloneCTransID)
						sw.putString(sendAttrClonePath, src.relPath)
						sw.putU64(sendAttrCloneOffset, src.fileOffset)
						if err := sw.finishCmd(sendCmdClone); err != nil {
							return err
						}
						if fe.FileOffset+validLen > writtenEnd {
							writtenEnd = fe.FileOffset + validLen
						}
						continue
					}
				}

				// Protocol v2 compressed direct pass-through via ENCODED_WRITE!
				if proto >= 2 && opts.Compressed && fe.Compression != CompressNone && fe.FileOffset%sectorSize == 0 {
					compRaw := make([]byte, fe.DiskNumBytes)
					if err := fs.readExtentVerified(fe.DiskBytenr, compRaw, verifyCsum); err != nil {
						return err
					}
					sw.beginCmd()
					sw.putString(sendAttrPath, sn.relPath)
					sw.putU64(sendAttrFileOffset, fe.FileOffset)
					sw.putU64(sendAttrUnencodedFileLen, validLen)
					sw.putU64(sendAttrUnencodedLen, fe.RamBytes)
					sw.putU64(sendAttrUnencodedOffset, fe.Offset)
					sw.putU32(sendAttrCompression, diskCompToEncodedIO(fe.Compression, fs.sb.SectorSize))
					sw.putU32(sendAttrEncryption, 0)
					sw.putData(compRaw)
					if err := sw.finishCmd(sendCmdEncodedWrite); err != nil {
						return err
					}
					if fe.FileOffset+validLen > writtenEnd {
						writtenEnd = fe.FileOffset + validLen
					}
					if fe.Offset == 0 {
						if _, exists := knownExtents[fe.DiskBytenr]; !exists {
							knownExtents[fe.DiskBytenr] = extentSrc{
								cloneUUID:     svUUID,
								cloneCTransID: svCTransID,
								relPath:       sn.relPath,
								fileOffset:    fe.FileOffset,
								numBytes:      fe.NumBytes,
								extOffset:     0,
							}
						}
					}
					continue
				}

				// Standard uncompressed WRITE in <= 48 KiB chunks (skipping all-zero holes with AVX2 IsAllZero!).
				buf := make([]byte, validLen)
				n, err := fs.readInodeData(svID, sn.ino, sn.item, buf, fe.FileOffset)
				if err != nil && !errors.Is(err, io.EOF) {
					return err
				}
				buf = buf[:n]
				for off := uint64(0); off < uint64(len(buf)); off += maxWriteChunk {
					end := min(off+maxWriteChunk, uint64(len(buf)))
					chunk := buf[off:end]
					if IsAllZero(chunk) {
						continue
					}
					sw.beginCmd()
					sw.putString(sendAttrPath, sn.relPath)
					sw.putU64(sendAttrFileOffset, fe.FileOffset+off)
					sw.putData(chunk)
					if err := sw.finishCmd(sendCmdWrite); err != nil {
						return err
					}
					if fe.FileOffset+end > writtenEnd {
						writtenEnd = fe.FileOffset + end
					}
				}
				if fe.Offset == 0 {
					if _, exists := knownExtents[fe.DiskBytenr]; !exists {
						knownExtents[fe.DiskBytenr] = extentSrc{
							cloneUUID:     svUUID,
							cloneCTransID: svCTransID,
							relPath:       sn.relPath,
							fileOffset:    fe.FileOffset,
							numBytes:      fe.NumBytes,
							extOffset:     0,
						}
					}
				}
			}
		}

		// Always emit TRUNCATE when file size differs from last written byte (preserves sparse tails & exact sizes).
		if writtenEnd != sn.item.Size {
			sw.beginCmd()
			sw.putString(sendAttrPath, sn.relPath)
			sw.putU64(sendAttrSize, sn.item.Size)
			if err := sw.finishCmd(sendCmdTruncate); err != nil {
				return err
			}
		}
		return nil
	}

	// 2. For incremental send, delete removed entries (files/symlinks first, then directories deepest-first).
	if hasParent {
		var delFiles []string
		var delDirs []string
		for _, rel := range parentOrder {
			if rel == "" {
				continue
			}
			pn := parentNodes[rel]
			tn, exists := targetNodes[rel]
			if !exists || (pn.item.Mode&ModeTypeMask) != (tn.item.Mode&ModeTypeMask) {
				if pn.item.IsDir() {
					delDirs = append(delDirs, rel)
				} else {
					delFiles = append(delFiles, rel)
				}
			}
		}
		// Remove non-directories first, then directories deepest-first.
		for _, rel := range delFiles {
			sw.beginCmd()
			sw.putString(sendAttrPath, rel)
			if err := sw.finishCmd(sendCmdUnlink); err != nil {
				return err
			}
		}
		sort.Slice(delDirs, func(i, j int) bool {
			di := strings.Count(delDirs[i], "/")
			dj := strings.Count(delDirs[j], "/")
			if di != dj {
				return di > dj
			}
			return delDirs[i] > delDirs[j]
		})
		for _, rel := range delDirs {
			sw.beginCmd()
			sw.putString(sendAttrPath, rel)
			if err := sw.finishCmd(sendCmdRmdir); err != nil {
				return err
			}
		}
	}

	// 3. Emit created/updated directories, files, hard links, and symlinks in parent-before-child order.
	emittedIno := make(map[uint64]string)
	var dirsForUtimes []*sendNodeSnap

	extentsIdentical := func(a, b *sendNodeSnap) bool {
		if a.item.Size != b.item.Size || len(a.extents) != len(b.extents) {
			return false
		}
		for i := range a.extents {
			ea, eb := a.extents[i], b.extents[i]
			if ea.FileOffset != eb.FileOffset || ea.Type != eb.Type || ea.Compression != eb.Compression ||
				ea.RamBytes != eb.RamBytes || ea.DiskBytenr != eb.DiskBytenr ||
				ea.DiskNumBytes != eb.DiskNumBytes || ea.Offset != eb.Offset || ea.NumBytes != eb.NumBytes ||
				!bytes.Equal(ea.InlineData, eb.InlineData) {
				return false
			}
		}
		return true
	}

	for _, rel := range targetOrder {
		sn := targetNodes[rel]
		if rel == "" {
			dirsForUtimes = append(dirsForUtimes, sn)
			continue
		}

		var prev *sendNodeSnap
		if hasParent {
			if pn, ok := parentNodes[rel]; ok && (pn.item.Mode&ModeTypeMask) == (sn.item.Mode&ModeTypeMask) {
				prev = pn
			}
		}

		if sn.item.IsDir() {
			if prev == nil {
				sw.beginCmd()
				sw.putString(sendAttrPath, rel)
				sw.putU64(sendAttrIno, sn.ino)
				if err := sw.finishCmd(sendCmdMkdir); err != nil {
					return err
				}
			}
			if err := emitXattrDiff(rel, func() map[string][]byte {
				if prev != nil {
					return prev.xattrs
				}
				return nil
			}(), sn.xattrs); err != nil {
				return err
			}
			if prev == nil || prev.item.UID != sn.item.UID || prev.item.GID != sn.item.GID {
				if err := emitChown(rel, sn.item); err != nil {
					return err
				}
			}
			if prev == nil || (prev.item.Mode&0o7777) != (sn.item.Mode&0o7777) {
				if err := emitChmod(rel, sn.item); err != nil {
					return err
				}
			}
			dirsForUtimes = append(dirsForUtimes, sn)
			continue
		}

		if sn.item.IsSymlink() {
			if prev != nil && prev.target == sn.target {
				continue
			}
			if prev != nil {
				sw.beginCmd()
				sw.putString(sendAttrPath, rel)
				if err := sw.finishCmd(sendCmdUnlink); err != nil {
					return err
				}
			}
			sw.beginCmd()
			sw.putString(sendAttrPath, rel)
			sw.putU64(sendAttrIno, sn.ino)
			sw.putString(sendAttrPathLink, sn.target)
			if err := sw.finishCmd(sendCmdSymlink); err != nil {
				return err
			}
			if err := emitChown(rel, sn.item); err != nil {
				return err
			}
			if err := emitUtimes(rel, sn.item); err != nil {
				return err
			}
			continue
		}

		if sn.item.IsRegular() {
			// Handle hard links to an already-emitted inode in this stream!
			if firstPath, seen := emittedIno[sn.ino]; seen {
				if prev == nil || prev.ino != sn.ino {
					if prev != nil {
						sw.beginCmd()
						sw.putString(sendAttrPath, rel)
						if err := sw.finishCmd(sendCmdUnlink); err != nil {
							return err
						}
					}
					sw.beginCmd()
					sw.putString(sendAttrPath, rel)
					sw.putString(sendAttrPathLink, firstPath)
					if err := sw.finishCmd(sendCmdLink); err != nil {
						return err
					}
				}
				continue
			}
			emittedIno[sn.ino] = rel

			needContent := prev == nil || !extentsIdentical(prev, sn)
			if prev == nil {
				sw.beginCmd()
				sw.putString(sendAttrPath, rel)
				sw.putU64(sendAttrIno, sn.ino)
				if err := sw.finishCmd(sendCmdMkfile); err != nil {
					return err
				}
			} else if needContent {
				sw.beginCmd()
				sw.putString(sendAttrPath, rel)
				sw.putU64(sendAttrSize, 0)
				if err := sw.finishCmd(sendCmdTruncate); err != nil {
					return err
				}
			}
			if needContent {
				if err := emitFileContents(sn); err != nil {
					return err
				}
			}
			if err := emitXattrDiff(rel, func() map[string][]byte {
				if prev != nil {
					return prev.xattrs
				}
				return nil
			}(), sn.xattrs); err != nil {
				return err
			}
			if prev == nil || prev.item.UID != sn.item.UID || prev.item.GID != sn.item.GID {
				if err := emitChown(rel, sn.item); err != nil {
					return err
				}
			}
			if prev == nil || (prev.item.Mode&0o7777) != (sn.item.Mode&0o7777) {
				if err := emitChmod(rel, sn.item); err != nil {
					return err
				}
			}
			if needContent || prev == nil || prev.item.MTime != sn.item.MTime {
				if err := emitUtimes(rel, sn.item); err != nil {
					return err
				}
			}
		}
	}

	// 4. Emit directory UTIMES deepest-first + root metadata, then END.
	rootNode := targetNodes[""]
	if rootNode != nil {
		if err := emitChown("", rootNode.item); err != nil {
			return err
		}
		if err := emitChmod("", rootNode.item); err != nil {
			return err
		}
	}
	for i := len(dirsForUtimes) - 1; i >= 0; i-- {
		if err := emitUtimes(dirsForUtimes[i].relPath, dirsForUtimes[i].item); err != nil {
			return err
		}
	}

	sw.beginCmd()
	return sw.finishCmd(sendCmdEnd)
}

// --- Receive implementation (supports Linux btrfs-stream v1 & v2, full + incremental + ENCODED_WRITE + CLONE) ---

type parsedSendCmd struct {
	cmd   uint16
	attrs map[uint16][]byte
}

func (c parsedSendCmd) str(attr uint16) string {
	return string(c.attrs[attr])
}

func (c parsedSendCmd) u64(attr uint16) uint64 {
	b := c.attrs[attr]
	if len(b) < 8 {
		return 0
	}
	return binary.LittleEndian.Uint64(b[:8])
}

func (c parsedSendCmd) u32(attr uint16) uint32 {
	b := c.attrs[attr]
	if len(b) < 4 {
		return 0
	}
	return binary.LittleEndian.Uint32(b[:4])
}

func readSendCmd(r io.Reader, proto uint32) (parsedSendCmd, error) {
	var hdr [sendCmdHdrSize]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return parsedSendCmd{}, err
	}
	payloadLen := binary.LittleEndian.Uint32(hdr[0:4])
	cmdType := binary.LittleEndian.Uint16(hdr[4:6])
	storedCRC := binary.LittleEndian.Uint32(hdr[6:10])
	if payloadLen > 64*1024*1024 {
		return parsedSendCmd{}, fmt.Errorf("btrfs: send command %d payload too large (%d)", cmdType, payloadLen)
	}

	frame := make([]byte, sendCmdHdrSize+payloadLen)
	copy(frame[:sendCmdHdrSize], hdr[:])
	if payloadLen > 0 {
		if _, err := io.ReadFull(r, frame[sendCmdHdrSize:]); err != nil {
			return parsedSendCmd{}, fmt.Errorf("btrfs: truncated send cmd %d payload: %w", cmdType, err)
		}
	}
	binary.LittleEndian.PutUint32(frame[6:10], 0)
	if calcCRC := sendStreamCRC32C(frame); calcCRC != storedCRC {
		return parsedSendCmd{}, fmt.Errorf("btrfs: send cmd %d CRC32C mismatch: got 0x%08x want 0x%08x", cmdType, calcCRC, storedCRC)
	}

	payload := frame[sendCmdHdrSize:]
	attrs := make(map[uint16][]byte, 8)
	pos := 0
	for pos < len(payload) {
		if pos+2 > len(payload) {
			return parsedSendCmd{}, fmt.Errorf("btrfs: truncated TLV type in cmd %d", cmdType)
		}
		t := binary.LittleEndian.Uint16(payload[pos : pos+2])
		if proto >= 2 && t == sendAttrData {
			attrs[t] = payload[pos+2:]
			break
		}
		if pos+4 > len(payload) {
			return parsedSendCmd{}, fmt.Errorf("btrfs: truncated TLV length for attr %d in cmd %d", t, cmdType)
		}
		l := int(binary.LittleEndian.Uint16(payload[pos+2 : pos+4]))
		pos += 4
		if pos+l > len(payload) {
			return parsedSendCmd{}, fmt.Errorf("btrfs: truncated TLV value for attr %d (need %d, have %d)", t, l, len(payload)-pos)
		}
		attrs[t] = payload[pos : pos+l]
		pos += l
	}
	return parsedSendCmd{cmd: cmdType, attrs: attrs}, nil
}

// Receive applies a Linux btrfs-stream (v1 or v2, full or incremental) into targetDirPath.
func (fs *FS) Receive(targetDirPath string, r io.Reader) (ReceiveReport, error) {
	if fs.readOnly {
		return ReceiveReport{}, ErrReadOnlyFS
	}
	var hdr [sendHeaderSize]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return ReceiveReport{}, fmt.Errorf("btrfs: read send stream header: %w", err)
	}
	if string(hdr[:13]) != sendStreamMagic {
		return ReceiveReport{}, fmt.Errorf("btrfs: invalid send stream magic %q", string(hdr[:13]))
	}
	proto := binary.LittleEndian.Uint32(hdr[13:17])
	if proto != 1 && proto != 2 {
		return ReceiveReport{}, fmt.Errorf("btrfs: unsupported send stream protocol version %d", proto)
	}

	first, err := readSendCmd(r, proto)
	if err != nil {
		return ReceiveReport{}, err
	}
	if first.cmd != sendCmdSubvol && first.cmd != sendCmdSnapshot {
		return ReceiveReport{}, fmt.Errorf("btrfs: expected SUBVOL(1) or SNAPSHOT(2) first command, got %d", first.cmd)
	}

	subvolName := first.str(sendAttrPath)
	if subvolName == "" || strings.ContainsAny(subvolName, "/\\") {
		return ReceiveReport{}, fmt.Errorf("btrfs: invalid subvolume name %q in stream", subvolName)
	}
	var recvUUID [16]byte
	copy(recvUUID[:], first.attrs[sendAttrUUID])
	sentCTransID := first.u64(sendAttrCTransID)

	dstSubvolPath := "/" + subvolName
	cleanTarget := strings.Trim(strings.ReplaceAll(targetDirPath, "\\", "/"), "/")
	if cleanTarget != "" {
		dstSubvolPath = "/" + cleanTarget + "/" + subvolName
	}

	// Pre-check that the final destination name does not already exist before staging.
	if _, serr := fs.Stat(dstSubvolPath); serr == nil {
		return ReceiveReport{}, fmt.Errorf("btrfs: receive target %q: %w", dstSubvolPath, ErrExist)
	}

	// Stage into an isolated temporary subvolume name so any stream error, truncation,
	// or unsupported command cleans up cleanly without leaving a half-received named subvolume.
	tmpUUID, err := NewRandomUUID()
	if err != nil {
		return ReceiveReport{}, err
	}
	stagingName := fmt.Sprintf(".btrfs-recv-tmp-%x", tmpUUID[:6])
	stagingPath := "/" + stagingName
	if cleanTarget != "" {
		stagingPath = "/" + cleanTarget + "/" + stagingName
	}

	var recvSubvolID uint64
	if first.cmd == sendCmdSubvol {
		recvSubvolID, err = fs.SubvolCreate(stagingPath)
		if err != nil {
			return ReceiveReport{}, fmt.Errorf("btrfs: receive SubvolCreate %q: %w", stagingPath, err)
		}
	} else {
		var cloneUUID [16]byte
		copy(cloneUUID[:], first.attrs[sendAttrCloneUUID])
		cloneCTransID := first.u64(sendAttrCloneCTransID)
		parentPath, err := fs.findSubvolPathByUUID(cloneUUID, cloneCTransID)
		if err != nil {
			return ReceiveReport{}, fmt.Errorf("btrfs: receive SNAPSHOT parent lookup (uuid=%s ctransid=%d): %w",
				FormatUUID(cloneUUID), cloneCTransID, err)
		}
		// Create writable snapshot while receiving incremental stream; mark RO and publish at END.
		recvSubvolID, err = fs.SubvolSnapshot(parentPath, stagingPath, false)
		if err != nil {
			return ReceiveReport{}, fmt.Errorf("btrfs: receive SubvolSnapshot %q -> %q: %w", parentPath, stagingPath, err)
		}
	}

	published := false
	defer func() {
		if !published {
			_ = fs.SubvolSetRO(stagingPath, false)
			_ = fs.SubvolDelete(stagingPath)
		}
	}()

	relToPath := func(rel string) string {
		rel = strings.TrimPrefix(strings.ReplaceAll(rel, "\\", "/"), "/")
		if rel == "" {
			return "/"
		}
		return "/" + rel
	}

	cmdCount := 1
	for {
		c, err := readSendCmd(r, proto)
		if err != nil {
			return ReceiveReport{}, err
		}
		cmdCount++
		if c.cmd == sendCmdEnd {
			break
		}

		p := relToPath(c.str(sendAttrPath))
		switch c.cmd {
		case sendCmdMkfile:
			if err := fs.CreateFileInSubvol(recvSubvolID, p, 0o644); err != nil && !errors.Is(err, ErrExist) {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive MKFILE %q: %w", p, err)
			}
		case sendCmdMkfifo:
			if _, err := fs.CreateSpecialInSubvol(recvSubvolID, p, ModeFifo|0o644, 0); err != nil && !errors.Is(err, ErrExist) {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive MKFIFO %q: %w", p, err)
			}
		case sendCmdMksock:
			if _, err := fs.CreateSpecialInSubvol(recvSubvolID, p, ModeSock|0o644, 0); err != nil && !errors.Is(err, ErrExist) {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive MKSOCK %q: %w", p, err)
			}
		case sendCmdMknod:
			mode := uint32(c.u64(sendAttrMode))
			rdev := c.u64(sendAttrRdev)
			if mode&ModeTypeMask == 0 {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive MKNOD %q: missing file type bits in mode 0%o", p, mode)
			}
			if _, err := fs.CreateSpecialInSubvol(recvSubvolID, p, mode, rdev); err != nil && !errors.Is(err, ErrExist) {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive MKNOD %q: %w", p, err)
			}
		case sendCmdMkdir:
			if err := fs.MkdirInSubvol(recvSubvolID, p, 0o755); err != nil && !errors.Is(err, ErrExist) {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive MKDIR %q: %w", p, err)
			}
		case sendCmdSymlink:
			target := c.str(sendAttrPathLink)
			if err := fs.SymlinkInSubvol(recvSubvolID, target, p); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive SYMLINK %q -> %q: %w", p, target, err)
			}
		case sendCmdRename:
			dst := relToPath(c.str(sendAttrPathTo))
			if err := fs.RenameInSubvol(recvSubvolID, p, dst); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive RENAME %q -> %q: %w", p, dst, err)
			}
		case sendCmdLink:
			existing := relToPath(c.str(sendAttrPathLink))
			if err := fs.linkInSubvol(recvSubvolID, existing, p); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive LINK %q -> %q: %w", p, existing, err)
			}
		case sendCmdUnlink, sendCmdRmdir:
			if err := fs.RemoveInSubvol(recvSubvolID, p); err != nil && !errors.Is(err, ErrNotFound) {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive UNLINK/RMDIR %q: %w", p, err)
			}
		case sendCmdSetXattr:
			name := c.str(sendAttrXattrName)
			val := c.attrs[sendAttrXattrData]
			if err := fs.setXattrInSubvol(recvSubvolID, p, name, val); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive SET_XATTR %q (%s): %w", p, name, err)
			}
		case sendCmdRemoveXattr:
			name := c.str(sendAttrXattrName)
			if err := fs.removeXattrInSubvol(recvSubvolID, p, name); err != nil && !errors.Is(err, ErrNotFound) {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive REMOVE_XATTR %q (%s): %w", p, name, err)
			}
		case sendCmdWrite:
			off := c.u64(sendAttrFileOffset)
			data := c.attrs[sendAttrData]
			if len(data) > 0 {
				if _, err := fs.WriteAtInSubvol(recvSubvolID, p, data, int64(off)); err != nil {
					return ReceiveReport{}, fmt.Errorf("btrfs: receive WRITE %q@%d: %w", p, off, err)
				}
			}
		case sendCmdEncodedWrite:
			if err := fs.applyEncodedWrite(recvSubvolID, p, c); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive ENCODED_WRITE %q: %w", p, err)
			}
		case sendCmdClone:
			if err := fs.applySendClone(recvSubvolID, recvUUID, p, c); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive CLONE %q: %w", p, err)
			}
		case sendCmdTruncate:
			sz := c.u64(sendAttrSize)
			if err := fs.TruncateInSubvol(recvSubvolID, p, sz); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive TRUNCATE %q (%d): %w", p, sz, err)
			}
		case sendCmdChmod:
			mode := uint32(c.u64(sendAttrMode))
			if err := fs.chmodInSubvol(recvSubvolID, p, mode); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive CHMOD %q: %w", p, err)
			}
		case sendCmdChown:
			uid := uint32(c.u64(sendAttrUID))
			gid := uint32(c.u64(sendAttrGID))
			if err := fs.chownInSubvol(recvSubvolID, p, uid, gid); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive CHOWN %q: %w", p, err)
			}
		case sendCmdUtimes:
			if err := fs.utimesInSubvol(recvSubvolID, p, c); err != nil {
				return ReceiveReport{}, fmt.Errorf("btrfs: receive UTIMES %q: %w", p, err)
			}
		case sendCmdFallocate:
			fmode := c.u32(sendAttrFallocateMode)
			off := c.u64(sendAttrFileOffset)
			sz := c.u64(sendAttrSize)
			if fmode != 0 {
				return ReceiveReport{}, fmt.Errorf("%w: receive FALLOCATE %q mode 0x%x", ErrUnsupported, p, fmode)
			}
			if fi, err := fs.StatInSubvol(recvSubvolID, p); err == nil && off+sz > fi.Size {
				if err := fs.TruncateInSubvol(recvSubvolID, p, off+sz); err != nil {
					return ReceiveReport{}, err
				}
			}
		case sendCmdFileattr:
			fattr := c.u32(sendAttrFileattr)
			// FS_NOCOW_FL (0x00800000) -> InodeNoDataCow|InodeNoDataSum; FS_NOCOMP_FL (0x00000400) -> InodeNoCompress.
			const (
				fsNoCompFL uint32 = 0x00000400
				fsNoCowFL  uint32 = 0x00800000
			)
			if unsupported := fattr &^ (fsNoCompFL | fsNoCowFL); unsupported != 0 {
				return ReceiveReport{}, fmt.Errorf("%w: receive FILEATTR %q unsupported flags 0x%x", ErrUnsupported, p, unsupported)
			}
			var addFlags uint64
			if fattr&fsNoCowFL != 0 {
				addFlags |= InodeNoDataCow | InodeNoDataSum
			}
			if fattr&fsNoCompFL != 0 {
				addFlags |= InodeNoCompress
			}
			if addFlags != 0 {
				if err := fs.SetInodeFlags(path.Join(stagingPath, strings.TrimPrefix(p, "/")), addFlags, 0); err != nil {
					return ReceiveReport{}, fmt.Errorf("btrfs: receive FILEATTR %q: %w", p, err)
				}
			}
		case sendCmdUpdateExtent:
			// Informational range extent hint; safe no-op.
		case sendCmdEnableVerity:
			if _, err := fs.EnableVerity(path.Join(stagingPath, strings.TrimPrefix(p, "/"))); err != nil {
				return ReceiveReport{}, err
			}
		default:
			return ReceiveReport{}, fmt.Errorf("btrfs: unsupported send command %d", c.cmd)
		}
	}

	// Finalize staged subvolume (flush writes, set ReceivedUUID / STransID / RTransID / ReadOnly),
	// then atomically publish it to its final name.
	if err := fs.finalizeReceivedSubvol(recvSubvolID, recvUUID, sentCTransID); err != nil {
		return ReceiveReport{}, err
	}
	if err := fs.renameSubvolInSameDir(recvSubvolID, subvolName); err != nil {
		return ReceiveReport{}, fmt.Errorf("btrfs: receive publish %q: %w", dstSubvolPath, err)
	}
	published = true
	return ReceiveReport{
		SubvolID:      recvSubvolID,
		SubvolName:    subvolName,
		SubvolPath:    dstSubvolPath,
		Proto:         proto,
		CommandsCount: cmdCount,
	}, nil
}

func (fs *FS) findSubvolIDByUUID(uuid [16]byte, ctransid uint64) (uint64, bool) {
	fs.mu.RLock()
	defer fs.mu.RUnlock()
	var fallback uint64
	for id, ri := range fs.subvols {
		if ri.ReceivedUUID == uuid && (ctransid == 0 || ri.STransID == ctransid) {
			return id, true
		}
		if ri.UUID == uuid && (ctransid == 0 || ri.CTransID == ctransid || ri.Generation == ctransid) {
			return id, true
		}
		if ri.ReceivedUUID == uuid || ri.UUID == uuid {
			fallback = id
		}
	}
	return fallback, fallback != 0
}

func (fs *FS) findSubvolPathByUUID(uuid [16]byte, ctransid uint64) (string, error) {
	id, ok := fs.findSubvolIDByUUID(uuid, ctransid)
	if !ok {
		return "", fmt.Errorf("%w: no subvolume with uuid %s", ErrNotFound, FormatUUID(uuid))
	}
	if id == FSTreeObjectID {
		return "/", nil
	}
	svs, err := fs.ListSubvolumes()
	if err != nil {
		return "", err
	}
	for _, sv := range svs {
		if sv.ID == id {
			return "/" + strings.TrimPrefix(sv.Path, "/"), nil
		}
	}
	return "", fmt.Errorf("%w: path for subvolume id %d", ErrNotFound, id)
}

func (fs *FS) applyEncodedWrite(subvolID uint64, p string, c parsedSendCmd) error {
	if c.u32(sendAttrEncryption) != 0 {
		return fmt.Errorf("%w: encrypted ENCODED_WRITE not supported", ErrUnsupported)
	}
	diskAlgo, lzoSector, err := encodedIOToDiskComp(c.u32(sendAttrCompression))
	if err != nil {
		return err
	}
	fileOff := c.u64(sendAttrFileOffset)
	unencFileLen := c.u64(sendAttrUnencodedFileLen)
	unencLen := c.u64(sendAttrUnencodedLen)
	unencOff := c.u64(sendAttrUnencodedOffset)
	rawData := c.attrs[sendAttrData]
	if unencFileLen == 0 {
		return nil
	}

	var plain []byte
	if diskAlgo == CompressNone {
		plain = rawData
	} else {
		plain, err = DecompressExtent(diskAlgo, rawData, int(unencLen), lzoSector)
		if err != nil {
			return fmt.Errorf("decompress encoded_write (algo=%s): %w", CompressionName(diskAlgo), err)
		}
	}
	if unencOff+unencFileLen > uint64(len(plain)) {
		if unencOff < uint64(len(plain)) {
			plain = plain[unencOff:]
		} else {
			return fmt.Errorf("encoded_write slice [%d,%d) exceeds decompressed len %d", unencOff, unencOff+unencFileLen, len(plain))
		}
	} else {
		plain = plain[unencOff : unencOff+unencFileLen]
	}

	// Preserve compression on receive when writing compressed encoded extents!
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		if fs.closedAtomic.Load() {
			return autoCommitDecision{}, ErrClosed
		}
		r, err := fs.resolvePath(subvolID, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		now := TimespecFromTime(time.Now().UTC())
		k := inodeKey{subvolID: subvolID, ino: r.ino}
		fs.wbMu.Lock()
		if fs.closedAtomic.Load() || fs.dirtyFiles == nil {
			fs.wbMu.Unlock()
			return autoCommitDecision{}, ErrClosed
		}
		df, ok := fs.dirtyFiles[k]
		if !ok {
			df = newDirtyFile(r.item)
			fs.dirtyFiles[k] = df
		}
		if diskAlgo != CompressNone {
			df.hasCompressOverride = true
			df.compressOverride = diskAlgo
		}
		fs.addDirtyBytesUnderWbLocked(df.write(fileOff, plain, now))
		fs.wbMu.Unlock()
		return fs.checkAutoCommitLocked(), nil
	})
}

func (fs *FS) applySendClone(dstSubvol uint64, streamUUID [16]byte, dstPath string, c parsedSendCmd) error {
	var cloneUUID [16]byte
	copy(cloneUUID[:], c.attrs[sendAttrCloneUUID])
	cloneCTransID := c.u64(sendAttrCloneCTransID)
	srcPath := "/" + strings.TrimPrefix(strings.ReplaceAll(c.str(sendAttrClonePath), "\\", "/"), "/")
	srcOff := c.u64(sendAttrCloneOffset)
	dstOff := c.u64(sendAttrFileOffset)
	length := c.u64(sendAttrCloneLen)
	if length == 0 {
		return nil
	}

	var srcSubvol uint64
	if cloneUUID == streamUUID {
		srcSubvol = dstSubvol
	} else {
		var ok bool
		srcSubvol, ok = fs.findSubvolIDByUUID(cloneUUID, cloneCTransID)
		if !ok {
			return fmt.Errorf("%w: clone source uuid %s", ErrNotFound, FormatUUID(cloneUUID))
		}
	}

	if err := fs.Sync(); err != nil {
		return err
	}
	fs.mu.Lock()
	srcRes, err := fs.resolvePath(srcSubvol, srcPath)
	if err != nil {
		fs.mu.Unlock()
		return err
	}
	dstRes, err := fs.resolvePath(dstSubvol, dstPath)
	if err != nil {
		fs.mu.Unlock()
		return err
	}
	// Clamp length if source file is shorter than sector-aligned cloneLen.
	effLen := length
	if srcOff+effLen > srcRes.item.Size && srcOff < srcRes.item.Size {
		effLen = srcRes.item.Size - srcOff
	}
	err = fs.cloneRangeLocked(srcRes.subvolID, srcRes.ino, dstRes.subvolID, dstRes.ino, srcOff, dstOff, effLen)
	fs.mu.Unlock()
	if err == nil {
		return nil
	}

	// Safe byte-copy fallback for unaligned or NODATASUM-mismatched clones.
	buf := make([]byte, effLen)
	n, rerr := fs.ReadAtInSubvol(srcSubvol, srcPath, buf, int64(srcOff))
	if rerr != nil && !errors.Is(rerr, io.EOF) {
		return err
	}
	_, werr := fs.WriteAtInSubvol(dstSubvol, dstPath, buf[:n], int64(dstOff))
	return werr
}

func (fs *FS) linkInSubvol(subvolID uint64, existingPath, newLinkPath string) error {
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return err
		}
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	srcRes, err := t.resolvePathTx(subvolID, existingPath)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	dstParent, dstName, err := t.resolveParent(subvolID, newLinkPath)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	if dstParent.subvolID != srcRes.subvolID {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("%w: cross-subvolume hard link", ErrUnsupported)
	}
	fsTree, err := t.tree(dstParent.subvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	now := TimespecFromTime(time.Now().UTC())
	if err := t.attachDirEntryTx(fsTree, dstParent.ino, dstName, srcRes.ino, modeToFileType(srcRes.item.Mode), now); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	in, err := t.getInodeTx(fsTree, srcRes.ino)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	in.NLink++
	in.CTime = now
	in.TransID = t.gen
	in.Sequence++
	if err := fsTree.Put(DiskKey{ObjectID: srcRes.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	return fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush)
}

func (fs *FS) setXattrInSubvol(subvolID uint64, p, name string, value []byte) error {
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return err
		}
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	res, err := t.resolvePathTx(subvolID, p)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	fsTree, err := t.tree(res.subvolID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	xKey := DiskKey{ObjectID: res.ino, Type: XattrItemKey, Offset: NameHash([]byte(name))}
	var existing []DirItem
	if item, found, err := fsTree.Get(xKey); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	} else if found {
		existing, err = ParseDirItems(item.Data)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
	}
	valCopy := make([]byte, len(value))
	copy(valCopy, value)
	replaced := false
	for i := range existing {
		if existing[i].Name == name {
			existing[i].Data = valCopy
			existing[i].DataLen = uint16(len(valCopy))
			replaced = true
			break
		}
	}
	if !replaced {
		existing = append(existing, DirItem{
			Type:    FTXattr,
			Name:    name,
			NameLen: uint16(len(name)),
			Data:    valCopy,
			DataLen: uint16(len(valCopy)),
		})
	}
	if err := fsTree.Put(xKey, MarshalDirItems(existing)); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	fs.dirtyMetaOps++
	if dec := fs.checkAutoCommitLocked(); dec.needed {
		fs.metrics.RecordTrigger(dec.trigger)
		return fs.commitUnderCommitAndMuLocked(dec.trigger)
	}
	return nil
}

func (fs *FS) removeXattrInSubvol(subvolID uint64, p, name string) error {
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		res, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		fsTree, err := t.tree(res.subvolID)
		if err != nil {
			return autoCommitDecision{}, err
		}
		xKey := DiskKey{ObjectID: res.ino, Type: XattrItemKey, Offset: NameHash([]byte(name))}
		item, found, err := fsTree.Get(xKey)
		if err != nil || !found {
			return autoCommitDecision{}, err
		}
		existing, err := ParseDirItems(item.Data)
		if err != nil {
			return autoCommitDecision{}, err
		}
		var kept []DirItem
		for _, di := range existing {
			if di.Name != name {
				kept = append(kept, di)
			}
		}
		if len(kept) == 0 {
			_, err = fsTree.Delete(xKey)
		} else {
			err = fsTree.Put(xKey, MarshalDirItems(kept))
		}
		if err != nil {
			return autoCommitDecision{}, err
		}
		fs.dirtyMetaOps++
		return fs.checkAutoCommitLocked(), nil
	})
}

func (fs *FS) chmodInSubvol(subvolID uint64, p string, mode uint32) error {
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		r, err := fs.resolvePath(subvolID, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		return fs.chmodByInoLocked(r.subvolID, r.ino, mode)
	})
}

func (fs *FS) chownInSubvol(subvolID uint64, p string, uid, gid uint32) error {
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		r, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		fsTree, err := t.tree(r.subvolID)
		if err != nil {
			return autoCommitDecision{}, err
		}
		in, err := t.getInodeTx(fsTree, r.ino)
		if err != nil {
			return autoCommitDecision{}, err
		}
		in.UID = uid
		in.GID = gid
		in.TransID = t.gen
		in.Sequence++
		if err := fsTree.Put(DiskKey{ObjectID: r.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
			return autoCommitDecision{}, err
		}
		fs.wbMu.Lock()
		if df, ok := fs.dirtyFiles[inodeKey{subvolID: r.subvolID, ino: r.ino}]; ok {
			df.baseInode.UID = uid
			df.baseInode.GID = gid
		}
		fs.wbMu.Unlock()
		fs.dirtyMetaOps++
		return fs.checkAutoCommitLocked(), nil
	})
}

func (fs *FS) utimesInSubvol(subvolID uint64, p string, c parsedSendCmd) error {
	return fs.runWithWriteLock(func() (autoCommitDecision, error) {
		t, err := fs.ensureActiveTxLocked()
		if err != nil {
			return autoCommitDecision{}, err
		}
		r, err := t.resolvePathTx(subvolID, p)
		if err != nil {
			return autoCommitDecision{}, err
		}
		fsTree, err := t.tree(r.subvolID)
		if err != nil {
			return autoCommitDecision{}, err
		}
		in, err := t.getInodeTx(fsTree, r.ino)
		if err != nil {
			return autoCommitDecision{}, err
		}
		if b := c.attrs[sendAttrAtime]; len(b) >= 12 {
			in.ATime = ParseTimespec(b)
		}
		if b := c.attrs[sendAttrMtime]; len(b) >= 12 {
			in.MTime = ParseTimespec(b)
		}
		if b := c.attrs[sendAttrCtime]; len(b) >= 12 {
			in.CTime = ParseTimespec(b)
		}
		if b := c.attrs[sendAttrOtime]; len(b) >= 12 {
			in.OTime = ParseTimespec(b)
		}
		in.TransID = t.gen
		in.Sequence++
		if err := fsTree.Put(DiskKey{ObjectID: r.ino, Type: InodeItemKey, Offset: 0}, MarshalInodeItem(in)); err != nil {
			return autoCommitDecision{}, err
		}
		fs.wbMu.Lock()
		if df, ok := fs.dirtyFiles[inodeKey{subvolID: r.subvolID, ino: r.ino}]; ok {
			df.baseInode.ATime = in.ATime
			df.baseInode.MTime = in.MTime
			df.baseInode.CTime = in.CTime
			df.baseInode.OTime = in.OTime
			df.mtime = in.MTime
			df.ctime = in.CTime
			df.hasTimes = true
		}
		fs.wbMu.Unlock()
		fs.dirtyMetaOps++
		return fs.checkAutoCommitLocked(), nil
	})
}

func (fs *FS) finalizeReceivedSubvol(subvolID uint64, recvUUID [16]byte, sentCTransID uint64) error {
	fs.commitMu.Lock()
	defer fs.commitMu.Unlock()
	fs.mu.Lock()
	defer fs.mu.Unlock()
	if fs.hasDirtyLocked() {
		if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
			return err
		}
	}
	t, err := fs.ensureActiveTxLocked()
	if err != nil {
		return err
	}
	rootTree, err := t.tree(RootTreeObjectID)
	if err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	k, ri, found, err := t.findRootItemKey(rootTree, subvolID)
	if err != nil || !found {
		fs.rollbackFailedCommitLocked()
		return fmt.Errorf("btrfs: received subvolume %d ROOT_ITEM not found", subvolID)
	}
	now := TimespecFromTime(time.Now().UTC())
	ri.Flags |= RootSubvolReadOnly
	ri.IsV2 = true
	ri.ReceivedUUID = recvUUID
	ri.STransID = sentCTransID
	ri.RTransID = t.gen
	ri.RTime = now
	if err := rootTree.Put(k, MarshalRootItem(ri)); err != nil {
		fs.rollbackFailedCommitLocked()
		return err
	}
	// Record UUIDKeyReceivedSubvol (252) in UUID_TREE so Linux btrfs receive can resolve incremental parents!
	var zeroUUID [16]byte
	if fs.hasUUIDTree && recvUUID != zeroUUID {
		uuidTree, err := t.tree(UUIDTreeObjectID)
		if err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		uk := UUIDKey(recvUUID)
		uk.Type = UUIDKeyReceivedSubvol
		var val [8]byte
		binary.LittleEndian.PutUint64(val[:], subvolID)
		if err := uuidTree.Put(uk, val[:]); err != nil {
			fs.rollbackFailedCommitLocked()
			return err
		}
		t.uuidTreeDirty = true
	}

	if err := fs.commitUnderCommitAndMuLocked(TriggerExplicitFlush); err != nil {
		return err
	}
	fs.subvols[subvolID] = ri
	return nil
}
