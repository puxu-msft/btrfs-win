package btrfs

import (
	"encoding/binary"
	"fmt"
	"sort"
	"sync"
)

// ============================================================================
// Layer 1: Independent RAID5 / RAID6 Math, Erasure Coding, and Stripe Geometry
//
// Verified byte-for-byte against WSL2 Linux 6.18 (btrfs.ko + lib/raid6):
//   - Galois Field GF(2^8) primitive polynomial: x^8 + x^4 + x^3 + x^2 + 1 (0x11D), generator g = 0x02.
//   - Full-stripe rotation: rot = stripe_nr % N
//       Data slot j (0..nrData-1) -> chunk.Stripes[(rot + j) % N]
//       P slot                    -> chunk.Stripes[(rot + nrData) % N]
//       Q slot (RAID6)            -> chunk.Stripes[(rot + nrData + 1) % N]
//       Physical offset           -> stripe.Offset + stripe_nr * stripe_len
//   - Parity equations (ordered by logical data slot j = 0..nrData-1):
//       P = D_0 ^ D_1 ^ ... ^ D_{nrData-1}
//       Q = D_0*g^0 ^ D_1*g^1 ^ ... ^ D_{nrData-1}*g^{nrData-1}
// ============================================================================

const (
	gfPoly        = 0x11d
	gfReduceByte  = 0x1d
	raid6MaxData  = 255
	defaultStripe = uint64(65536)
)

var (
	gfExp      [512]byte
	gfLog      [256]byte
	gfInv      [256]byte
	gfMulTable [256][256]byte
)

func init() {
	x := 1
	for i := 0; i < 255; i++ {
		gfExp[i] = byte(x)
		gfExp[i+255] = byte(x)
		gfLog[x] = byte(i)
		x <<= 1
		if x&0x100 != 0 {
			x ^= gfPoly
		}
	}
	gfExp[510] = gfExp[0]
	gfExp[511] = gfExp[1]
	gfInv[0] = 0
	for a := 1; a < 256; a++ {
		gfInv[a] = gfExp[255-int(gfLog[a])]
	}
	for a := 0; a < 256; a++ {
		for b := 0; b < 256; b++ {
			if a == 0 || b == 0 {
				gfMulTable[a][b] = 0
			} else {
				gfMulTable[a][b] = gfExp[int(gfLog[a])+int(gfLog[b])]
			}
		}
	}
}

// GFMul returns a * b in GF(2^8) modulo 0x11D.
func GFMul(a, b byte) byte {
	return gfMulTable[a][b]
}

// GFInv returns the multiplicative inverse of a in GF(2^8) (0 for 0).
func GFInv(a byte) byte {
	return gfInv[a]
}

// GFExp returns g^p in GF(2^8) for any signed exponent p (modulo 255).
func GFExp(p int) byte {
	m := p % 255
	if m < 0 {
		m += 255
	}
	return gfExp[m]
}

// swarMul2 multiplies all 8 bytes packed in w by g=0x02 in GF(2^8) (polynomial 0x11D) simultaneously.
// Because (hi >> 7) has 0x00 or 0x01 per byte lane and 0x01 * 0x1d = 0x1d < 0x80, no inter-lane carry occurs.
func swarMul2(w uint64) uint64 {
	hi := w & 0x8080808080808080
	lo := (w & 0x7f7f7f7f7f7f7f7f) << 1
	return lo ^ ((hi >> 7) * gfReduceByte)
}

// XorBytes computes dst[i] ^= src[i] using 64-bit word-wide operations.
func XorBytes(dst, src []byte) {
	n := len(dst)
	if len(src) < n {
		n = len(src)
	}
	i := 0
	for ; i+8 <= n; i += 8 {
		a := binary.LittleEndian.Uint64(dst[i : i+8])
		b := binary.LittleEndian.Uint64(src[i : i+8])
		binary.LittleEndian.PutUint64(dst[i:i+8], a^b)
	}
	for ; i < n; i++ {
		dst[i] ^= src[i]
	}
}

// GenRaid5Parity computes RAID5 parity P = D_0 ^ D_1 ^ ... ^ D_{k-1}.
func GenRaid5Parity(data [][]byte, p []byte) error {
	nrData := len(data)
	if nrData < 1 {
		return fmt.Errorf("btrfs raid56: need at least 1 data stripe")
	}
	n := len(p)
	for j, d := range data {
		if len(d) != n {
			return fmt.Errorf("btrfs raid56: data[%d] len %d != parity len %d", j, len(d), n)
		}
	}
	copy(p, data[0])
	for j := 1; j < nrData; j++ {
		XorBytes(p, data[j])
	}
	return nil
}

// GenRaid6Parity computes RAID6 syndromes P and Q in a single 64-bit SWAR Horner pass:
//   P = XOR_{j=0}^{k-1} D_j
//   Q = XOR_{j=0}^{k-1} (D_j * g^j)
func GenRaid6Parity(data [][]byte, p, q []byte) error {
	nrData := len(data)
	if nrData < 1 || nrData > raid6MaxData {
		return fmt.Errorf("btrfs raid56: invalid RAID6 data stripe count %d (must be 1..%d)", nrData, raid6MaxData)
	}
	n := len(p)
	if len(q) != n {
		return fmt.Errorf("btrfs raid56: P len %d != Q len %d", n, len(q))
	}
	for j, d := range data {
		if len(d) != n {
			return fmt.Errorf("btrfs raid56: data[%d] len %d != parity len %d", j, len(d), n)
		}
	}
	if n == 0 {
		return nil
	}
	if nrData == 1 {
		copy(p, data[0])
		copy(q, data[0])
		return nil
	}

	last := data[nrData-1]
	i := 0
	for ; i+8 <= n; i += 8 {
		wp := binary.LittleEndian.Uint64(last[i : i+8])
		wq := wp
		for j := nrData - 2; j >= 0; j-- {
			d := binary.LittleEndian.Uint64(data[j][i : i+8])
			wp ^= d
			wq = swarMul2(wq) ^ d
		}
		binary.LittleEndian.PutUint64(p[i:i+8], wp)
		binary.LittleEndian.PutUint64(q[i:i+8], wq)
	}
	for ; i < n; i++ {
		bp := last[i]
		bq := bp
		for j := nrData - 2; j >= 0; j-- {
			d := data[j][i]
			bp ^= d
			bq = gfMulTable[2][bq] ^ d
		}
		p[i] = bp
		q[i] = bq
	}
	return nil
}

