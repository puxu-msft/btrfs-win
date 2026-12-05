package vhdx

import (
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"os"
)

const (
	vhdxLogEntrySig    = "loge" // 0x65676F6C per [MS-VHDX] §2.5.1
	vhdxLogDataDescSig = "desc" // 0x63736564 per [MS-VHDX] §2.5.2.2
	vhdxLogZeroDescSig = "zero" // 0x6F72657A per [MS-VHDX] §2.5.2.1
	vhdxLogDataSecSig  = "data" // 0x61746164 per [MS-VHDX] §2.5.3

	vhdxLogSectorSize = 4096
)

type logAction struct {
	isZero     bool
	fileOffset int64
	zeroLength uint64
	data       []byte // 4096 bytes when !isZero
}

type parsedLogEntry struct {
	logOffset         uint32
	entryLength       uint32
	tail              uint32
	seqNum            uint64
	flushedFileOffset uint64
	lastFileOffset    uint64
	actions           []logAction
}

func readCircular(buf []byte, off, length uint32) []byte {
	n := uint32(len(buf))
	out := make([]byte, length)
	if off+length <= n {
		copy(out, buf[off:off+length])
		return out
	}
	first := n - off
	copy(out[:first], buf[off:])
	copy(out[first:], buf[:length-first])
	return out
}

func parseLogEntryAt(logBuf []byte, off uint32, wantGUID [16]byte) (*parsedLogEntry, bool) {
	logLen := uint32(len(logBuf))
	if logLen < vhdxLogSectorSize || off >= logLen || off%vhdxLogSectorSize != 0 {
		return nil, false
	}
	hdr := readCircular(logBuf, off, 64)
	if string(hdr[0:4]) != vhdxLogEntrySig {
		return nil, false
	}
	storedCRC := binary.LittleEndian.Uint32(hdr[4:8])
	entryLen := binary.LittleEndian.Uint32(hdr[8:12])
	tail := binary.LittleEndian.Uint32(hdr[12:16])
	seqNum := binary.LittleEndian.Uint64(hdr[16:24])
	descCount := binary.LittleEndian.Uint32(hdr[24:28])
	reserved := binary.LittleEndian.Uint32(hdr[28:32])
	var entryGUID [16]byte
	copy(entryGUID[:], hdr[32:48])
	flushedOff := binary.LittleEndian.Uint64(hdr[48:56])
	lastOff := binary.LittleEndian.Uint64(hdr[56:64])

	if seqNum == 0 || reserved != 0 || entryGUID != wantGUID {
		return nil, false
	}
	if entryLen < vhdxLogSectorSize || entryLen%vhdxLogSectorSize != 0 || entryLen > logLen {
		return nil, false
	}
	if tail >= logLen || tail%vhdxLogSectorSize != 0 {
		return nil, false
	}
	if flushedOff%vhdxMiB != 0 || lastOff%vhdxMiB != 0 {
		return nil, false
	}

	raw := readCircular(logBuf, off, entryLen)
	// Verify CRC32C across the entire entry with checksum field zeroed.
	binary.LittleEndian.PutUint32(raw[4:8], 0)
	if crc32.Checksum(raw, vhdxCRC32CTable) != storedCRC {
		return nil, false
	}

	descBytes := uint64(64) + uint64(descCount)*32
	descSectors := uint32((descBytes + vhdxLogSectorSize - 1) / vhdxLogSectorSize)
	if descSectors == 0 {
		descSectors = 1
	}
	if uint64(descSectors)*vhdxLogSectorSize > uint64(entryLen) {
		return nil, false
	}

	actions := make([]logAction, 0, descCount)
	dataSecIdx := descSectors
	wantSeqHigh := uint32(seqNum >> 32)
	wantSeqLow := uint32(seqNum)

	for i := uint32(0); i < descCount; i++ {
		dbase := 64 + i*32
		dsig := string(raw[dbase : dbase+4])
		dseq := binary.LittleEndian.Uint64(raw[dbase+24 : dbase+32])
		if dseq != seqNum {
			return nil, false
		}

		switch dsig {
		case vhdxLogDataDescSig:
			trailing := raw[dbase+4 : dbase+8]
			leading := raw[dbase+8 : dbase+16]
			fileOff := binary.LittleEndian.Uint64(raw[dbase+16 : dbase+24])
			if fileOff%vhdxLogSectorSize != 0 {
				return nil, false
			}
			secOff := uint64(dataSecIdx) * vhdxLogSectorSize
			if secOff+vhdxLogSectorSize > uint64(entryLen) {
				return nil, false
			}
			sec := raw[secOff : secOff+vhdxLogSectorSize]
			if string(sec[0:4]) != vhdxLogDataSecSig {
				return nil, false
			}
			seqHi := binary.LittleEndian.Uint32(sec[4:8])
			seqLo := binary.LittleEndian.Uint32(sec[4092:4096])
			if seqHi != wantSeqHigh || seqLo != wantSeqLow {
				return nil, false
			}
			reconstructed := make([]byte, vhdxLogSectorSize)
			copy(reconstructed[0:8], leading)
			copy(reconstructed[8:4092], sec[8:4092])
			copy(reconstructed[4092:4096], trailing)
			actions = append(actions, logAction{
				isZero:     false,
				fileOffset: int64(fileOff),
				data:       reconstructed,
			})
			dataSecIdx++

		case vhdxLogZeroDescSig:
			dres := binary.LittleEndian.Uint32(raw[dbase+4 : dbase+8])
			zeroLen := binary.LittleEndian.Uint64(raw[dbase+8 : dbase+16])
			fileOff := binary.LittleEndian.Uint64(raw[dbase+16 : dbase+24])
			if dres != 0 || fileOff%vhdxLogSectorSize != 0 || zeroLen%vhdxLogSectorSize != 0 {
				return nil, false
			}
			actions = append(actions, logAction{
				isZero:     true,
				fileOffset: int64(fileOff),
				zeroLength: zeroLen,
			})

		default:
			return nil, false
		}
	}

	if uint64(dataSecIdx)*vhdxLogSectorSize != uint64(entryLen) {
		return nil, false
	}

	return &parsedLogEntry{
		logOffset:         off,
		entryLength:       entryLen,
		tail:              tail,
		seqNum:            seqNum,
		flushedFileOffset: flushedOff,
		lastFileOffset:    lastOff,
		actions:           actions,
	}, true
}

