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

// findActiveLogSequence discovers and validates the authoritative active log sequence per [MS-VHDX] §4.3.2.
// Fails closed if LogGuid != 0 has no valid active sequence, if curFileSize < head.FlushedFileOffset
// (truncated file), or if any descriptor targets an invalid/unaligned offset.
func findActiveLogSequence(logBuf []byte, logGUID [16]byte, curFileSize int64) ([]*parsedLogEntry, int64, error) {
	logLen := uint32(len(logBuf))
	if logLen < vhdxLogSectorSize || logLen%vhdxMiB != 0 {
		return nil, 0, fmt.Errorf("vhdx: invalid log length %d", logLen)
	}

	entriesByOff := make(map[uint32]*parsedLogEntry)
	for off := uint32(0); off < logLen; off += vhdxLogSectorSize {
		if e, ok := parseLogEntryAt(logBuf, off, logGUID); ok {
			entriesByOff[off] = e
		}
	}
	if len(entriesByOff) == 0 {
		return nil, 0, fmt.Errorf("vhdx: non-zero LogGuid %s has no valid active log entries (corrupt/missing log)", formatWindowsGUID(logGUID))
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

	if len(bestSeq) == 0 {
		return nil, 0, fmt.Errorf("vhdx: non-zero LogGuid %s has no valid active tail-to-head log sequence", formatWindowsGUID(logGUID))
	}

	// [MS-VHDX] §4.3.2: file MUST NOT be shorter than head.FlushedFileOffset (file truncation),
	// whereas head.LastFileOffset > curFileSize represents valid pending log growth.
	head := bestSeq[len(bestSeq)-1]
	if head.flushedFileOffset > uint64(curFileSize) {
		return nil, 0, fmt.Errorf("vhdx: file truncated below log FlushedFileOffset (file=%d < flushed=%d)", curFileSize, head.flushedFileOffset)
	}
	if head.lastFileOffset < head.flushedFileOffset {
		return nil, 0, fmt.Errorf("vhdx: invalid log LastFileOffset (%d) < FlushedFileOffset (%d)", head.lastFileOffset, head.flushedFileOffset)
	}
	maxEnd := curFileSize
	if int64(head.lastFileOffset) > maxEnd {
		maxEnd = int64(head.lastFileOffset)
	}
	for _, e := range bestSeq {
		for _, act := range e.actions {
			if act.fileOffset < 0 || act.fileOffset%vhdxLogSectorSize != 0 {
				return nil, 0, fmt.Errorf("vhdx: invalid log descriptor offset 0x%x", act.fileOffset)
			}
			var end int64
			if act.isZero {
				if act.zeroLength%vhdxLogSectorSize != 0 {
					return nil, 0, fmt.Errorf("vhdx: unaligned log zero length %d", act.zeroLength)
				}
				end = act.fileOffset + int64(act.zeroLength)
			} else {
				end = act.fileOffset + vhdxLogSectorSize
			}
			if end > maxEnd {
				maxEnd = end
			}
		}
	}
	if rem := maxEnd % vhdxMiB; rem != 0 {
		maxEnd += vhdxMiB - rem
	}

	return bestSeq, maxEnd, nil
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

// logEntryBytesForCount computes the total [MS-VHDX] log entry byte length for descCount 4 KiB updates.
func logEntryBytesForCount(descCount uint32) uint64 {
	descSectors := uint64((64 + uint64(descCount)*32 + vhdxLogSectorSize - 1) / vhdxLogSectorSize)
	if descSectors == 0 {
		descSectors = 1
	}
	return (descSectors + uint64(descCount)) * vhdxLogSectorSize
}

// maxLogUpdatesForRegion computes the maximum number of 4 KiB data sector updates that fit in
// a single valid [MS-VHDX] log entry without overflowing logLength.
func maxLogUpdatesForRegion(logLength uint32) int {
	if logLength < 2*vhdxLogSectorSize {
		return 0
	}
	totalSectors := logLength / vhdxLogSectorSize
	// Upper bound is totalSectors - 1; shrink until (descSectors + n) * 4096 <= logLength.
	n := int(totalSectors) - 1
	for n > 0 && logEntryBytesForCount(uint32(n)) > uint64(logLength) {
		n--
	}
	return n
}

// writeJournaledSectorsLocked commits one or more 4 KiB metadata sectors atomically via the
// [MS-VHDX] metadata log when EnableWriteLog is true (writing and syncing the log entry BEFORE
// publishing the non-zero LogGuid into headers so a crash never leaves a header with an empty log!).
// Large update batches exceeding the circular log capacity are automatically chunked into valid
// consecutive journaled entries so circular log wrap-around can never overwrite its own header.
func (d *Device) writeJournaledSectorsLocked(updates []logDataUpdate) error {
	if d.ioBroken {
		return d.ioBrokenErr
	}
	if len(updates) == 0 {
		return nil
	}
	if !d.enableWriteLog {
		for _, u := range updates {
			if _, err := d.file.WriteAt(u.sectorData[:], u.fileOffset); err != nil {
				return fmt.Errorf("vhdx: write metadata sector 0x%x: %w", u.fileOffset, err)
			}
		}
		return nil
	}

	if d.logOffset < vhdxMiB || d.logLength < vhdxMiB {
		return fmt.Errorf("vhdx: write log enabled but VHDX has no valid log region (off=0x%x len=%d)", d.logOffset, d.logLength)
	}

	maxPerEntry := maxLogUpdatesForRegion(d.logLength)
	if maxPerEntry < 1 {
		return fmt.Errorf("vhdx: log region too small (%d bytes) for journaled metadata commit", d.logLength)
	}

	for off := 0; off < len(updates); off += maxPerEntry {
		end := off + maxPerEntry
		if end > len(updates) {
			end = len(updates)
		}
		if err := d.writeSingleJournaledEntryLocked(updates[off:end]); err != nil {
			return err
		}
	}
	return nil
}

func (d *Device) writeSingleJournaledEntryLocked(updates []logDataUpdate) error {
	needBytes := logEntryBytesForCount(uint32(len(updates)))
	if needBytes > uint64(d.logLength) {
		return fmt.Errorf("vhdx: journaled log entry (%d bytes for %d sectors) exceeds log region capacity (%d bytes)",
			needBytes, len(updates), d.logLength)
	}

	logGUID, err := randomGUID()
	if err != nil {
		return err
	}
	d.logSeq++
	if d.logSeq == 0 {
		d.logSeq = 1
	}

	// 1. Write and SYNC the complete [MS-VHDX] log entry into the log region FIRST (before setting LogGuid in headers!).
	entryPos := d.logWritePos
	entryBytes := buildLogEntryBytes(logGUID, d.logSeq, entryPos, uint64(d.fileEndOff), uint64(d.fileEndOff), updates)
	if uint64(len(entryBytes)) > uint64(d.logLength) {
		return fmt.Errorf("vhdx: encoded log entry (%d bytes) exceeds log region (%d bytes)", len(entryBytes), d.logLength)
	}
	if err := writeCircularLog(d.file, int64(d.logOffset), d.logLength, entryPos, entryBytes); err != nil {
		return fmt.Errorf("vhdx: write metadata log entry: %w", err)
	}
	if err := d.file.Sync(); err != nil {
		return fmt.Errorf("vhdx: sync metadata log entry: %w", err)
	}
	d.logWritePos = (entryPos + uint32(len(entryBytes))) % d.logLength

	// 2. Publish LogGuid in both headers (guaranteed valid active sequence already synced on disk).
	if err := d.writeHeadersWithLogGUIDLocked(logGUID); err != nil {
		d.ioBroken = true
		d.ioBrokenErr = fmt.Errorf("vhdx: journaled header publication failed: %w", err)
		return d.ioBrokenErr
	}

	// 3. Apply all metadata sectors to their final on-disk offsets and sync.
	for _, u := range updates {
		if _, err := d.file.WriteAt(u.sectorData[:], u.fileOffset); err != nil {
			d.ioBroken = true
			d.ioBrokenErr = fmt.Errorf("vhdx: apply journaled sector 0x%x: %w", u.fileOffset, err)
			return d.ioBrokenErr
		}
	}
	if err := d.file.Sync(); err != nil {
		d.ioBroken = true
		d.ioBrokenErr = fmt.Errorf("vhdx: sync journaled metadata sectors: %w", err)
		return d.ioBrokenErr
	}

	// 4. Clear LogGuid in both headers to mark the log clean.
	var zeroGUID [16]byte
	if err := d.writeHeadersWithLogGUIDLocked(zeroGUID); err != nil {
		d.ioBroken = true
		d.ioBrokenErr = fmt.Errorf("vhdx: clear journal LogGuid failed: %w", err)
		return d.ioBrokenErr
	}
	return nil
}

// buildBATSectorUpdate builds the 4 KiB sector image for updating BAT[batIdx] = newEntry.
func (d *Device) buildBATSectorUpdateLocked(batIdx uint64, newEntry uint64) (logDataUpdate, error) {
	entryOff := d.batFileOff + int64(batIdx)*8
	secOff := entryOff &^ int64(vhdxLogSectorSize-1)
	var sec [vhdxLogSectorSize]byte
	if _, err := d.file.ReadAt(sec[:], secOff); err != nil {
		return logDataUpdate{}, fmt.Errorf("vhdx: read BAT sector 0x%x: %w", secOff, err)
	}
	inSec := entryOff - secOff
	binary.LittleEndian.PutUint64(sec[inSec:inSec+8], newEntry)
	return logDataUpdate{fileOffset: secOff, sectorData: sec}, nil
}

// writeBATEntryLocked updates BAT[batIdx] = newEntry.
// When EnableWriteLog is false (default), writes the 8-byte BAT entry directly (zero overhead).
// When EnableWriteLog is true, journals the 4 KiB BAT sector through the [MS-VHDX] metadata log first.
func (d *Device) writeBATEntryLocked(batIdx uint64, newEntry uint64) error {
	if !d.enableWriteLog {
		entryOff := d.batFileOff + int64(batIdx)*8
		var eb [8]byte
		binary.LittleEndian.PutUint64(eb[:], newEntry)
		if _, err := d.file.WriteAt(eb[:], entryOff); err != nil {
			return fmt.Errorf("vhdx: update BAT[%d]: %w", batIdx, err)
		}
		d.batEntries[batIdx] = newEntry
		return nil
	}
	upd, err := d.buildBATSectorUpdateLocked(batIdx, newEntry)
	if err != nil {
		return err
	}
	if err := d.writeJournaledSectorsLocked([]logDataUpdate{upd}); err != nil {
		return err
	}
	d.batEntries[batIdx] = newEntry
	return nil
}