// genRaid6PartialSyndrome computes P_xy and Q_xy with data slots skipA and skipB treated as zero.
// Pass skipB = -1 to skip only a single data slot skipA.
func genRaid6PartialSyndrome(data [][]byte, skipA, skipB int, pxy, qxy []byte) {
	nrData := len(data)
	n := len(pxy)
	i := 0
	for ; i+8 <= n; i += 8 {
		var wp, wq uint64
		for j := nrData - 1; j >= 0; j-- {
			wq = swarMul2(wq)
			if j == skipA || j == skipB {
				continue
			}
			d := binary.LittleEndian.Uint64(data[j][i : i+8])
			wp ^= d
			wq ^= d
		}
		binary.LittleEndian.PutUint64(pxy[i:i+8], wp)
		binary.LittleEndian.PutUint64(qxy[i:i+8], wq)
	}
	for ; i < n; i++ {
		var bp, bq byte
		for j := nrData - 1; j >= 0; j-- {
			bq = gfMulTable[2][bq]
			if j == skipA || j == skipB {
				continue
			}
			d := data[j][i]
			bp ^= d
			bq ^= d
		}
		pxy[i] = bp
		qxy[i] = bq
	}
}

// RecoverRaid5Single reconstructs a single failed slot (0..nrData-1 for data, or nrData for P).
// When failSlot < nrData, data[failSlot] is ignored and may be nil.
func RecoverRaid5Single(data [][]byte, p []byte, failSlot int, out []byte) error {
	nrData := len(data)
	if nrData < 1 {
		return fmt.Errorf("btrfs raid56: need at least 1 data stripe")
	}
	if failSlot < 0 || failSlot > nrData {
		return fmt.Errorf("btrfs raid56: invalid RAID5 failSlot %d (nrData=%d)", failSlot, nrData)
	}
	if failSlot == nrData {
		return GenRaid5Parity(data, out)
	}
	n := len(out)
	if len(p) != n {
		return fmt.Errorf("btrfs raid56: parity len %d != out len %d", len(p), n)
	}
	for j := 0; j < nrData; j++ {
		if j == failSlot {
			continue
		}
		if len(data[j]) != n {
			return fmt.Errorf("btrfs raid56: data[%d] len %d != out len %d", j, len(data[j]), n)
		}
	}
	copy(out, p)
	for j := 0; j < nrData; j++ {
		if j == failSlot {
			continue
		}
		XorBytes(out, data[j])
	}
	return nil
}

// RecoverRaid6DataFromQ reconstructs a single failed data slot (0..nrData-1) using Q only (when P is lost/corrupt).
func RecoverRaid6DataFromQ(data [][]byte, q []byte, failSlot int, out []byte) error {
	nrData := len(data)
	if nrData < 1 || nrData > raid6MaxData {
		return fmt.Errorf("btrfs raid56: invalid RAID6 data stripe count %d", nrData)
	}
	if failSlot < 0 || failSlot >= nrData {
		return fmt.Errorf("btrfs raid56: invalid RAID6 data failSlot %d (nrData=%d)", failSlot, nrData)
	}
	n := len(out)
	if len(q) != n {
		return fmt.Errorf("btrfs raid56: Q len %d != out len %d", len(q), n)
	}
	for j := 0; j < nrData; j++ {
		if j == failSlot {
			continue
		}
		if len(data[j]) != n {
			return fmt.Errorf("btrfs raid56: data[%d] len %d != out len %d", j, len(data[j]), n)
		}
	}
	// Compute Q_x (with slot failSlot = 0), then out = g^{-failSlot} * (Q ^ Q_x).
	invG := GFExp(-failSlot)
	tbl := &gfMulTable[invG]
	i := 0
	for ; i+8 <= n; i += 8 {
		var wq uint64
		for j := nrData - 1; j >= 0; j-- {
			wq = swarMul2(wq)
			if j == failSlot {
				continue
			}
			wq ^= binary.LittleEndian.Uint64(data[j][i : i+8])
		}
		diff := wq ^ binary.LittleEndian.Uint64(q[i:i+8])
		out[i+0] = tbl[byte(diff>>0)]
		out[i+1] = tbl[byte(diff>>8)]
		out[i+2] = tbl[byte(diff>>16)]
		out[i+3] = tbl[byte(diff>>24)]
		out[i+4] = tbl[byte(diff>>32)]
		out[i+5] = tbl[byte(diff>>40)]
		out[i+6] = tbl[byte(diff>>48)]
		out[i+7] = tbl[byte(diff>>56)]
	}
	for ; i < n; i++ {
		var bq byte
		for j := nrData - 1; j >= 0; j-- {
			bq = gfMulTable[2][bq]
			if j == failSlot {
				continue
			}
			bq ^= data[j][i]
		}
		out[i] = tbl[bq^q[i]]
	}
	return nil
}

// RecoverRaid6Single reconstructs any single failed slot in RAID6:
//   - 0..nrData-1: data slot (uses fast XOR with P when p != nil, else falls back to Q)
//   - nrData:      P parity slot
//   - nrData + 1:  Q parity slot
func RecoverRaid6Single(data [][]byte, p, q []byte, failSlot int, out []byte) error {
	nrData := len(data)
	if nrData < 1 || nrData > raid6MaxData {
		return fmt.Errorf("btrfs raid56: invalid RAID6 data stripe count %d", nrData)
	}
	if failSlot < 0 || failSlot > nrData+1 {
		return fmt.Errorf("btrfs raid56: invalid RAID6 failSlot %d (nrData=%d)", failSlot, nrData)
	}
	if failSlot == nrData {
		return GenRaid5Parity(data, out)
	}
	if failSlot == nrData+1 {
		tmpP := make([]byte, len(out))
		return GenRaid6Parity(data, tmpP, out)
	}
	if p != nil {
		return RecoverRaid5Single(data, p, failSlot, out)
	}
	return RecoverRaid6DataFromQ(data, q, failSlot, out)
}