// findActiveLogSequence discovers the authoritative active log sequence per [MS-VHDX] §4.3.2.
// Returns entries ordered from tail to head, or nil if the log has no valid active entries.
func findActiveLogSequence(logBuf []byte, logGUID [16]byte) ([]*parsedLogEntry, error) {
	logLen := uint32(len(logBuf))
	if logLen < vhdxLogSectorSize || logLen%vhdxMiB != 0 {
		return nil, fmt.Errorf("vhdx: invalid log length %d", logLen)
	}

	entriesByOff := make(map[uint32]*parsedLogEntry)
	for off := uint32(0); off < logLen; off += vhdxLogSectorSize {
		if e, ok := parseLogEntryAt(logBuf, off, logGUID); ok {
			entriesByOff[off] = e
		}
	}
	if len(entriesByOff) == 0 {
		return nil, nil
	}

	var bestSeq []*parsedLogEntry
	var bestHeadSeq uint64

	// For each candidate start entry, follow contiguous SequenceNumber+1 links around the ring.
	for _, start := range entriesByOff {
		chain := []*parsedLogEntry{start}
		seen := map[uint32]bool{start.logOffset: true}
		cur := start
		for {
			nextOff := (cur.logOffset + cur.entryLength) % logLen
			if seen[nextOff] {
				break
			}
			nxt, ok := entriesByOff[nextOff]
			if !ok || nxt.seqNum != cur.seqNum+1 {
				break
			}
			chain = append(chain, nxt)
			seen[nextOff] = true
			cur = nxt
		}

		// Per [MS-VHDX] §4.3.2, a valid active sequence ends at head where head.Tail points
		// to an entry inside the contiguous chain (the active tail).
		for headIdx := len(chain) - 1; headIdx >= 0; headIdx-- {
			head := chain[headIdx]
			if head.seqNum <= bestHeadSeq {
				break
			}
			tailIdx := -1
			for j := 0; j <= headIdx; j++ {
				if chain[j].logOffset == head.tail {
					tailIdx = j
					break
				}
			}
			if tailIdx >= 0 {
				bestHeadSeq = head.seqNum
				bestSeq = append([]*parsedLogEntry(nil), chain[tailIdx:headIdx+1]...)
				break
			}
		}
	}

	return bestSeq, nil
}

// buildReadOnlyLogOverlay constructs an in-memory 4 KiB sector overlay for read-only log replay.
func buildReadOnlyLogOverlay(seq []*parsedLogEntry) map[int64][]byte {
	if len(seq) == 0 {
		return nil
	}
	overlay := make(map[int64][]byte)
	for _, e := range seq {
		for _, act := range e.actions {
			if act.isZero {
				for off := act.fileOffset; off < act.fileOffset+int64(act.zeroLength); off += vhdxLogSectorSize {
					overlay[off] = nil // nil entry denotes an all-zero 4 KiB sector
				}
			} else {
				cp := make([]byte, vhdxLogSectorSize)
				copy(cp, act.data)
				overlay[act.fileOffset] = cp
			}
		}
	}
	return overlay
}

