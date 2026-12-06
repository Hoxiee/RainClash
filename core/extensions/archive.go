package extensions

import (
	"archive/tar"
	"archive/zip"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"strings"
)

const (
	maxArchiveEntries = 4096
	maxArchiveBytes   = 256 << 20
)

func extractArchive(archivePath, dest string) error {
	file, err := os.Open(archivePath)
	if err != nil {
		return err
	}
	header := make([]byte, 4)
	_, err = io.ReadFull(file, header)
	_ = file.Close()
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dest, 0o700); err != nil {
		return err
	}
	switch {
	case string(header[:4]) == "PK\x03\x04":
		return extractZip(archivePath, dest)
	case header[0] == 0x1f && header[1] == 0x8b:
		return extractTarGz(archivePath, dest)
	default:
		return errors.New("extension artifact is not a zip or tar.gz archive")
	}
}

func extractZip(archivePath, dest string) error {
	reader, err := zip.OpenReader(archivePath)
	if err != nil {
		return err
	}
	defer reader.Close()
	if len(reader.File) > maxArchiveEntries {
		return fmt.Errorf("archive has more than %d entries", maxArchiveEntries)
	}
	var total int64
	for _, entry := range reader.File {
		if entry.FileInfo().Mode()&os.ModeSymlink != 0 || entry.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("archive entry %q is a symlink", entry.Name)
		}
		target, err := archivePathFor(dest, entry.Name)
		if err != nil {
			return err
		}
		if entry.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0o700); err != nil {
				return err
			}
			continue
		}
		if !entry.Mode().IsRegular() && entry.FileInfo().Mode() != 0 {
			return fmt.Errorf("archive entry %q is not a regular file", entry.Name)
		}
		source, err := entry.Open()
		if err != nil {
			return err
		}
		written, err := writeArchiveFile(target, source, maxArchiveBytes-total)
		source.Close()
		if err != nil {
			return err
		}
		total += written
	}
	return nil
}

func extractTarGz(archivePath, dest string) error {
	file, err := os.Open(archivePath)
	if err != nil {
		return err
	}
	defer file.Close()
	gzipReader, err := gzip.NewReader(file)
	if err != nil {
		return err
	}
	defer gzipReader.Close()
	reader := tar.NewReader(gzipReader)
	var total int64
	entries := 0
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		entries++
		if entries > maxArchiveEntries {
			return fmt.Errorf("archive has more than %d entries", maxArchiveEntries)
		}
		target, err := archivePathFor(dest, header.Name)
		if err != nil {
			return err
		}
		switch header.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o700); err != nil {
				return err
			}
		case tar.TypeReg, tar.TypeRegA:
			written, err := writeArchiveFile(target, reader, maxArchiveBytes-total)
			if err != nil {
				return err
			}
			total += written
		default:
			return fmt.Errorf("archive entry %q has unsupported type", header.Name)
		}
	}
}

func archivePathFor(dest, name string) (string, error) {
	clean := path.Clean(strings.ReplaceAll(name, "\\", "/"))
	if clean == "." || clean == "" || path.IsAbs(clean) || clean == ".." ||
		strings.HasPrefix(clean, "../") {
		return "", fmt.Errorf("archive entry %q escapes its directory", name)
	}
	native := filepath.FromSlash(clean)
	if filepath.IsAbs(native) || filepath.VolumeName(native) != "" {
		return "", fmt.Errorf("archive entry %q escapes its directory", name)
	}
	target := filepath.Join(dest, native)
	relative, err := filepath.Rel(dest, target)
	if err != nil || relative == ".." || strings.HasPrefix(relative, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("archive entry %q escapes its directory", name)
	}
	return target, nil
}

func writeArchiveFile(target string, source io.Reader, remaining int64) (int64, error) {
	if remaining <= 0 {
		return 0, fmt.Errorf("archive exceeds %d bytes", maxArchiveBytes)
	}
	if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
		return 0, err
	}
	file, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return 0, err
	}
	written, copyErr := io.Copy(file, io.LimitReader(source, remaining+1))
	closeErr := file.Close()
	if copyErr != nil {
		return written, copyErr
	}
	if closeErr != nil {
		return written, closeErr
	}
	if written > remaining {
		return written, fmt.Errorf("archive exceeds %d bytes", maxArchiveBytes)
	}
	return written, nil
}
