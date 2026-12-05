package btrfs

import (
	"runtime"
	"strings"

	"golang.org/x/sys/cpu"
)

// CPUFeatures describes runtime-detected hardware acceleration capabilities (via CPUID/XGETBV).
type CPUFeatures struct {
	Arch        string
	SSE42       bool
	PCLMULQDQ   bool
	AVX2        bool
	FMA         bool
	BMI1        bool
	BMI2        bool
	POPCNT      bool
	AVX512F     bool
	AVX512CD    bool
	AVX512DQ    bool
	AVX512BW    bool
	AVX512VL    bool
	AVX512VNNI  bool
	VPCLMULQDQ  bool
	ERMS        bool
	ARM64CRC32  bool
	ARM64SHA2   bool
}

var detectedCPU = detectCPUFeatures()

func detectCPUFeatures() CPUFeatures {
	f := CPUFeatures{
		Arch:       runtime.GOARCH,
		SSE42:      cpu.X86.HasSSE42,
		PCLMULQDQ:  cpu.X86.HasPCLMULQDQ,
		AVX2:       cpu.X86.HasAVX2,
		FMA:        cpu.X86.HasFMA,
		BMI1:       cpu.X86.HasBMI1,
		BMI2:       cpu.X86.HasBMI2,
		POPCNT:     cpu.X86.HasPOPCNT,
		AVX512F:    cpu.X86.HasAVX512F,
		AVX512CD:   cpu.X86.HasAVX512CD,
		AVX512DQ:   cpu.X86.HasAVX512DQ,
		AVX512BW:   cpu.X86.HasAVX512BW,
		AVX512VL:   cpu.X86.HasAVX512VL,
		AVX512VNNI: cpu.X86.HasAVX512VNNI,
		VPCLMULQDQ: cpu.X86.HasAVX512VPCLMULQDQ,
		ERMS:       cpu.X86.HasERMS,
		ARM64CRC32: cpu.ARM64.HasCRC32,
		ARM64SHA2:  cpu.ARM64.HasSHA2,
	}
	return f
}

// DetectedCPUFeatures returns the runtime-detected hardware instruction set flags.
func DetectedCPUFeatures() CPUFeatures {
	return detectedCPU
}

// EnabledList returns a compact list of active SIMD/crypto ISA extensions on this CPU.
func (f CPUFeatures) EnabledList() []string {
	var out []string
	if f.SSE42 {
		out = append(out, "SSE4.2")
	}
	if f.PCLMULQDQ {
		out = append(out, "PCLMULQDQ")
	}
	if f.AVX2 {
		out = append(out, "AVX2")
	}
	if f.FMA {
		out = append(out, "FMA")
	}
	if f.BMI1 {
		out = append(out, "BMI1")
	}
	if f.BMI2 {
		out = append(out, "BMI2")
	}
	if f.POPCNT {
		out = append(out, "POPCNT")
	}
	if f.ERMS {
		out = append(out, "ERMS")
	}
	if f.AVX512F {
		out = append(out, "AVX-512F")
	}
	if f.AVX512CD {
		out = append(out, "AVX-512CD")
	}
	if f.AVX512DQ {
		out = append(out, "AVX-512DQ")
	}
	if f.AVX512BW {
		out = append(out, "AVX-512BW")
	}
	if f.AVX512VL {
		out = append(out, "AVX-512VL")
	}
	if f.AVX512VNNI {
		out = append(out, "AVX-512VNNI")
	}
	if f.VPCLMULQDQ {
		out = append(out, "VPCLMULQDQ")
	}
	if f.ARM64CRC32 {
		out = append(out, "ARM64-CRC32")
	}
	if f.ARM64SHA2 {
		out = append(out, "ARM64-SHA2")
	}
	return out
}

func (f CPUFeatures) String() string {
	list := f.EnabledList()
	if len(list) == 0 {
		return f.Arch + " (generic)"
	}
	return f.Arch + " [" + strings.Join(list, ", ") + "]"
}
