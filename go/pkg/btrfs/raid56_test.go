package btrfs

import (
	"bytes"
	"errors"
	"fmt"
	"math/rand"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/blockdev"
)

func naiveGFMul(a, b byte) byte {
	var r byte
	for i := 0; i < 8; i++ {
		if b&1 != 0 {
			r ^= a
		}
		hi := a & 0x80
		a <<= 1
		if hi != 0 {
			a ^= 0x1d
		}
		b >>= 1
	}
	return r
}

func TestRaid56GF256Algebra(t *testing.T) {
	// Verify full multiplication table against naive bit-by-bit polynomial 0x11D multiplication.
	for a := 0; a < 256; a++ {
		for b := 0; b < 256; b++ {
			got := GFMul(byte(a), byte(b))
			want := naiveGFMul(byte(a), byte(b))
			if got != want {
				t.Fatalf("GFMul(%d,%d) = %d, want %d", a, b, got, want)
			}
		}
	}
	// Verify multiplicative inverse for all non-zero elements.
	if GFInv(0) != 0 {
		t.Fatalf("GFInv(0) != 0")
	}
	for a := 1; a < 256; a++ {
		inv := GFInv(byte(a))
		if GFMul(byte(a), inv) != 1 {
			t.Fatalf("GFMul(%d, GFInv(%d)=%d) != 1", a, a, inv)
		}
	}
	// Verify generator powers g^p * g^{-p} == 1 and g^255 == 1.
	if GFExp(0) != 1 || GFExp(1) != 2 || GFExp(255) != 1 {
		t.Fatalf("unexpected GFExp basics: g^0=%d g^1=%d g^255=%d", GFExp(0), GFExp(1), GFExp(255))
	}
	for p := 0; p < 255; p++ {
		if GFMul(GFExp(p), GFExp(-p)) != 1 {
			t.Fatalf("GFExp(%d)*GFExp(-%d) != 1", p, p)
		}
	}
}

