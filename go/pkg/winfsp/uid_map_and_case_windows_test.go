//go:build windows

package winfsp

import (
	"testing"
	"unsafe"
)

func TestSynthesizedSDValidInWin32AndACLPrecedenceFailClosed(t *testing.T) {
	fs, _ := createTestBtrfsFS(t)
	fi, err := fs.CreateFileWithOwnerReturnInfo("/owned.txt", 0o644, 1000, 1000)
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	defaultSD, err := buildDefaultSD()
	if err != nil {
		t.Fatal(err)
	}
	v1 := 1
	u1000 := uint32(1000)
	g1000 := uint32(1000)
	uidMap, err := BuildUidMap(&UidMapFile{
		Version: &v1,
		Users:   []UidMapUserEntry{{SID: "S-1-5-21-1-2-3-1001", UID: &u1000, GID: &g1000}},
		Groups:  []UidMapGroupEntry{{SID: "S-1-5-21-1-2-3-513", GID: &g1000}},
	}, nil, nil, true)
	if err != nil {
		t.Fatal(err)
	}

	h := &Host{
		fs:        fs,
		opts:      MountOptions{EnableACL: true},
		uidMap:    uidMap,
		defaultSD: defaultSD,
	}

	// 1. No security.NTACL yet -> synthesizes SD from INODE_ITEM uid/gid and validates via Win32 advapi32
	sd, st := h.effectiveSDBytes(fi.SubvolID, fi.Ino)
	if st != StatusSuccess {
		t.Fatalf("expected StatusSuccess, got 0x%x", st)
	}
	if valid, _, _ := procIsValidSecDesc.Call(uintptr(unsafe.Pointer(&sd[0]))); valid == 0 {
		t.Fatalf("Windows IsValidSecurityDescriptor rejected synthesized SD")
	}
	owner, grp, err := ExtractSDParties(sd)
	if err != nil || owner.Canonical != "S-1-5-21-1-2-3-1001" || grp.Canonical != "S-1-5-21-1-2-3-513" {
		t.Fatalf("unexpected synthesized owner/group: %v / %v (%v)", owner, grp, err)
	}

	// 2. Persisted security.NTACL takes strict priority over uid-map synthesis
	persistedSD := SynthesizeSelfRelativeSD(wellKnownSidSystem, wellKnownSidAdmins)
	if err := fs.SetXattrByIno(fi.SubvolID, fi.Ino, NtAclXattrName, persistedSD); err != nil {
		t.Fatal(err)
	}
	sd2, st2 := h.effectiveSDBytes(fi.SubvolID, fi.Ino)
	if st2 != StatusSuccess {
		t.Fatalf("expected StatusSuccess with valid NTACL, got 0x%x", st2)
	}
	owner2, _, _ := ExtractSDParties(sd2)
	if owner2.Canonical != "S-1-5-18" {
		t.Fatalf("security.NTACL priority violated: got owner %s, want S-1-5-18", owner2.Canonical)
	}

	// 3. WFS-05 fail-closed: corrupt security.NTACL MUST return StatusAccessDenied, NEVER fall back to uid-map!
	if err := fs.SetXattrByIno(fi.SubvolID, fi.Ino, NtAclXattrName, []byte("corrupt-ntacl-payload-xyz")); err != nil {
		t.Fatal(err)
	}
	if _, st3 := h.effectiveSDBytes(fi.SubvolID, fi.Ino); st3 != StatusAccessDenied {
		t.Fatalf("WFS-05 violated: corrupt NTACL returned 0x%x, want StatusAccessDenied", st3)
	}
}
