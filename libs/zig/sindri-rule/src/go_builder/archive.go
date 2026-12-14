package main

import (
	"archive/tar"
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const arMagic = "!<arch>\n"

func exportData(archive string) ([]byte, error) {
	data, err := os.ReadFile(archive)
	if err != nil {
		return nil, err
	}
	if !bytes.HasPrefix(data, []byte(arMagic)) {
		return nil, fmt.Errorf("%s is not an archive", archive)
	}
	off := len(arMagic)
	for off+60 <= len(data) {
		hdr := data[off : off+60]
		name := strings.TrimSpace(string(hdr[0:16]))
		size, err := strconv.Atoi(strings.TrimSpace(string(hdr[48:58])))
		if err != nil {
			return nil, fmt.Errorf("%s: bad member size", archive)
		}
		start := off + 60
		if start+size > len(data) {
			return nil, fmt.Errorf("%s: truncated member %s", archive, name)
		}
		if name == "__.PKGDEF" {
			var b bytes.Buffer
			b.WriteString(arMagic)
			b.Write(hdr)
			b.Write(data[start : start+size])
			if size%2 == 1 {
				b.WriteByte('\n')
			}
			return b.Bytes(), nil
		}
		off = start + size + size%2
	}
	return nil, fmt.Errorf("%s has no export data", archive)
}

type tarEntry struct {
	name string
	path string
	data []byte
}

func writeTar(dest string, entries []tarEntry) error {
	sort.Slice(entries, func(i, j int) bool { return entries[i].name < entries[j].name })
	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		return err
	}
	f, err := os.Create(dest)
	if err != nil {
		return err
	}
	w := tar.NewWriter(f)
	seen := map[string]bool{}
	for _, e := range entries {
		if seen[e.name] {
			continue
		}
		seen[e.name] = true
		data := e.data
		if data == nil {
			if data, err = os.ReadFile(e.path); err != nil {
				f.Close()
				return err
			}
		}
		h := &tar.Header{Name: e.name, Mode: 0o644, Size: int64(len(data)), ModTime: time.Unix(0, 0), Typeflag: tar.TypeReg, Format: tar.FormatPAX}
		if err := w.WriteHeader(h); err != nil {
			f.Close()
			return err
		}
		if _, err := w.Write(data); err != nil {
			f.Close()
			return err
		}
	}
	if err := w.Close(); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

func extractTar(archive, dir string) ([]string, error) {
	f, err := os.Open(archive)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	r := tar.NewReader(f)
	var names []string
	for {
		h, err := r.Next()
		if errors.Is(err, io.EOF) {
			return names, nil
		}
		if err != nil {
			return nil, fmt.Errorf("%s: %w", archive, err)
		}
		if h.Typeflag != tar.TypeReg {
			continue
		}
		clean := filepath.Clean(h.Name)
		if filepath.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, "../") {
			return nil, fmt.Errorf("%s: bad entry %s", archive, h.Name)
		}
		dest := filepath.Join(dir, clean)
		if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
			return nil, err
		}
		out, err := os.Create(dest)
		if err != nil {
			return nil, err
		}
		if _, err := io.Copy(out, r); err != nil {
			out.Close()
			return nil, err
		}
		if err := out.Close(); err != nil {
			return nil, err
		}
		names = append(names, filepath.ToSlash(clean))
	}
}

func packagesIn(archive, dir, suffix string) (map[string]string, error) {
	names, err := extractTar(archive, dir)
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, n := range names {
		if p, ok := strings.CutSuffix(n, suffix); ok {
			out[p] = filepath.Join(dir, filepath.FromSlash(n))
		}
	}
	return out, nil
}

func appendObjects(archive string, objs []string) error {
	var b bytes.Buffer
	for _, obj := range objs {
		data, err := os.ReadFile(obj)
		if err != nil {
			return err
		}
		name := filepath.Base(obj)
		if len(name) > 16 {
			name = name[:16]
		}
		fmt.Fprintf(&b, "%-16s%-12d%-6d%-6d%-8o%-10d`\n", name, 0, 0, 0, 0o644, len(data))
		b.Write(data)
		if len(data)%2 == 1 {
			b.WriteByte(0)
		}
	}
	f, err := os.OpenFile(archive, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		return err
	}
	if _, err := f.Write(b.Bytes()); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}