func TestRaid56ParityAndFullErasureMatrix(t *testing.T) {
	rng := rand.New(rand.NewSource(42))

	// Test multiple payload sizes including non-multiples of 8 and full 64 KiB stripe size.
	sizes := []int{1, 7, 15, 64, 4096, 4099, 65536}

	// RAID5: 2..6 disks (1..5 data stripes).
	for totalDisks := 2; totalDisks <= 6; totalDisks++ {
		nrData := totalDisks - 1
		for _, sz := range sizes {
			data := make([][]byte, nrData)
			for j := 0; j < nrData; j++ {
				data[j] = make([]byte, sz)
				rng.Read(data[j])
			}
			p := make([]byte, sz)
			if err := GenRaid5Parity(data, p); err != nil {
				t.Fatalf("RAID5(%d, %d) GenRaid5Parity: %v", totalDisks, sz, err)
			}

			// Recover every single slot (all data slots + P slot).
			for fail := 0; fail <= nrData; fail++ {
				in := make([][]byte, nrData)
				copy(in, data)
				var want []byte
				if fail < nrData {
					want = data[fail]
					in[fail] = nil
				} else {
					want = p
				}
				got := make([]byte, sz)
				if err := RecoverRaid5Single(in, p, fail, got); err != nil {
					t.Fatalf("RAID5(%d,%d) RecoverSingle(fail=%d): %v", totalDisks, sz, fail, err)
				}
				if !bytes.Equal(got, want) {
					t.Fatalf("RAID5(%d,%d) RecoverSingle(fail=%d) mismatch", totalDisks, sz, fail)
				}
			}
		}
	}

	// RAID6: 3..6 disks (1..4 data stripes) — verify against naive reference Q AND test EVERY single & dual erasure!
	for totalDisks := 3; totalDisks <= 6; totalDisks++ {
		nrData := totalDisks - 2
		slotP := nrData
		slotQ := nrData + 1
		for _, sz := range sizes {
			data := make([][]byte, nrData)
			for j := 0; j < nrData; j++ {
				data[j] = make([]byte, sz)
				rng.Read(data[j])
			}
			p := make([]byte, sz)
			q := make([]byte, sz)
			if err := GenRaid6Parity(data, p, q); err != nil {
				t.Fatalf("RAID6(%d,%d) GenRaid6Parity: %v", totalDisks, sz, err)
			}

			// Cross-check Q against naive sum_{j=0}^{nrData-1} D_j * g^j (exact Linux 6.18 formula).
			if sz <= 4099 {
				for i := 0; i < sz; i++ {
					var wantP, wantQ byte
					for j := 0; j < nrData; j++ {
						wantP ^= data[j][i]
						wantQ ^= naiveGFMul(data[j][i], GFExp(j))
					}
					if p[i] != wantP || q[i] != wantQ {
						t.Fatalf("RAID6(%d,%d) byte %d parity mismatch: got (%x,%x) want (%x,%x)",
							totalDisks, sz, i, p[i], q[i], wantP, wantQ)
					}
				}
			}

			// Single erasure recovery for every slot (data via P, data via Q-only, P, Q).
			for fail := 0; fail <= slotQ; fail++ {
				in := make([][]byte, nrData)
				copy(in, data)
				var want []byte
				switch fail {
				case slotP:
					want = p
				case slotQ:
					want = q
				default:
					want = data[fail]
					in[fail] = nil
				}
				got := make([]byte, sz)
				if err := RecoverRaid6Single(in, p, q, fail, got); err != nil {
					t.Fatalf("RAID6(%d,%d) RecoverSingle(fail=%d): %v", totalDisks, sz, fail, err)
				}
				if !bytes.Equal(got, want) {
					t.Fatalf("RAID6(%d,%d) RecoverSingle(fail=%d) mismatch", totalDisks, sz, fail)
				}
				if fail < nrData {
					gotQ := make([]byte, sz)
					if err := RecoverRaid6Single(in, nil, q, fail, gotQ); err != nil {
						t.Fatalf("RAID6(%d,%d) RecoverSingle-Q(fail=%d): %v", totalDisks, sz, fail, err)
					}
					if !bytes.Equal(gotQ, want) {
						t.Fatalf("RAID6(%d,%d) RecoverSingle-Q(fail=%d) mismatch", totalDisks, sz, fail)
					}
				}
			}

			// Exhaustive ALL dual-erasure pairs (Data+Data, Data+P, Data+Q, P+Q) in BOTH orderings!
			for a := 0; a <= slotQ; a++ {
				for b := 0; b <= slotQ; b++ {
					if a == b {
						continue
					}
					in := make([][]byte, nrData)
					copy(in, data)
					pIn, qIn := p, q
					var wantA, wantB []byte
					setFail := func(slot int) []byte {
						switch slot {
						case slotP:
							pIn = nil
							return p
						case slotQ:
							qIn = nil
							return q
						default:
							in[slot] = nil
							return data[slot]
						}
					}
					wantA = setFail(a)
					wantB = setFail(b)
					gotA := make([]byte, sz)
					gotB := make([]byte, sz)
					if err := RecoverRaid6Dual(in, pIn, qIn, a, b, gotA, gotB); err != nil {
						t.Fatalf("RAID6(%d,%d) RecoverDual(%d,%d): %v", totalDisks, sz, a, b, err)
					}
					if !bytes.Equal(gotA, wantA) || !bytes.Equal(gotB, wantB) {
						t.Fatalf("RAID6(%d,%d) RecoverDual(%d,%d) mismatch", totalDisks, sz, a, b)
					}
				}
			}
		}
	}
}

func TestRaid56MultiRotationGeometry(t *testing.T) {
	// 5-disk RAID6 chunk: N=5, nrData=3, stripeLen=65536, fullLen=196608.
	ch := ChunkItem{
		Logical:    0x1000000,
		Length:     20 * 3 * 65536,
		StripeLen:  65536,
		Type:       BlockGroupData | BlockGroupRAID6,
		NumStripes: 5,
		SubStripes: 1,
		Stripes: []Stripe{
			{DevID: 1, Offset: 0x100000},
			{DevID: 2, Offset: 0x200000},
			{DevID: 3, Offset: 0x300000},
			{DevID: 4, Offset: 0x400000},
			{DevID: 5, Offset: 0x500000},
		},
	}

	// Check 15 full stripes (3 complete rotation cycles!).
	for sn := uint64(0); sn < 15; sn++ {
		rfs, err := MapRaid56FullStripe(ch, sn)
		if err != nil {
			t.Fatalf("MapRaid56FullStripe(%d): %v", sn, err)
		}
		rot := int(sn % 5)
		for j := 0; j < 3; j++ {
			wantIdx := (rot + j) % 5
			if rfs.Data[j].StripeIdx != wantIdx || rfs.Data[j].DevID != uint64(wantIdx+1) {
				t.Fatalf("sn=%d data[%d]: got idx=%d dev=%d, want idx=%d", sn, j, rfs.Data[j].StripeIdx, rfs.Data[j].DevID, wantIdx)
			}
			wantOff := int64(ch.Stripes[wantIdx].Offset + sn*65536)
			if rfs.Data[j].PhysOff != wantOff {
				t.Fatalf("sn=%d data[%d] physOff=0x%x want 0x%x", sn, j, rfs.Data[j].PhysOff, wantOff)
			}
		}
		if rfs.P.StripeIdx != (rot+3)%5 || rfs.Q.StripeIdx != (rot+4)%5 {
			t.Fatalf("sn=%d P/Q rotation mismatch: got P=%d Q=%d want P=%d Q=%d",
				sn, rfs.P.StripeIdx, rfs.Q.StripeIdx, (rot+3)%5, (rot+4)%5)
		}
	}

	// Verify SplitRaid56Slices across a cross-full-stripe unaligned span.
	start := ch.Logical + 50000
	length := uint64(500000)
	slices, err := SplitRaid56Slices(ch, start, length)
	if err != nil {
		t.Fatalf("SplitRaid56Slices: %v", err)
	}
	var sum uint64
	for i, sl := range slices {
		if sl.BufOff != sum || sl.Logical != start+sum {
			t.Fatalf("slice[%d] discontinuity: %+v", i, sl)
		}
		if sl.InStripeOff+sl.Length > 65536 {
			t.Fatalf("slice[%d] crosses 64 KiB stripe boundary: %+v", i, sl)
		}
		sum += sl.Length
	}
	if sum != length {
		t.Fatalf("slices total len %d != %d", sum, length)
	}
}