// replayLogToDisk applies all descriptors in seq to f, grows f if needed, and syncs.
func replayLogToDisk(f *os.File, seq []*parsedLogEntry, curFileSize int64) (int64, error) {
	if len(seq) == 0 {
		return curFileSize, nil
	}
	head := seq[len(seq)-1]
	targetSize := curFileSize
	if int64(head.flushedFileOffset) > targetSize {
		targetSize = int64(head.flushedFileOffset)
	}
	if int64(head.lastFileOffset) > targetSize {
		targetSize = int64(head.lastFileOffset)
	}
	for _, e := range seq {
		for _, act := range e.actions {
			var end int64
			if act.isZero {
				end = act.fileOffset + int64(act.zeroLength)
			} else {
				end = act.fileOffset + vhdxLogSectorSize
			}
			if end > targetSize {
				targetSize = end
			}
		}
	}
	if rem := targetSize % vhdxMiB; rem != 0 {
		targetSize += vhdxMiB - rem
	}
	if targetSize > curFileSize {
		if err := f.Truncate(targetSize); err != nil {
			return curFileSize, fmt.Errorf("vhdx: grow file during log replay to %d: %w", targetSize, err)
		}
		curFileSize = targetSize
	}

	var zeroSec [vhdxLogSectorSize]byte
	for _, e := range seq {
		for _, act := range e.actions {
			if act.isZero {
				for off := act.fileOffset; off < act.fileOffset+int64(act.zeroLength); off += vhdxLogSectorSize {
					if _, err := f.WriteAt(zeroSec[:], off); err != nil {
						return curFileSize, fmt.Errorf("vhdx: log replay zero at 0x%x: %w", off, err)
					}
				}
			} else {
				if _, err := f.WriteAt(act.data, act.fileOffset); err != nil {
					return curFileSize, fmt.Errorf("vhdx: log replay write at 0x%x: %w", act.fileOffset, err)
				}
			}
		}
	}
	if err := f.Sync(); err != nil {
		return curFileSize, fmt.Errorf("vhdx: sync after log replay: %w", err)
	}
	return curFileSize, nil
}

// buildLogEntryBytes encodes a single [MS-VHDX] §2.5 log entry containing 1+ 4 KiB data sector updates.
func buildLogEntryBytes(logGUID [16]byte, seqNum uint64, tailOff uint32, flushedOff, lastOff uint64, updates []logDataUpdate) []byte {
	descCount := uint32(len(updates))
	descSectors := uint32((64 + uint64(descCount)*32 + vhdxLogSectorSize - 1) / vhdxLogSectorSize)
	if descSectors == 0 {
		descSectors = 1
	}
	entryLen := (descSectors + descCount) * vhdxLogSectorSize
	buf := make([]byte, entryLen)

	// Entry Header (64 bytes)
	copy(buf[0:4], vhdxLogEntrySig)
	binary.LittleEndian.PutUint32(buf[8:12], entryLen)
	binary.LittleEndian.PutUint32(buf[12:16], tailOff)
	binary.LittleEndian.PutUint64(buf[16:24], seqNum)
	binary.LittleEndian.PutUint32(buf[24:28], descCount)
	binary.LittleEndian.PutUint32(buf[28:32], 0)
	copy(buf[32:48], logGUID[:])
	binary.LittleEndian.PutUint64(buf[48:56], flushedOff)
	binary.LittleEndian.PutUint64(buf[56:64], lastOff)

	seqHigh := uint32(seqNum >> 32)
	seqLow := uint32(seqNum)

	for i, u := range updates {
		dbase := 64 + uint32(i)*32
		copy(buf[dbase:dbase+4], vhdxLogDataDescSig)
		copy(buf[dbase+4:dbase+8], u.sectorData[4092:4096])  // TrailingBytes
		copy(buf[dbase+8:dbase+16], u.sectorData[0:8])       // LeadingBytes
		binary.LittleEndian.PutUint64(buf[dbase+16:dbase+24], uint64(u.fileOffset))
		binary.LittleEndian.PutUint64(buf[dbase+24:dbase+32], seqNum)

		secOff := (descSectors + uint32(i)) * vhdxLogSectorSize
		copy(buf[secOff:secOff+4], vhdxLogDataSecSig)
		binary.LittleEndian.PutUint32(buf[secOff+4:secOff+8], seqHigh)
		copy(buf[secOff+8:secOff+4092], u.sectorData[8:4092])
		binary.LittleEndian.PutUint32(buf[secOff+4092:secOff+4096], seqLow)
	}

	crc := crc32.Checksum(buf, vhdxCRC32CTable)
	binary.LittleEndian.PutUint32(buf[4:8], crc)
	return buf
}