// RecoverRaid6Dual simultaneously reconstructs ANY two failed slots in RAID6:
//   - Data(x) + Data(y)  (0 <= x, y < nrData)
//   - Data(x) + P        (failP == nrData)
//   - Data(x) + Q        (failQ == nrData + 1)
//   - P + Q              (nrData and nrData + 1)
// Failed slots in data[] are ignored and may be nil.
func RecoverRaid6Dual(data [][]byte, p, q []byte, failA, failB int, outA, outB []byte) error {
	nrData := len(data)
	if nrData < 1 || nrData > raid6MaxData {
		return fmt.Errorf("btrfs raid56: invalid RAID6 data stripe count %d", nrData)
	}
	slotP := nrData
	slotQ := nrData + 1
	if failA < 0 || failA > slotQ || failB < 0 || failB > slotQ || failA == failB {
		return fmt.Errorf("btrfs raid56: invalid RAID6 dual fail slots (%d, %d) for nrData=%d", failA, failB, nrData)
	}
	if failA > failB {
		failA, failB = failB, failA
		outA, outB = outB, outA
	}
	n := len(outA)
	if len(outB) != n {
		return fmt.Errorf("btrfs raid56: outA len %d != outB len %d", len(outA), len(outB))
	}

	// Case 1: P + Q failed -> all data slots intact.
	if failA == slotP && failB == slotQ {
		return GenRaid6Parity(data, outA, outB)
	}

	// Case 2: Data(x) + Q failed -> recover Data(x) from P, then recompute Q.
	if failA < nrData && failB == slotQ {
		if err := RecoverRaid5Single(data, p, failA, outA); err != nil {
			return err
		}
		merged := make([][]byte, nrData)
		copy(merged, data)
		merged[failA] = outA
		tmpP := make([]byte, n)
		return GenRaid6Parity(merged, tmpP, outB)
	}

	// Case 3: Data(x) + P failed -> recover Data(x) from Q, then recompute P.
	if failA < nrData && failB == slotP {
		if err := RecoverRaid6DataFromQ(data, q, failA, outA); err != nil {
			return err
		}
		merged := make([][]byte, nrData)
		copy(merged, data)
		merged[failA] = outA
		return GenRaid5Parity(merged, outB)
	}

	// Case 4: Data(x) + Data(y) failed (0 <= x < y < nrData).
	if len(p) != n || len(q) != n {
		return fmt.Errorf("btrfs raid56: P/Q len (%d/%d) != out len %d", len(p), len(q), n)
	}
	for j := 0; j < nrData; j++ {
		if j == failA || j == failB {
			continue
		}
		if len(data[j]) != n {
			return fmt.Errorf("btrfs raid56: data[%d] len %d != out len %d", j, len(data[j]), n)
		}
	}

	pxy := make([]byte, n)
	qxy := make([]byte, n)
	genRaid6PartialSyndrome(data, failA, failB, pxy, qxy)

	// Algebra:
	//   dp = P ^ P_xy = D_x ^ D_y
	//   dq = Q ^ Q_xy = g^x * D_x ^ g^y * D_y
	//   g^x * dp ^ dq = (g^x ^ g^y) * D_y
	//   inv = (g^x ^ g^y)^{-1}, A = inv * g^x, B = inv
	//   D_y = A * dp ^ B * dq,  D_x = dp ^ D_y
	gx := gfExp[failA]
	gy := gfExp[failB]
	inv := gfInv[gx^gy]
	coeffA := gfMulTable[inv][gx]
	coeffB := inv
	tblA := &gfMulTable[coeffA]
	tblB := &gfMulTable[coeffB]

	for i := 0; i < n; i++ {
		dp := p[i] ^ pxy[i]
		dq := q[i] ^ qxy[i]
		dy := tblA[dp] ^ tblB[dq]
		outB[i] = dy
		outA[i] = dp ^ dy
	}
	return nil
}

// ============================================================================
// Full-Stripe Geometry & Rotation Mapping
// ============================================================================

// IsRaid56Profile reports whether chunkType uses RAID5 or RAID6 parity striping.
func IsRaid56Profile(chunkType uint64) bool {
	p := chunkType & BlockGroupProfileMask
	return p == BlockGroupRAID5 || p == BlockGroupRAID6
}

// Raid56ParityCount returns 1 for RAID5, 2 for RAID6, and 0 for all other profiles.
func Raid56ParityCount(chunkType uint64) int {
	switch chunkType & BlockGroupProfileMask {
	case BlockGroupRAID5:
		return 1
	case BlockGroupRAID6:
		return 2
	default:
		return 0
	}
}

// Raid56DataStripes returns the number of data stripes per Full Stripe for a RAID5/6 chunk.
func Raid56DataStripes(c ChunkItem) (int, error) {
	nrParity := Raid56ParityCount(c.Type)
	if nrParity == 0 {
		return 0, fmt.Errorf("%w: chunk 0x%x is not RAID5/6 (%s)", ErrUnsupportedProfile, c.Logical, BlockGroupFlagsString(c.Type))
	}
	n := len(c.Stripes)
	if n < nrParity+1 {
		return 0, fmt.Errorf("btrfs raid56: invalid chunk 0x%x (%s): num_stripes=%d < minimum %d",
			c.Logical, BlockGroupFlagsString(c.Type), n, nrParity+1)
	}
	nrData := n - nrParity
	if nrParity == 2 && nrData > raid6MaxData {
		return 0, fmt.Errorf("btrfs raid56: RAID6 chunk 0x%x exceeds max %d data stripes (%d)", c.Logical, raid6MaxData, nrData)
	}
	return nrData, nil
}

// Raid56StripeLoc identifies one stripe slot (data, P, or Q) within a Full Stripe.
type Raid56StripeLoc struct {
	Slot      int // 0..nrData-1 for data, nrData for P, nrData+1 for Q
	StripeIdx int // index into chunk.Stripes
	DevID     uint64
	PhysOff   int64 // start of the full stripe_len block on DevID
}

// Raid56FullStripe describes the complete rotated layout of Full Stripe stripeNr in chunk c.
type Raid56FullStripe struct {
	Chunk       ChunkItem
	StripeNr    uint64
	LogicalBase uint64
	StripeLen   uint64
	NrData      int
	NrParity    int
	FullLen     uint64
	Data        []Raid56StripeLoc
	P           Raid56StripeLoc
	Q           Raid56StripeLoc // populated when NrParity == 2
}

// AllSlots returns all nrData + nrParity stripe locations in logical slot order [D_0..D_{k-1}, P (, Q)].
func (fs Raid56FullStripe) AllSlots() []Raid56StripeLoc {
	out := make([]Raid56StripeLoc, 0, fs.NrData+fs.NrParity)
	out = append(out, fs.Data...)
	out = append(out, fs.P)
	if fs.NrParity == 2 {
		out = append(out, fs.Q)
	}
	return out
}

// Raid56Slice represents a contiguous logical sub-range that fits inside a single data slot
// of a single RAID5/6 Full Stripe.
type Raid56Slice struct {
	StripeNr    uint64
	DataSlot    int
	InStripeOff uint64
	Logical     uint64
	BufOff      uint64
	Length      uint64
	Target      PhysTarget
}