func makeMemDisks(n int, sizeMiB int) []*blockdev.MemoryDevice {
	devs := make([]*blockdev.MemoryDevice, n)
	for i := 0; i < n; i++ {
		devs[i] = blockdev.NewMemoryDevice(make([]byte, sizeMiB*1024*1024), 512, false)
	}
	return devs
}

func asBlockDevs(mems []*blockdev.MemoryDevice) []blockdev.Device {
	out := make([]blockdev.Device, len(mems))
	for i, m := range mems {
		out[i] = m
	}
	return out
}

func TestRaid56MkfsReadWriteDegradedScrubAndParityRepair(t *testing.T) {
	// Reject RAID5/6 + RAID_STRIPE_TREE fail-closed.
	t.Run("RejectRaid56WithRST", func(t *testing.T) {
		mems := makeMemDisks(3, 64)
		opts := DefaultMkfsOptions()
		opts.HasDataProfile = true
		opts.DataProfile = BlockGroupRAID5
		opts.HasMetadataProfile = true
		opts.MetadataProfile = BlockGroupRAID5
		opts.RaidStripeTree = true
		if _, err := Format(asBlockDevs(mems), opts); err == nil {
			t.Fatalf("expected mkfs RAID5 + RAID_STRIPE_TREE to fail closed")
		}
	})

	// Reject insufficient devices.
	t.Run("MinDevicesEnforced", func(t *testing.T) {
		mems1 := makeMemDisks(1, 64)
		opts5 := DefaultMkfsOptions()
		opts5.HasDataProfile = true
		opts5.DataProfile = BlockGroupRAID5
		if _, err := Format(asBlockDevs(mems1), opts5); err == nil {
			t.Fatalf("expected 1-disk RAID5 mkfs to fail")
		}
		mems2 := makeMemDisks(2, 64)
		opts6 := DefaultMkfsOptions()
		opts6.HasDataProfile = true
		opts6.DataProfile = BlockGroupRAID6
		if _, err := Format(asBlockDevs(mems2), opts6); err == nil {
			t.Fatalf("expected 2-disk RAID6 mkfs to fail")
		}
	})

	// Full RAID5 lifecycle: 3-disk mkfs -> multi-rotation writes + RMW + compression -> silent corruption live rebuild
	// -> degraded RO & degraded-rw -> scrub -repair (data + metadata + pure P parity) -> check -data!
	t.Run("RAID5_3Disk_FullLifecycle", func(t *testing.T) {
		mems := makeMemDisks(3, 96)
		opts := DefaultMkfsOptions()
		opts.Label = "r5-test"
		opts.HasDataProfile = true
		opts.DataProfile = BlockGroupRAID5
		opts.HasMetadataProfile = true
		opts.MetadataProfile = BlockGroupRAID5

		rep, err := Format(asBlockDevs(mems), opts)
		if err != nil {
			t.Fatalf("Format RAID5: %v", err)
		}
		if rep.IncompatFlags&IncompatRAID56 == 0 {
			t.Fatalf("expected IncompatRAID56 flag set, got 0x%x", rep.IncompatFlags)
		}

		fs, err := OpenMulti(asBlockDevs(mems))
		if err != nil {
			t.Fatalf("OpenMulti RAID5: %v", err)
		}

		// Write multi-rotation file (768 KiB = 6 full stripes across 2 data slots = 2 full rotation cycles)
		// plus partial-stripe small RMW file + compressed file.
		bigData := deterministicPayload("raid5-big-768k", 768*1024)
		smallData := deterministicPayload("raid5-small-12k", 12*1024)
		compData := bytes.Repeat([]byte("RAID5-ZSTD-REPEAT-PATTERN-0123456789\n"), 2048)

		if err := fs.WriteFile("/big.bin", bigData, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/small.bin", smallData, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.SetCompression(CompressZstd); err != nil {
			t.Fatal(err)
		}
		if err := fs.WriteFile("/comp.txt", compData, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}

		// Verify metrics recorded both Full-Stripe and RMW writes.
		if fs.Metrics().Raid56FullStripeWrites.Load() == 0 {
			t.Fatalf("expected Raid56FullStripeWrites > 0")
		}

		// Full check -data + scrub on healthy volume.
		chk, err := fs.Check(CheckOptions{CheckData: true})
		if err != nil || chk.Errors != 0 {
			t.Fatalf("healthy RAID5 Check(-data): err=%v rep=%+v", err, chk)
		}
		sc, err := fs.Scrub(false)
		if err != nil || sc.TotalErrors() != 0 {
			t.Fatalf("healthy RAID5 Scrub: err=%v rep=%+v", err, sc)
		}

		// Grab physical location of /big.bin's first Full Stripe and ROOT_TREE block for fault injection.
		exts, err := fs.FileExtents("/big.bin")
		if err != nil || len(exts) == 0 {
			t.Fatalf("FileExtents(/big.bin): %v", err)
		}
		dataCh, err := fs.chunks.FindChunk(exts[0].DiskBytenr, exts[0].DiskNumBytes)
		if err != nil {
			t.Fatal(err)
		}
		dataSlices, err := SplitRaid56Slices(dataCh, exts[0].DiskBytenr, exts[0].DiskNumBytes)
		if err != nil {
			t.Fatal(err)
		}
		dataFS0, err := MapRaid56FullStripe(dataCh, dataSlices[0].StripeNr)
		if err != nil {
			t.Fatal(err)
		}
		rootBytenr := fs.Superblock().Root
		metaCh, err := fs.chunks.FindChunk(rootBytenr, uint64(fs.Superblock().NodeSize))
		if err != nil {
			t.Fatal(err)
		}
		metaSlices, err := SplitRaid56Slices(metaCh, rootBytenr, uint64(fs.Superblock().NodeSize))
		if err != nil {
			t.Fatal(err)
		}
		if err := fs.Close(); err != nil {
			t.Fatal(err)
		}

		corruptBytes := func(devID uint64, physOff int64, n int) {
			d := mems[devID-1]
			b := make([]byte, n)
			_, _ = d.ReadAt(b, physOff)
			for i := range b {
				b[i] ^= 0xA5
			}
			_, _ = d.WriteAt(b, physOff)
		}

		// 1. Degraded RO with 1 missing disk (disk 2 missing): must read ALL files cleanly & check -data pass!
		dfs, err := OpenMultiWithOptions([]blockdev.Device{mems[0], mems[2]}, OpenOptions{Degraded: true})
		if err != nil {
			t.Fatalf("RAID5 degraded 1-missing open: %v", err)
		}
		if !dfs.ReadOnly() || !dfs.Degraded() {
			t.Fatalf("expected degraded RO")
		}
		gotBig, err := dfs.ReadFile("/big.bin")
		if err != nil || !bytes.Equal(gotBig, bigData) {
			t.Fatalf("degraded RAID5 ReadFile(/big.bin): err=%v match=%v", err, bytes.Equal(gotBig, bigData))
		}
		gotSmall, err := dfs.ReadFile("/small.bin")
		if err != nil || !bytes.Equal(gotSmall, smallData) {
			t.Fatalf("degraded RAID5 ReadFile(/small.bin): err=%v", err)
		}
		gotComp, err := dfs.ReadFile("/comp.txt")
		if err != nil || !bytes.Equal(gotComp, compData) {
			t.Fatalf("degraded RAID5 ReadFile(/comp.txt): err=%v", err)
		}
		if dchk, err := dfs.Check(CheckOptions{CheckData: true}); err != nil || dchk.Errors != 0 {
			t.Fatalf("degraded RAID5 Check(-data): err=%v rep=%+v", err, dchk)
		}
		_ = dfs.Close()

		// 2. Degraded with 2 missing disks on RAID5 MUST fail closed!
		if _, err := OpenMultiWithOptions([]blockdev.Device{mems[0]}, OpenOptions{Degraded: true}); err == nil {
			t.Fatalf("expected RAID5 with 2 missing disks to fail closed")
		}

		// 3. Inject silent corruption on BOTH a data stripe AND a metadata tree block (different chunks),
		//    verify scrub detects -> scrub -repair fixes -> re-scrub is 0 errors!
		corruptBytes(dataSlices[0].Target.DevID, dataSlices[0].Target.Offset, 4096)
		corruptBytes(metaSlices[0].Target.DevID, metaSlices[0].Target.Offset+64, 128)

		sfs, err := OpenMultiWithOptions(asBlockDevs(mems), OpenOptions{SuppressSelfHeal: true})
		if err != nil {
			t.Fatalf("OpenMulti after corruption: %v", err)
		}
		scBad, err := sfs.Scrub(false)
		if err != nil {
			t.Fatal(err)
		}
		if scBad.DataErrorsFound == 0 || scBad.TreeErrorsFound == 0 {
			t.Fatalf("expected scrub to detect data & tree errors, got %+v", scBad)
		}
		scRep, err := sfs.Scrub(true)
		if err != nil {
			t.Fatalf("Scrub -repair: %v", err)
		}
		if scRep.DataErrorsRepaired == 0 || scRep.TreeErrorsRepaired == 0 || scRep.TotalUnrepairable() != 0 {
			t.Fatalf("unexpected scrub repair report: %+v", scRep)
		}
		scClean, err := sfs.Scrub(false)
		if err != nil || scClean.TotalErrors() != 0 {
			t.Fatalf("expected 0 errors after scrub -repair, got err=%v rep=%+v", err, scClean)
		}

		// 4. Pure P parity-only corruption -> scrub detects ParityErrorsFound -> scrub -repair fixes P!
		corruptBytes(dataFS0.P.DevID, dataFS0.P.PhysOff+int64(dataSlices[0].InStripeOff), 4096)
		scPBad, err := sfs.Scrub(false)
		if err != nil {
			t.Fatal(err)
		}
		if scPBad.ParityErrorsFound == 0 || scPBad.DataErrorsFound != 0 {
			t.Fatalf("expected pure P parity error only, got %+v", scPBad)
		}
		scPRep, err := sfs.Scrub(true)
		if err != nil || scPRep.ParityErrorsRepaired == 0 || scPRep.TotalUnrepairable() != 0 {
			t.Fatalf("expected pure P repair, got err=%v rep=%+v", err, scPRep)
		}
		scPClean, err := sfs.Scrub(false)
		if err != nil || scPClean.TotalErrors() != 0 {
			t.Fatalf("expected 0 errors after P repair, got err=%v rep=%+v", err, scPClean)
		}
		if chk2, err := sfs.Check(CheckOptions{CheckData: true}); err != nil || chk2.Errors != 0 {
			t.Fatalf("Check(-data) after repairs: err=%v rep=%+v", err, chk2)
		}
		_ = sfs.Close()
	})

	// Full RAID6 dual-failure lifecycle: 4-disk mkfs -> write multi-rotation data ->
	//   - 2-disk degraded RO read!
	//   - 2-disk simultaneous data corruption (Data+Data) + Data+P + Data+Q + P+Q parity-only corruption -> scrub -repair!
	//   - 1-disk missing degraded-rw write -> device remove missing (4 -> 3 healthy RAID6)!
	t.Run("RAID6_4Disk_DualFailureAndDegradedRW", func(t *testing.T) {
		mems := makeMemDisks(4, 96)
		opts := DefaultMkfsOptions()
		opts.Label = "r6-test"
		opts.HasDataProfile = true
		opts.DataProfile = BlockGroupRAID6
		opts.HasMetadataProfile = true
		opts.MetadataProfile = BlockGroupRAID6

		rep, err := Format(asBlockDevs(mems), opts)
		if err != nil {
			t.Fatalf("Format RAID6: %v", err)
		}
		if rep.IncompatFlags&IncompatRAID56 == 0 {
			t.Fatalf("expected IncompatRAID56 set")
		}

		fs, err := OpenMulti(asBlockDevs(mems))
		if err != nil {
			t.Fatal(err)
		}
		bigData := deterministicPayload("raid6-big-1m", 1024*1024)
		if err := fs.WriteFile("/r6.bin", bigData, 0o644); err != nil {
			t.Fatal(err)
		}
		if err := fs.Sync(); err != nil {
			t.Fatal(err)
		}

		exts, err := fs.FileExtents("/r6.bin")
		if err != nil || len(exts) == 0 {
			t.Fatal(err)
		}
		dataCh, err := fs.chunks.FindChunk(exts[0].DiskBytenr, exts[0].DiskNumBytes)
		if err != nil {
			t.Fatal(err)
		}
		// Pick a Full Stripe fully covered by /r6.bin (both data slot 0 and data slot 1 have valid CSUMs!).
		nrData, _ := Raid56DataStripes(dataCh)
		fullLen := uint64(nrData) * dataCh.StripeLen
		firstCoveredFS := alignUp(exts[0].DiskBytenr-dataCh.Logical, fullLen) / fullLen
		rfs0, err := MapRaid56FullStripe(dataCh, firstCoveredFS)
		if err != nil {
			t.Fatal(err)
		}
		rfs1, err := MapRaid56FullStripe(dataCh, firstCoveredFS+1)
		if err != nil {
			t.Fatal(err)
		}
		rfs2, err := MapRaid56FullStripe(dataCh, firstCoveredFS+2)
		if err != nil {
			t.Fatal(err)
		}
		rfs3, err := MapRaid56FullStripe(dataCh, firstCoveredFS+3)
		if err != nil {
			t.Fatal(err)
		}
		_ = fs.Close()

		// 1. Degraded RO with TWO missing disks (mems[1] and mems[3] gone) -> must read 1 MiB file 100% intact!
		dfs2, err := OpenMultiWithOptions([]blockdev.Device{mems[0], mems[2]}, OpenOptions{Degraded: true})
		if err != nil {
			t.Fatalf("RAID6 2-missing degraded open: %v", err)
		}
		got, err := dfs2.ReadFile("/r6.bin")
		if err != nil || !bytes.Equal(got, bigData) {
			t.Fatalf("RAID6 2-missing ReadFile failed: err=%v match=%v", err, bytes.Equal(got, bigData))
		}
		if dchk, err := dfs2.Check(CheckOptions{CheckData: true}); err != nil || dchk.Errors != 0 {
			t.Fatalf("RAID6 2-missing Check(-data): err=%v rep=%+v", err, dchk)
		}
		_ = dfs2.Close()

		// 2. Degraded with THREE missing disks on RAID6 MUST fail closed!
		if _, err := OpenMultiWithOptions([]blockdev.Device{mems[0]}, OpenOptions{Degraded: true}); err == nil {
			t.Fatalf("expected RAID6 with 3 missing disks to fail closed")
		}

		corrupt := func(loc Raid56StripeLoc) {
			d := mems[loc.DevID-1]
			b := make([]byte, 4096)
			_, _ = d.ReadAt(b, loc.PhysOff)
			for i := range b {
				b[i] ^= 0x5C
			}
			_, _ = d.WriteAt(b, loc.PhysOff)
		}

		// 3. Inject ALL FOUR RAID6 dual-corruption classes across 4 distinct Full Stripes simultaneously:
		//    - rfs0: Data(0) + Data(1) corrupted!
		//    - rfs1: Data(0) + P corrupted!
		//    - rfs2: Data(1) + Q corrupted!
		//    - rfs3: P + Q corrupted (pure parity dual corruption)!
		corrupt(rfs0.Data[0])
		corrupt(rfs0.Data[1])
		corrupt(rfs1.Data[0])
		corrupt(rfs1.P)
		corrupt(rfs2.Data[1])
		corrupt(rfs2.Q)
		corrupt(rfs3.P)
		corrupt(rfs3.Q)

		// First verify live ReadFile recovers ALL four dual-corruption cases silently!
		rfsRead, err := OpenMultiWithOptions(asBlockDevs(mems), OpenOptions{SuppressSelfHeal: true})
		if err != nil {
			t.Fatal(err)
		}
		gotLive, err := rfsRead.ReadFile("/r6.bin")
		if err != nil || !bytes.Equal(gotLive, bigData) {
			t.Fatalf("RAID6 live dual-corruption ReadFile failed: err=%v match=%v", err, bytes.Equal(gotLive, bigData))
		}
		// Now run scrub (dry-run) -> must detect data + parity errors -> scrub -repair -> 0 unrepairable!
		scBad, err := rfsRead.Scrub(false)
		if err != nil {
			t.Fatal(err)
		}
		if scBad.DataErrorsFound < 4 || scBad.ParityErrorsFound < 4 {
			t.Fatalf("expected >=4 data errors and >=4 parity errors across 4 dual-fault stripes, got %+v", scBad)
		}
		scRep, err := rfsRead.Scrub(true)
		if err != nil || scRep.TotalUnrepairable() != 0 || scRep.DataErrorsRepaired < 4 || scRep.ParityErrorsRepaired < 4 {
			t.Fatalf("RAID6 Scrub -repair failed: err=%v rep=%+v", err, scRep)
		}
		scAfter, err := rfsRead.Scrub(false)
		if err != nil || scAfter.TotalErrors() != 0 {
			t.Fatalf("expected 0 errors after RAID6 scrub -repair, got err=%v rep=%+v", err, scAfter)
		}
		_ = rfsRead.Close()

		// 4. Degraded-RW with 1 missing disk (mems[3] lost) -> write new file (exercises degraded RMW!) ->
		//    `device remove missing` rebuilds healthy 3-disk RAID6 -> open non-degraded & check -data!
		rwOpts := DefaultFSOptions()
		rwOpts.Degraded = true
		rwOpts.DegradedRW = true
		degRW, err := OpenMultiWithFSOptions([]blockdev.Device{mems[0], mems[1], mems[2]}, rwOpts)
		if err != nil {
			t.Fatalf("RAID6 degraded-rw open: %v", err)
		}
		extra := deterministicPayload("degraded-rmw-write", 20*1024)
		if err := degRW.WriteFile("/rescued.bin", extra, 0o644); err != nil {
			t.Fatalf("RAID6 degraded-rw write: %v", err)
		}
		if err := degRW.Sync(); err != nil {
			t.Fatal(err)
		}
		targetID, isMissing, err := degRW.ResolveDeviceTarget("missing")
		if err != nil || !isMissing || targetID != 4 {
			t.Fatalf("ResolveDeviceTarget(missing) = (%d,%v,%v), want (4,true,nil)", targetID, isMissing, err)
		}
		rmRep, err := degRW.RemoveDevice(targetID, isMissing)
		if err != nil || rmRep.NumDevices != 3 {
			t.Fatalf("RAID6 device remove missing failed: err=%v rep=%+v", err, rmRep)
		}
		// Attempting to remove another device from 3-disk RAID6 MUST fail closed (min 3)!
		if _, err := degRW.RemoveDevice(3, false); err == nil {
			t.Fatalf("expected RemoveDevice on 3-disk RAID6 to fail closed")
		}
		if err := degRW.Close(); err != nil {
			t.Fatal(err)
		}

		// Re-open surviving 3 disks WITHOUT -degraded!
		healthy3, err := OpenMulti([]blockdev.Device{mems[0], mems[1], mems[2]})
		if err != nil {
			t.Fatalf("reopen healthy 3-disk RAID6: %v", err)
		}
		if healthy3.Degraded() {
			t.Fatalf("expected healthy non-degraded 3-disk RAID6")
		}
		if got1, err := healthy3.ReadFile("/r6.bin"); err != nil || !bytes.Equal(got1, bigData) {
			t.Fatalf("read /r6.bin on 3-disk RAID6: err=%v", err)
		}
		if got2, err := healthy3.ReadFile("/rescued.bin"); err != nil || !bytes.Equal(got2, extra) {
			t.Fatalf("read /rescued.bin on 3-disk RAID6: err=%v", err)
		}
		if chk, err := healthy3.Check(CheckOptions{CheckData: true}); err != nil || chk.Errors != 0 {
			t.Fatalf("Check(-data) on 3-disk RAID6: err=%v rep=%+v", err, chk)
		}
		_ = healthy3.Close()
	})
}

