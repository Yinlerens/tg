package mp4

import (
	"context"
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

type LayoutStatus string

const (
	LayoutUnknown     LayoutStatus = "unknown"
	LayoutFastStart   LayoutStatus = "faststart"   // moov before mdat (optimal for streaming)
	LayoutTailMoov    LayoutStatus = "tail_moov"   // mdat before moov (causes cold-start stall)
	LayoutNonMP4      LayoutStatus = "non_mp4"     // MKV / WebM / AVI / etc.
)

// InspectHeader scans top-level ISO BMFF boxes in headerBytes to detect
// whether moov precedes mdat. Only needs the first 32-128 KiB of the file.
func InspectHeader(headerBytes []byte) LayoutStatus {
	if len(headerBytes) < 12 {
		return LayoutUnknown
	}
	// Check for ftyp box at start
	boxType := string(headerBytes[4:8])
	if boxType != "ftyp" {
		return LayoutNonMP4
	}

	var offset uint64
	limit := uint64(len(headerBytes))
	for offset+8 <= limit {
		size32 := binary.BigEndian.Uint32(headerBytes[offset : offset+4])
		kind := string(headerBytes[offset+4 : offset+8])
		var boxSize uint64
		if size32 == 1 {
			if offset+16 > limit {
				break
			}
			boxSize = binary.BigEndian.Uint64(headerBytes[offset+8 : offset+16])
		} else if size32 == 0 {
			// extends to EOF
			if kind == "moov" {
				return LayoutFastStart
			}
			if kind == "mdat" {
				return LayoutTailMoov
			}
			break
		} else {
			boxSize = uint64(size32)
		}
		if boxSize < 8 {
			break
		}
		switch kind {
		case "moov":
			return LayoutFastStart
		case "mdat":
			return LayoutTailMoov
		}
		if boxSize > limit-offset {
			// Box extends beyond inspected prefix; if it's mdat, moov is after it.
			break
		}
		offset += boxSize
	}
	return LayoutUnknown
}

// RemuxFastStart performs zero-transcode container remuxing (`-c copy`)
// placing moov at the beginning so iOS AVPlayer achieves instant playback & seek.
// Works for tail-moov MP4s as well as MKV/MOV/M4V with H.264/HEVC/AAC tracks.
func RemuxFastStart(ctx context.Context, ffmpegPath, srcPath, dstPath string) error {
	if ffmpegPath == "" {
		ffmpegPath = "ffmpeg"
	}
	if err := os.MkdirAll(filepath.Dir(dstPath), 0o755); err != nil {
		return err
	}
	tmpPath := dstPath + ".remux.tmp.mp4"
	_ = os.Remove(tmpPath)

	args := []string{
		"-hide_banner",
		"-loglevel", "error",
		"-y",
		"-i", srcPath,
		"-map", "0:v:0?",
		"-map", "0:a:0?",
		"-c", "copy",
		"-movflags", "+faststart",
		"-f", "mp4",
		tmpPath,
	}
	cmd := exec.CommandContext(ctx, ffmpegPath, args...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		_ = os.Remove(tmpPath)
		return fmt.Errorf("ffmpeg remux failed: %w: %s", err, strings.TrimSpace(string(out)))
	}
	if err := os.Rename(tmpPath, dstPath); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

// NeedsRemuxForAVPlayer returns true when the container or MIME type is not
// natively ideal for iOS AVPlayer progressive Range streaming.
func NeedsRemuxForAVPlayer(mimeType, fileName string, layout LayoutStatus) bool {
	lowerMime := strings.ToLower(mimeType)
	lowerName := strings.ToLower(fileName)
	if layout == LayoutTailMoov {
		return true
	}
	if strings.Contains(lowerMime, "matroska") || strings.HasSuffix(lowerName, ".mkv") {
		return true
	}
	if strings.Contains(lowerMime, "x-flv") || strings.HasSuffix(lowerName, ".flv") {
		return true
	}
	return false
}