// MapRaid56FullStripe maps Full Stripe stripeNr of RAID5/6 chunk c using Linux Btrfs's
// left-asymmetric rotation: rot = stripeNr % numStripes.
func MapRaid56FullStripe(c ChunkItem, stripeNr uint64) (Raid56FullStripe, error) {
	nrData, err := Raid56DataStripes(c)
	if err != nil {
		return Raid56FullStripe{}, err
	}
	nrParity := Raid56ParityCount(c.Type)
	n := uint64(len(c.Stripes))
	sl := c.StripeLen
	if sl == 0 {
		sl = defaultStripe
	}
	fullLen := uint64(nrData) * sl
	rot := stripeNr % n

	dataLocs := make([]Raid56StripeLoc, nrData)
	for j := 0; j < nrData; j++ {
		sIdx := int((rot + uint64(j)) % n)
		st := c.Stripes[sIdx]
		dataLocs[j] = Raid56StripeLoc{
			Slot:      j,
			StripeIdx: sIdx,
			DevID:     st.DevID,
			PhysOff:   int64(st.Offset + stripeNr*sl),
		}
	}
	pIdx := int((rot + uint64(nrData)) % n)
	pSt := c.Stripes[pIdx]
	pLoc := Raid56StripeLoc{
		Slot:      nrData,
		StripeIdx: pIdx,
		DevID:     pSt.DevID,
		PhysOff:   int64(pSt.Offset + stripeNr*sl),
	}
	var qLoc Raid56StripeLoc
	if nrParity == 2 {
		qIdx := int((rot + uint64(nrData) + 1) % n)
		qSt := c.Stripes[qIdx]
		qLoc = Raid56StripeLoc{
			Slot:      nrData + 1,
			StripeIdx: qIdx,
			DevID:     qSt.DevID,
			PhysOff:   int64(qSt.Offset + stripeNr*sl),
		}
	}

	return Raid56FullStripe{
		Chunk:       c,
		StripeNr:    stripeNr,
		LogicalBase: c.Logical + stripeNr*fullLen,
		StripeLen:   sl,
		NrData:      nrData,
		NrParity:    nrParity,
		FullLen:     fullLen,
		Data:        dataLocs,
		P:           pLoc,
		Q:           qLoc,
	}, nil
}

// SplitRaid56Slices splits [logical, logical+length) inside RAID5/6 chunk c into per-data-slot slices.
func SplitRaid56Slices(c ChunkItem, logical, length uint64) ([]Raid56Slice, error) {
	if length == 0 {
		return nil, nil
	}
	if logical < c.Logical || logical+length > c.Logical+c.Length {
		return nil, fmt.Errorf("%w: [0x%x, 0x%x) outside RAID56 chunk [0x%x, 0x%x)",
			ErrUnmappedLogical, logical, logical+length, c.Logical, c.Logical+c.Length)
	}
	nrData, err := Raid56DataStripes(c)
	if err != nil {
		return nil, err
	}
	n := uint64(len(c.Stripes))
	sl := c.StripeLen
	if sl == 0 {
		sl = defaultStripe
	}
	fullLen := uint64(nrData) * sl

	var out []Raid56Slice
	rel := logical - c.Logical
	var bufOff uint64
	rem := length
	for rem > 0 {
		stripeNr := rel / fullLen
		inFull := rel % fullLen
		dataSlot := int(inFull / sl)
		inStripeOff := inFull % sl
		segLen := min(rem, sl-inStripeOff)

		rot := stripeNr % n
		sIdx := int((rot + uint64(dataSlot)) % n)
		st := c.Stripes[sIdx]

		out = append(out, Raid56Slice{
			StripeNr:    stripeNr,
			DataSlot:    dataSlot,
			InStripeOff: inStripeOff,
			Logical:     c.Logical + rel,
			BufOff:      bufOff,
			Length:      segLen,
			Target: PhysTarget{
				DevID:  st.DevID,
				Offset: int64(st.Offset + stripeNr*sl + inStripeOff),
			},
		})
		rel += segLen
		bufOff += segLen
		rem -= segLen
	}
	return out, nil
}

// Raid56FullStripeOverlapsSuperblock reports whether ANY stripe (data, P, or Q) of ANY Full Stripe
// touched by [logical, logical+length) physically overlaps any Btrfs superblock offset.
// This prevents parity writes from ever clobbering backup superblock mirrors (e.g. 64 MiB / 256 GiB).
func Raid56FullStripeOverlapsSuperblock(c ChunkItem, logical, length uint64) bool {
	if length == 0 {
		return false
	}
	nrData, err := Raid56DataStripes(c)
	if err != nil {
		return true
	}
	sl := c.StripeLen
	if sl == 0 {
		sl = defaultStripe
	}
	fullLen := uint64(nrData) * sl
	if logical < c.Logical || logical+length > c.Logical+c.Length {
		return true
	}
	firstFS := (logical - c.Logical) / fullLen
	lastFS := (logical + length - 1 - c.Logical) / fullLen
	for fsNr := firstFS; fsNr <= lastFS; fsNr++ {
		fs, err := MapRaid56FullStripe(c, fsNr)
		if err != nil {
			return true
		}
		// Check ALL data stripes AND P/Q parity stripes across [PhysOff, PhysOff + sl).
		for _, loc := range fs.AllSlots() {
			pStart := loc.PhysOff
			pEnd := pStart + int64(sl)
			for _, sbOff := range SuperblockOffsets {
				sbEnd := sbOff + SuperblockSize
				if pStart < sbEnd && pEnd > sbOff {
					return true
				}
			}
		}
	}
	return false
}

// ============================================================================
// High-Level RAID5/6 Parity Write (Full Stripe Coalescing + Controlled RMW)
// and Parity Read Reconstruction Engine (decoupled from B-tree / tx internals)
// ============================================================================

// Raid56WriteItem represents one logical write range targeting a RAID5/6 chunk.
type Raid56WriteItem struct {
	Logical uint64
	Data    []byte
}

// Raid56WriteOpts configures WriteRaid56Batch.
type Raid56WriteOpts struct {
	// FullZeroInit zero-initializes untouched bytes across the entire [0, stripeLen) Full Stripe
	// and writes ALL data + parity stripes (used by mkfs so stale disk garbage never breaks parity).
	FullZeroInit bool
	// Metrics receives low-overhead atomic Full-Stripe vs RMW counters when non-nil.
	Metrics *Metrics
}

var raid56StripeBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, defaultStripe)
		return &b
	},
}

func getRaid56Buf(size int) (*[]byte, []byte) {
	if size <= int(defaultStripe) {
		p := raid56StripeBufPool.Get().(*[]byte)
		return p, (*p)[:size]
	}
	b := make([]byte, size)
	return nil, b
}

func putRaid56Buf(p *[]byte) {
	if p != nil {
		raid56StripeBufPool.Put(p)
	}
}

type raid56SlotPatch struct {
	off  uint64
	data []byte
}

type raid56FSKey struct {
	chunkLogical uint64
	stripeNr     uint64
}

