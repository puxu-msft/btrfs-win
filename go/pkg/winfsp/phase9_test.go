package winfsp

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/puxu/btrfs-win/go/pkg/btrfs"
)

func TestNormalizeUncPrefix(t *testing.T) {
	cases := []struct {
		in      string
		want    string
		wantErr bool
	}{
		{"", "", false},
		{`\btrfs\p9test`, `\btrfs\p9test`, false},
		{`\\btrfs\p9test\`, `\btrfs\p9test`, false},
		{`btrfs/share1`, `\btrfs\share1`, false},
		{`\onlyserver`, "", true},
		{`\a\b\c`, "", true},
	}
	for _, tc := range cases {
		got, err := NormalizeUncPrefix(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Errorf("NormalizeUncPrefix(%q) = %q, want error", tc.in, got)
			}
			continue
		}
		if err != nil || got != tc.want {
			t.Errorf("NormalizeUncPrefix(%q) = (%q, %v), want (%q, nil)", tc.in, got, err, tc.want)
		}
	}
}

func TestSymlinkReparseEncodeDecode(t *testing.T) {
	cases := []struct {
		posix    string
		wantFlag uint32
	}{
		{"dir/target.txt", SymlinkFlagRelative},
		{"../parent.bin", SymlinkFlagRelative},
		{"/abs/path/file", 0},
	}
	for _, tc := range cases {
		buf := EncodeSymlinkReparseData(tc.posix)
		if tag := binary.LittleEndian.Uint32(buf[0:4]); tag != IoReparseTagSymlink {
			t.Fatalf("tag = 0x%x, want 0x%x", tag, IoReparseTagSymlink)
		}
		if fl := binary.LittleEndian.Uint32(buf[16:20]); fl != tc.wantFlag {
			t.Fatalf("flags(%q) = %d, want %d", tc.posix, fl, tc.wantFlag)
		}
		got, err := DecodeSymlinkReparseData(buf)
		if err != nil {
			t.Fatalf("DecodeSymlinkReparseData(%q) err: %v", tc.posix, err)
		}
		if got != tc.posix {
			t.Fatalf("roundtrip(%q) = %q", tc.posix, got)
		}
	}
}

func TestSplitStreamPathAndAdsHiding(t *testing.T) {
	base, stream, isStream := SplitStreamPath(`\dir\ads.txt:Zone.Identifier:$DATA`)
	if !isStream || base != `\dir\ads.txt` || stream != "Zone.Identifier" {
		t.Fatalf("SplitStreamPath got (%q, %q, %v)", base, stream, isStream)
	}
	base, stream, isStream = SplitStreamPath(`\dir\ads.txt::$DATA`)
	if isStream || base != `\dir\ads.txt` || stream != "" {
		t.Fatalf("default stream should not be named: (%q, %q, %v)", base, stream, isStream)
	}

	pairs := []btrfs.XattrPair{
		{Name: "user.MYEA", Value: []byte("ok")},
		{Name: "user.DOSATTRIB", Value: []byte("0x20")},
		{Name: "user.ads.Zone.Identifier", Value: []byte("[ZoneTransfer]\r\nZoneId=3\r\n")},
		{Name: "security.NTACL", Value: make([]byte, 32)},
	}
	vis := VisibleEAsFromXattrs(pairs)
	if len(vis) != 1 || vis[0].Name != "MYEA" {
		t.Fatalf("VisibleEAsFromXattrs leaked internal xattrs: %+v", vis)
	}
	if sz := EAPackedSize(pairs); sz != 5+4+2 {
		t.Fatalf("EAPackedSize = %d, want %d", sz, 5+4+2)
	}
	streams := ExtractNamedStreams(pairs)
	if len(streams) != 1 || streams[0].Name != "Zone.Identifier" {
		t.Fatalf("ExtractNamedStreams = %+v", streams)
	}
	if full, data, ok := FindNamedStream(pairs, "zone.identifier"); !ok || full != "user.ads.Zone.Identifier" || !bytes.Contains(data, []byte("ZoneId=3")) {
		t.Fatalf("FindNamedStream failed: %q %q %v", full, string(data), ok)
	}
	if sd, ok := ExtractNtAcl(pairs); !ok || len(sd) != 32 {
		t.Fatalf("ExtractNtAcl failed: ok=%v len=%d", ok, len(sd))
	}
	var defOpts MountOptions
	if defOpts.DisableStreams {
		t.Fatalf("MountOptions zero value should default to streams enabled (DisableStreams=false)")
	}
}