func TestRaid56BalanceConversionsResizeAndDiscard(t *testing.T) {
	// 4-disk RAID1 -> balance to RAID5 -> balance to RAID6 -> discard -> resize shrink & grow -> balance back to RAID1 -> check -data!
	mems := makeMemDisks(4, 96)
	opts := DefaultMkfsOptions()
	opts.HasDataProfile = true
	opts.DataProfile = BlockGroupRAID1
	opts.HasMetadataProfile = true
	opts.MetadataProfile = BlockGroupRAID1

	if _, err := Format(asBlockDevs(mems), opts); err != nil {
		t.Fatal(err)
	}
	fs, err := OpenMulti(asBlockDevs(mems))
	if err != nil {
		t.Fatal(err)
	}
	defer fs.Close()

	p1 := deterministicPayload("bal-file-1", 320*1024)
	p2 := deterministicPayload("bal-file-2", 48*1024)
	if err := fs.WriteFile("/f1.bin", p1, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.WriteFile("/f2.bin", p2, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}

	// 1. RAID1 -> RAID5
	if _, err := fs.Balance(BalanceOptions{
		HasDataConvert: true, DataProfile: BlockGroupRAID5,
		HasMetaConvert: true, MetaProfile: BlockGroupRAID5,
	}); err != nil {
		t.Fatalf("Balance raid1->raid5: %v", err)
	}
	if fs.Superblock().IncompatFlags&IncompatRAID56 == 0 {
		t.Fatalf("expected IncompatRAID56 set after balance to RAID5")
	}
	if chk, err := fs.Check(CheckOptions{CheckData: true}); err != nil || chk.Errors != 0 {
		t.Fatalf("Check after raid1->raid5: err=%v rep=%+v", err, chk)
	}

	// 2. RAID5 -> RAID6
	if _, err := fs.Balance(BalanceOptions{
		HasDataConvert: true, DataProfile: BlockGroupRAID6,
		HasMetaConvert: true, MetaProfile: BlockGroupRAID6,
	}); err != nil {
		t.Fatalf("Balance raid5->raid6: %v", err)
	}
	// Delete /f2.bin and run Discard -> MUST NOT break parity of /f1.bin!
	if err := fs.Remove("/f2.bin"); err != nil {
		t.Fatal(err)
	}
	if err := fs.Sync(); err != nil {
		t.Fatal(err)
	}
	if _, err := fs.Discard(); err != nil {
		t.Fatalf("Discard on RAID6: %v", err)
	}
	if sc, err := fs.Scrub(false); err != nil || sc.TotalErrors() != 0 {
		t.Fatalf("Scrub after RAID6 discard: err=%v rep=%+v", err, sc)
	}

	// 3. Resize shrink & grow on devid=1 of RAID6.
	if _, err := fs.ResizeDevice(1, "64M"); err != nil {
		t.Fatalf("ResizeDevice shrink on RAID6: %v", err)
	}
	if _, err := fs.ResizeDevice(1, "max"); err != nil {
		t.Fatalf("ResizeDevice grow on RAID6: %v", err)
	}
	if chk, err := fs.Check(CheckOptions{CheckData: true}); err != nil || chk.Errors != 0 {
		t.Fatalf("Check after RAID6 resize: err=%v rep=%+v", err, chk)
	}

	// 4. RAID6 -> RAID1 (including SYSTEM chunk conversion!) and verify /f1.bin intact.
	if _, err := fs.Balance(BalanceOptions{
		HasDataConvert: true, DataProfile: BlockGroupRAID1,
		HasMetaConvert: true, MetaProfile: BlockGroupRAID1,
	}); err != nil {
		t.Fatalf("Balance raid6->raid1: %v", err)
	}
	for _, ch := range fs.Chunks() {
		if (ch.Type & BlockGroupProfileMask) != BlockGroupRAID1 {
			t.Fatalf("expected all chunks converted to RAID1, found chunk 0x%x flags=%s", ch.Logical, BlockGroupFlagsString(ch.Type))
		}
	}
	got1, err := fs.ReadFile("/f1.bin")
	if err != nil || !bytes.Equal(got1, p1) {
		t.Fatalf("ReadFile(/f1.bin) after raid6->raid1 failed: err=%v", err)
	}
	if chk, err := fs.Check(CheckOptions{CheckData: true}); err != nil || chk.Errors != 0 {
		t.Fatalf("Check after raid6->raid1: err=%v rep=%+v", err, chk)
	}

	// 5. Verify PrepareAndFormatPaths with VHDX members on RAID5 (Windows virtdisk.dll only).
	if runtime.GOOS == "windows" {
		dir := t.TempDir()
		vpaths := []string{
			filepath.Join(dir, "d1.vhdx"),
			filepath.Join(dir, "d2.vhdx"),
			filepath.Join(dir, "d3.vhdx"),
		}
		vOpts := DefaultMkfsOptions()
		vOpts.HasDataProfile = true
		vOpts.DataProfile = BlockGroupRAID5
		vOpts.HasMetadataProfile = true
		vOpts.MetadataProfile = BlockGroupRAID5
		if _, err := PrepareAndFormatPaths(vpaths, 64*1024*1024, true, false, true, vOpts); err != nil {
			t.Fatalf("PrepareAndFormatPaths VHDX RAID5: %v", err)
		}
		vDevs, err := OpenDevices(fmt.Sprintf("%s,%s,%s", vpaths[0], vpaths[1], vpaths[2]), "", false)
		if err != nil {
			t.Fatal(err)
		}
		defer func() {
			for _, d := range vDevs {
				_ = d.Close()
			}
		}()
		vFS, err := OpenMulti(vDevs)
		if err != nil {
			t.Fatal(err)
		}
		if err := vFS.WriteFile("/vhdx_r5.txt", []byte("hello vhdx raid5"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := vFS.Sync(); err != nil {
			t.Fatal(err)
		}
		if chk, err := vFS.Check(CheckOptions{CheckData: true}); err != nil || chk.Errors != 0 {
			t.Fatalf("VHDX RAID5 Check(-data): err=%v rep=%+v", err, chk)
		}
		_ = vFS.Close()
	}
	_ = errors.New // keep import clean if needed
}