type raid56FSGroup struct {
	chunk    ChunkItem
	stripeNr uint64
	patches  [][]raid56SlotPatch // indexed by dataSlot (0..nrData-1)
}

// WriteRaid56Batch groups writes by Full Stripe, performing zero-read Full Stripe writes when all
// data slots across [lo, hi) are covered and controlled RMW (including degraded-rw missing-slot
// parity reconstruction prior to overwrite) for partial stripes.
func WriteRaid56Batch(ds *DeviceSet, chunks *ChunkMap, items []Raid56WriteItem, opts Raid56WriteOpts) error {
	if len(items) == 0 {
		return nil
	}

	groupMap := make(map[raid56FSKey]*raid56FSGroup)
	var groupOrder []raid56FSKey

	for _, it := range items {
		if len(it.Data) == 0 {
			continue
		}
		c, err := chunks.FindChunk(it.Logical, uint64(len(it.Data)))
		if err != nil {
			return err
		}
		nrData, err := Raid56DataStripes(c)
		if err != nil {
			return err
		}
		slices, err := SplitRaid56Slices(c, it.Logical, uint64(len(it.Data)))
		if err != nil {
			return err
		}
		for _, sl := range slices {
			k := raid56FSKey{chunkLogical: c.Logical, stripeNr: sl.StripeNr}
			g, ok := groupMap[k]
			if !ok {
				g = &raid56FSGroup{
					chunk:    c,
					stripeNr: sl.StripeNr,
					patches:  make([][]raid56SlotPatch, nrData),
				}
				groupMap[k] = g
				groupOrder = append(groupOrder, k)
			}
			g.patches[sl.DataSlot] = append(g.patches[sl.DataSlot], raid56SlotPatch{
				off:  sl.InStripeOff,
				data: it.Data[sl.BufOff : sl.BufOff+sl.Length],
			})
		}
	}

	// Deterministic stripe write order (sorted by chunk logical, then stripeNr).
	sort.Slice(groupOrder, func(i, j int) bool {
		if groupOrder[i].chunkLogical != groupOrder[j].chunkLogical {
			return groupOrder[i].chunkLogical < groupOrder[j].chunkLogical
		}
		return groupOrder[i].stripeNr < groupOrder[j].stripeNr
	})

	for _, k := range groupOrder {
		if err := writeOneRaid56FullStripe(ds, groupMap[k], opts); err != nil {
			return err
		}
	}
	return nil
}

// isRangeCovered reports whether patches completely cover [lo, hi).
func isRangeCovered(patches []raid56SlotPatch, lo, hi uint64) bool {
	if len(patches) == 0 || hi <= lo {
		return false
	}
	if len(patches) == 1 {
		return patches[0].off <= lo && patches[0].off+uint64(len(patches[0].data)) >= hi
	}
	ivs := make([]interval, len(patches))
	for i, p := range patches {
		ivs[i] = interval{start: p.off, end: p.off + uint64(len(p.data))}
	}
	sort.Slice(ivs, func(i, j int) bool { return ivs[i].start < ivs[j].start })
	cur := lo
	for _, iv := range ivs {
		if iv.end <= cur {
			continue
		}
		if iv.start > cur {
			return false
		}
		cur = iv.end
		if cur >= hi {
			return true
		}
	}
	return cur >= hi
}