type logDataUpdate struct {
	fileOffset int64
	sectorData [vhdxLogSectorSize]byte
}

func writeCircularLog(f *os.File, logRegionOff int64, logRegionLen uint32, relOff uint32, data []byte) error {
	if relOff+uint32(len(data)) <= logRegionLen {
		_, err := f.WriteAt(data, logRegionOff+int64(relOff))
		return err
	}
	first := logRegionLen - relOff
	if _, err := f.WriteAt(data[:first], logRegionOff+int64(relOff)); err != nil {
		return err
	}
	_, err := f.WriteAt(data[first:], logRegionOff)
	return err
}

func randomGUID() ([16]byte, error) {
	var g [16]byte
	if _, err := rand.Read(g[:]); err != nil {
		return g, err
	}
	// Set RFC 4122 version 4 & variant bits so GUID is never all-zero.
	g[7] = (g[7] & 0x0f) | 0x40
	g[8] = (g[8] & 0x3f) | 0x80
	return g, nil
}

// writeBATEntryLocked updates BAT[batIdx] = newEntry.
// When EnableWriteLog is false (default), writes the 8-byte BAT entry directly (zero overhead).
// When EnableWriteLog is true, journals the 4 KiB BAT sector through the [MS-VHDX] metadata log first.
func (d *Device) writeBATEntryLocked(batIdx uint64, newEntry uint64) error {
	entryOff := d.batFileOff + int64(batIdx)*8
	if !d.enableWriteLog {
		var eb [8]byte
		binary.LittleEndian.PutUint64(eb[:], newEntry)
		if _, err := d.file.WriteAt(eb[:], entryOff); err != nil {
			return fmt.Errorf("vhdx: update BAT[%d]: %w", batIdx, err)
		}
		d.batEntries[batIdx] = newEntry
		return nil
	}

	if d.logOffset < vhdxMiB || d.logLength < vhdxMiB {
		return fmt.Errorf("vhdx: write log enabled but VHDX has no valid log region (off=0x%x len=%d)", d.logOffset, d.logLength)
	}

	// Build the complete 4 KiB BAT sector containing the updated entry.
	secOff := entryOff &^ int64(vhdxLogSectorSize-1)
	var sec [vhdxLogSectorSize]byte
	if _, err := d.file.ReadAt(sec[:], secOff); err != nil {
		return fmt.Errorf("vhdx: read BAT sector 0x%x for log: %w", secOff, err)
	}
	inSec := entryOff - secOff
	binary.LittleEndian.PutUint64(sec[inSec:inSec+8], newEntry)

	// 1. Activate a fresh non-zero LogGuid in both headers and sync.
	logGUID, err := randomGUID()
	if err != nil {
		return err
	}
	if err := d.writeHeadersWithLogGUIDLocked(logGUID); err != nil {
		return err
	}

	// 2. Write the [MS-VHDX] log entry into the circular log region and sync.
	d.logSeq++
	if d.logSeq == 0 {
		d.logSeq = 1
	}
	entryBytes := buildLogEntryBytes(logGUID, d.logSeq, d.logWritePos, uint64(d.fileEndOff), uint64(d.fileEndOff), []logDataUpdate{
		{fileOffset: secOff, sectorData: sec},
	})
	if err := writeCircularLog(d.file, int64(d.logOffset), d.logLength, d.logWritePos, entryBytes); err != nil {
		return fmt.Errorf("vhdx: write metadata log entry: %w", err)
	}
	d.logWritePos = (d.logWritePos + uint32(len(entryBytes))) % d.logLength
	if err := d.file.Sync(); err != nil {
		return fmt.Errorf("vhdx: sync metadata log entry: %w", err)
	}

	// 3. Apply the BAT sector update on disk and sync.
	if _, err := d.file.WriteAt(sec[:], secOff); err != nil {
		return fmt.Errorf("vhdx: apply journaled BAT[%d]: %w", batIdx, err)
	}
	if err := d.file.Sync(); err != nil {
		return fmt.Errorf("vhdx: sync journaled BAT[%d]: %w", batIdx, err)
	}
	d.batEntries[batIdx] = newEntry

	// 4. Clear LogGuid in both headers to mark the log clean.
	var zeroGUID [16]byte
	return d.writeHeadersWithLogGUIDLocked(zeroGUID)
}