func writeOneRaid56FullStripe(ds *DeviceSet, g *raid56FSGroup, opts Raid56WriteOpts) error {
	fs, err := MapRaid56FullStripe(g.chunk, g.stripeNr)
	if err != nil {
		return err
	}
	nrData := fs.NrData
	nrParity := fs.NrParity
	totalSlots := nrData + nrParity

	// Determine bounding sub-stripe interval [lo, hi) touched by incoming patches.
	lo := fs.StripeLen
	hi := uint64(0)
	if opts.FullZeroInit {
		lo = 0
		hi = fs.StripeLen
	} else {
		for j := 0; j < nrData; j++ {
			for _, p := range g.patches[j] {
				if p.off < lo {
					lo = p.off
				}
				if end := p.off + uint64(len(p.data)); end > hi {
					hi = end
				}
			}
		}
	}
	if hi <= lo {
		return nil
	}
	span := int(hi - lo)

	// Check slot coverage and device availability across all nrData + nrParity slots.
	slotCovered := make([]bool, nrData)
	allCovered := true
	for j := 0; j < nrData; j++ {
		if isRangeCovered(g.patches[j], lo, hi) {
			slotCovered[j] = true
		} else {
			allCovered = false
		}
	}

	allLocs := fs.AllSlots()
	slotMissing := make([]bool, totalSlots)
	var missingSlots []int
	for s, loc := range allLocs {
		if !ds.Has(loc.DevID) {
			slotMissing[s] = true
			missingSlots = append(missingSlots, s)
		}
	}
	if len(missingSlots) > 0 {
		if !ds.AllowDegradedWrite {
			return fmt.Errorf("btrfs raid56: missing device devid=%d for %s chunk 0x%x stripe %d",
				allLocs[missingSlots[0]].DevID, BlockGroupFlagsString(fs.Chunk.Type), fs.Chunk.Logical, fs.StripeNr)
		}
		if len(missingSlots) > nrParity {
			return fmt.Errorf("btrfs raid56: chunk 0x%x stripe %d has %d missing slots (exceeds max tolerance %d)",
				fs.Chunk.Logical, fs.StripeNr, len(missingSlots), nrParity)
		}
	}

	// Allocate pooled buffers for the [lo, hi) span of every data slot + P (+ Q).
	poolPtrs := make([]*[]byte, totalSlots)
	defer func() {
		for _, p := range poolPtrs {
			putRaid56Buf(p)
		}
	}()
	dataBufs := make([][]byte, nrData)
	for j := 0; j < nrData; j++ {
		poolPtrs[j], dataBufs[j] = getRaid56Buf(span)
	}
	var pBuf, qBuf []byte
	poolPtrs[nrData], pBuf = getRaid56Buf(span)
	if nrParity == 2 {
		poolPtrs[nrData+1], qBuf = getRaid56Buf(span)
	}

	if allCovered {
		// Full Stripe write fast path: zero disk reads!
		if opts.Metrics != nil {
			opts.Metrics.Raid56FullStripeWrites.Add(1)
		}
		for j := 0; j < nrData; j++ {
			for _, patch := range g.patches[j] {
				copy(dataBufs[j][patch.off-lo:], patch.data)
			}
		}
	} else if opts.FullZeroInit {
		// Fresh Full Stripe zero-init (mkfs): zero untouched bytes and write ALL stripes!
		if opts.Metrics != nil {
			opts.Metrics.Raid56FullStripeWrites.Add(1)
		}
		for j := 0; j < nrData; j++ {
			clear(dataBufs[j])
			for _, patch := range g.patches[j] {
				copy(dataBufs[j][patch.off-lo:], patch.data)
			}
		}
	} else {
		// Controlled RMW path.
		if opts.Metrics != nil {
			opts.Metrics.Raid56RmwWrites.Add(1)
		}

		// Determine if any missing data slot is NOT completely covered by incoming patches.
		// If so, we MUST read ALL present data stripes + present P/Q FIRST to reconstruct the
		// missing slot's pre-write bytes before overlaying the new writes!
		var missingUncoveredData []int
		for j := 0; j < nrData; j++ {
			if slotMissing[j] && !slotCovered[j] {
				missingUncoveredData = append(missingUncoveredData, j)
			}
		}

		if len(missingUncoveredData) > 0 {
			// Read every present data stripe and every present parity stripe for pre-write recovery.
			for j := 0; j < nrData; j++ {
				if slotMissing[j] {
					continue
				}
				dev, err := ds.Get(fs.Data[j].DevID)
				if err != nil {
					return err
				}
				if _, err := dev.ReadAt(dataBufs[j], fs.Data[j].PhysOff+int64(lo)); err != nil {
					return fmt.Errorf("btrfs raid56: degraded RMW read data slot %d devid=%d phys=0x%x: %w",
						j, fs.Data[j].DevID, fs.Data[j].PhysOff+int64(lo), err)
				}
			}
			if !slotMissing[nrData] {
				dev, err := ds.Get(fs.P.DevID)
				if err != nil {
					return err
				}
				if _, err := dev.ReadAt(pBuf, fs.P.PhysOff+int64(lo)); err != nil {
					return fmt.Errorf("btrfs raid56: degraded RMW read P devid=%d phys=0x%x: %w",
						fs.P.DevID, fs.P.PhysOff+int64(lo), err)
				}
			}
			if nrParity == 2 && !slotMissing[nrData+1] {
				dev, err := ds.Get(fs.Q.DevID)
				if err != nil {
					return err
				}
				if _, err := dev.ReadAt(qBuf, fs.Q.PhysOff+int64(lo)); err != nil {
					return fmt.Errorf("btrfs raid56: degraded RMW read Q devid=%d phys=0x%x: %w",
						fs.Q.DevID, fs.Q.PhysOff+int64(lo), err)
				}
			}

			// Reconstruct missing data slot(s) from pre-write healthy stripes + old parity.
			if nrParity == 1 {
				if len(missingSlots) != 1 {
					return fmt.Errorf("btrfs raid56: cannot reconstruct RAID5 RMW with %d missing slots", len(missingSlots))
				}
				m := missingUncoveredData[0]
				if err := RecoverRaid5Single(dataBufs, pBuf, m, dataBufs[m]); err != nil {
					return err
				}
			} else {
				if len(missingSlots) == 1 {
					m := missingSlots[0]
					if err := RecoverRaid6Single(dataBufs, pBuf, qBuf, m, dataBufs[m]); err != nil {
						return err
					}
				} else if len(missingSlots) == 2 {
					fa, fb := missingSlots[0], missingSlots[1]
					var outA, outB []byte
					if fa < nrData {
						outA = dataBufs[fa]
					} else {
						outA = make([]byte, span)
					}
					if fb < nrData {
						outB = dataBufs[fb]
					} else {
						outB = make([]byte, span)
					}
					if err := RecoverRaid6Dual(dataBufs, pBuf, qBuf, fa, fb, outA, outB); err != nil {
						return err
					}
				}
			}
		} else {
			// Healthy (or only parity/covered-data missing): read ONLY uncovered present data slots.
			for j := 0; j < nrData; j++ {
				if slotCovered[j] {
					continue
				}
				dev, err := ds.Get(fs.Data[j].DevID)
				if err != nil {
					return err
				}
				if _, err := dev.ReadAt(dataBufs[j], fs.Data[j].PhysOff+int64(lo)); err != nil {
					return fmt.Errorf("btrfs raid56: RMW read data slot %d devid=%d phys=0x%x: %w",
						j, fs.Data[j].DevID, fs.Data[j].PhysOff+int64(lo), err)
				}
			}
		}

		// Overlay all incoming patches in order onto the reconstructed/read data slots.
		for j := 0; j < nrData; j++ {
			for _, patch := range g.patches[j] {
				copy(dataBufs[j][patch.off-lo:], patch.data)
			}
		}
	}

	// Recompute new parity P (and Q for RAID6).
	if nrParity == 1 {
		if err := GenRaid5Parity(dataBufs, pBuf); err != nil {
			return err
		}
	} else {
		if err := GenRaid6Parity(dataBufs, pBuf, qBuf); err != nil {
			return err
		}
	}

	// Write dirty data slots (or ALL data slots when FullZeroInit) + parity P (+ Q).
	for j := 0; j < nrData; j++ {
		if slotMissing[j] {
			continue
		}
		if opts.FullZeroInit {
			dev, err := ds.Get(fs.Data[j].DevID)
			if err != nil {
				return err
			}
			if _, err := dev.WriteAt(dataBufs[j], fs.Data[j].PhysOff+int64(lo)); err != nil {
				return fmt.Errorf("btrfs raid56: write data slot %d devid=%d phys=0x%x: %w",
					j, fs.Data[j].DevID, fs.Data[j].PhysOff+int64(lo), err)
			}
			continue
		}
		if len(g.patches[j]) == 0 {
			continue
		}
		dev, err := ds.Get(fs.Data[j].DevID)
		if err != nil {
			return err
		}
		if slotCovered[j] {
			if _, err := dev.WriteAt(dataBufs[j], fs.Data[j].PhysOff+int64(lo)); err != nil {
				return fmt.Errorf("btrfs raid56: write data slot %d devid=%d phys=0x%x: %w",
					j, fs.Data[j].DevID, fs.Data[j].PhysOff+int64(lo), err)
			}
		} else {
			for _, patch := range g.patches[j] {
				if _, err := dev.WriteAt(patch.data, fs.Data[j].PhysOff+int64(patch.off)); err != nil {
					return fmt.Errorf("btrfs raid56: write data slot %d devid=%d phys=0x%x: %w",
						j, fs.Data[j].DevID, fs.Data[j].PhysOff+int64(patch.off), err)
				}
			}
		}
	}

	if !slotMissing[nrData] {
		dev, err := ds.Get(fs.P.DevID)
		if err != nil {
			return err
		}
		if _, err := dev.WriteAt(pBuf, fs.P.PhysOff+int64(lo)); err != nil {
			return fmt.Errorf("btrfs raid56: write P devid=%d phys=0x%x: %w",
				fs.P.DevID, fs.P.PhysOff+int64(lo), err)
		}
	}
	if nrParity == 2 && !slotMissing[nrData+1] {
		dev, err := ds.Get(fs.Q.DevID)
		if err != nil {
			return err
		}
		if _, err := dev.WriteAt(qBuf, fs.Q.PhysOff+int64(lo)); err != nil {
			return fmt.Errorf("btrfs raid56: write Q devid=%d phys=0x%x: %w",
				fs.Q.DevID, fs.Q.PhysOff+int64(lo), err)
		}
	}

	return nil
}

// recoverRaid56Unit recovers a single aligned unit [inStripeOff, inStripeOff+unitLen) of targetSlot
// inside Full Stripe fs. validate may be nil (unchecksummed NODATASUM degraded read) or non-nil
// (checksummed data sector or metadata tree block). extraOtherVerify is optional and used when trying
// silent Data+Data dual-corruption pairs in RAID6.
func recoverRaid56Unit(
	ds *DeviceSet,
	fs Raid56FullStripe,
	targetSlot int,
	inStripeOff uint64,
	unitLen int,
	validate func([]byte) error,
	extraOtherVerify func(otherSlot int, cand []byte) (checked bool, ok bool),
	out []byte,
) error {
	nrData := fs.NrData
	nrParity := fs.NrParity
	slotP := nrData
	slotQ := nrData + 1
	totalSlots := nrData + nrParity

	dataBufs := make([][]byte, nrData)
	var pBuf, qBuf []byte
	ioFailed := make([]bool, totalSlots)
	ioFailed[targetSlot] = true // targetSlot already failed direct read or validation

	// Read all other stripes at [inStripeOff, inStripeOff+unitLen).
	for j := 0; j < nrData; j++ {
		if j == targetSlot {
			continue
		}
		dev, err := ds.Get(fs.Data[j].DevID)
		if err != nil {
			ioFailed[j] = true
			continue
		}
		b := make([]byte, unitLen)
		if _, err := dev.ReadAt(b, fs.Data[j].PhysOff+int64(inStripeOff)); err != nil {
			ioFailed[j] = true
			continue
		}
		dataBufs[j] = b
	}
	if dev, err := ds.Get(fs.P.DevID); err == nil {
		b := make([]byte, unitLen)
		if _, err := dev.ReadAt(b, fs.P.PhysOff+int64(inStripeOff)); err == nil {
			pBuf = b
		} else {
			ioFailed[slotP] = true
		}
	} else {
		ioFailed[slotP] = true
	}
	if nrParity == 2 {
		if dev, err := ds.Get(fs.Q.DevID); err == nil {
			b := make([]byte, unitLen)
			if _, err := dev.ReadAt(b, fs.Q.PhysOff+int64(inStripeOff)); err == nil {
				qBuf = b
			} else {
				ioFailed[slotQ] = true
			}
		} else {
			ioFailed[slotQ] = true
		}
	}

	var failedSlots []int
	for s := 0; s < totalSlots; s++ {
		if ioFailed[s] {
			failedSlots = append(failedSlots, s)
		}
	}
	if len(failedSlots) > nrParity {
		return fmt.Errorf("btrfs raid56: %d failed slots in chunk 0x%x stripe %d exceeds %s tolerance (%d)",
			len(failedSlots), fs.Chunk.Logical, fs.StripeNr, BlockGroupFlagsString(fs.Chunk.Type), nrParity)
	}

	cand := make([]byte, unitLen)

	// RAID5: exactly 1 failed slot (targetSlot).
	if nrParity == 1 {
		if err := RecoverRaid5Single(dataBufs, pBuf, targetSlot, cand); err != nil {
			return err
		}
		if validate != nil {
			if err := validate(cand); err != nil {
				return fmt.Errorf("btrfs raid56: RAID5 rebuilt block failed validation: %w", err)
			}
		}
		copy(out, cand)
		return nil
	}

	// RAID6: 2 known failed slots (targetSlot + 1 other missing/IO-error slot).
	if len(failedSlots) == 2 {
		fa, fb := failedSlots[0], failedSlots[1]
		outA := make([]byte, unitLen)
		outB := make([]byte, unitLen)
		if err := RecoverRaid6Dual(dataBufs, pBuf, qBuf, fa, fb, outA, outB); err != nil {
			return err
		}
		targetCand := outA
		if fb == targetSlot {
			targetCand = outB
		}
		if validate != nil {
			if err := validate(targetCand); err != nil {
				return fmt.Errorf("btrfs raid56: RAID6 dual-rebuilt block failed validation: %w", err)
			}
		}
		copy(out, targetCand)
		return nil
	}

	// RAID6: 1 known failed slot (targetSlot); all other stripes + P + Q read without I/O error.
	// Step 1: Try fast P-based recovery.
	var lastErr error
	if err := RecoverRaid6Single(dataBufs, pBuf, qBuf, targetSlot, cand); err == nil {
		if validate == nil {
			copy(out, cand)
			return nil
		}
		if verr := validate(cand); verr == nil {
			copy(out, cand)
			return nil
		} else {
			lastErr = verr
		}
	} else {
		lastErr = err
	}

	// Without validate, we cannot detect silent second-slot corruption.
	if validate == nil {
		return lastErr
	}

	// Step 2: Try Q-only recovery (handles silent Data(target) + silent P dual corruption!).
	if qBuf != nil {
		if err := RecoverRaid6DataFromQ(dataBufs, qBuf, targetSlot, cand); err == nil {
			if verr := validate(cand); verr == nil {
				copy(out, cand)
				return nil
			} else {
				lastErr = verr
			}
		}
	}

	// Step 3: Try dual erasure (targetSlot + each other data slot) for silent Data+Data dual corruption!
	if pBuf != nil && qBuf != nil {
		outA := make([]byte, unitLen)
		outB := make([]byte, unitLen)
		var fallbackCand []byte
		for other := 0; other < nrData; other++ {
			if other == targetSlot {
				continue
			}
			fa, fb := targetSlot, other
			if fa > fb {
				fa, fb = fb, fa
			}
			if err := RecoverRaid6Dual(dataBufs, pBuf, qBuf, fa, fb, outA, outB); err != nil {
				continue
			}
			targetCand, otherCand := outA, outB
			if fb == targetSlot {
				targetCand, otherCand = outB, outA
			}
			if verr := validate(targetCand); verr == nil {
				if extraOtherVerify == nil {
					copy(out, targetCand)
					return nil
				}
				if checked, ok := extraOtherVerify(other, otherCand); checked {
					if ok {
						copy(out, targetCand)
						return nil
					}
					continue
				}
				if fallbackCand == nil {
					fallbackCand = append([]byte(nil), targetCand...)
				}
			}
		}
		if fallbackCand != nil {
			copy(out, fallbackCand)
			return nil
		}
	}

	if lastErr != nil {
		return fmt.Errorf("btrfs raid56: RAID6 recovery failed validation: %w", lastErr)
	}
	return fmt.Errorf("btrfs raid56: RAID6 recovery failed for chunk 0x%x stripe %d slot %d", fs.Chunk.Logical, fs.StripeNr, targetSlot)
}

// ReadRaid56Block reads len(buf) bytes from a RAID5/6 chunk with fast direct data-stripe read,
// falling back to live RAID5/6 parity reconstruction (and optional RW self-healing) on missing
// device, I/O error, or validate failure.
func ReadRaid56Block(
	ds *DeviceSet,
	c ChunkItem,
	logical uint64,
	buf []byte,
	validate func([]byte) error,
	heal bool,
	metrics *Metrics,
) error {
	if len(buf) == 0 {
		return nil
	}
	slices, err := SplitRaid56Slices(c, logical, uint64(len(buf)))
	if err != nil {
		return err
	}

	// Common atomic block case (every B-tree node <= 64 KiB fits in a single slice!).
	if len(slices) == 1 {
		sl := slices[0]
		var directErr error
		if dev, err := ds.Get(sl.Target.DevID); err == nil {
			if _, rerr := dev.ReadAt(buf, sl.Target.Offset); rerr == nil {
				if validate == nil {
					return nil
				}
				if verr := validate(buf); verr == nil {
					return nil
				} else {
					directErr = verr
				}
			} else {
				directErr = rerr
			}
		} else {
			directErr = err
		}

		// Reconstruct via RAID5/6 parity!
		fs, err := MapRaid56FullStripe(c, sl.StripeNr)
		if err != nil {
			return err
		}
		if err := recoverRaid56Unit(ds, fs, sl.DataSlot, sl.InStripeOff, len(buf), validate, nil, buf); err != nil {
			if directErr != nil {
				return fmt.Errorf("%w (direct read: %v)", err, directErr)
			}
			return err
		}
		if metrics != nil {
			metrics.Raid56ReadRebuilds.Add(1)
		}
		if heal {
			healTargets(ds, []PhysTarget{sl.Target}, buf)
		}
		return nil
	}

	// Multi-slice read (e.g. unchecksummed NODATASUM extent spanning multiple stripes/full stripes).
	for _, sl := range slices {
		dst := buf[sl.BufOff : sl.BufOff+sl.Length]
		if dev, err := ds.Get(sl.Target.DevID); err == nil {
			if _, rerr := dev.ReadAt(dst, sl.Target.Offset); rerr == nil {
				continue
			}
		}
		fs, err := MapRaid56FullStripe(c, sl.StripeNr)
		if err != nil {
			return err
		}
		if err := recoverRaid56Unit(ds, fs, sl.DataSlot, sl.InStripeOff, int(sl.Length), nil, nil, dst); err != nil {
			return err
		}
		if metrics != nil {
			metrics.Raid56ReadRebuilds.Add(1)
		}
	}
	if validate != nil {
		return validate(buf)
	}
	return nil
}

// ReadRaid56DataVerified reads a checksummed data extent from a RAID5/6 chunk with fast direct
// slice reads and per-sector RAID5/6 single/dual parity reconstruction + optional RW self-healing.
func ReadRaid56DataVerified(
	ds *DeviceSet,
	c ChunkItem,
	logical uint64,
	buf []byte,
	csumType uint16,
	expectedCsums []byte,
	csumSz int,
	sectorSize uint64,
	heal bool,
	metrics *Metrics,
	extraLogicalVerify func(otherLogical uint64, cand []byte) (checked bool, ok bool),
) error {
	if len(buf) == 0 {
		return nil
	}
	slices, err := SplitRaid56Slices(c, logical, uint64(len(buf)))
	if err != nil {
		return err
	}

	healedDevs := make(map[uint64]struct{})

	for _, sl := range slices {
		dst := buf[sl.BufOff : sl.BufOff+sl.Length]
		directReadOK := false
		if dev, err := ds.Get(sl.Target.DevID); err == nil {
			if _, rerr := dev.ReadAt(dst, sl.Target.Offset); rerr == nil {
				directReadOK = true
			}
		}
		if directReadOK {
			if err := verifySectorCsums(csumType, dst, sl.BufOff, expectedCsums, csumSz, sectorSize); err == nil {
				continue
			}
		}

		// At least one sector in this slice failed (missing device, I/O error, or checksum mismatch).
		fs, err := MapRaid56FullStripe(c, sl.StripeNr)
		if err != nil {
			return err
		}

		for off := uint64(0); off < sl.Length; off += sectorSize {
			sLen := min(sectorSize, sl.Length-off)
			secIdx := int((sl.BufOff + off) / sectorSize)
			exp := expectedCsums[secIdx*csumSz : (secIdx+1)*csumSz]
			secDst := dst[off : off+sLen]

			if directReadOK {
				if VerifyCsum(csumType, secDst, exp) == nil {
					continue
				}
			}

			inStripeSecOff := sl.InStripeOff + off
			var otherVerifier func(otherSlot int, cand []byte) (bool, bool)
			if extraLogicalVerify != nil {
				otherVerifier = func(otherSlot int, cand []byte) (bool, bool) {
					otherLogical := fs.LogicalBase + uint64(otherSlot)*fs.StripeLen + inStripeSecOff
					return extraLogicalVerify(otherLogical, cand)
				}
			}
			err := recoverRaid56Unit(
				ds, fs, sl.DataSlot, inStripeSecOff, int(sLen),
				func(cand []byte) error { return VerifyCsum(csumType, cand, exp) },
				otherVerifier,
				secDst,
			)
			if err != nil {
				return fmt.Errorf("btrfs raid56: data sector 0x%x recovery failed: %w", sl.Logical+off, err)
			}
			if metrics != nil {
				metrics.Raid56ReadRebuilds.Add(1)
			}
			if heal {
				if bdev, derr := ds.Get(sl.Target.DevID); derr == nil && !bdev.ReadOnly() {
					if _, werr := bdev.WriteAt(secDst, sl.Target.Offset+int64(off)); werr == nil {
						healedDevs[sl.Target.DevID] = struct{}{}
					}
				}
			}
		}
	}

	if heal && len(healedDevs) > 0 {
		for devID := range healedDevs {
			if dev, err := ds.Get(devID); err == nil {
				_ = dev.Sync()
			}
		}
	}
	return nil
}
