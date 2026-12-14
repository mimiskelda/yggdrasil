package main

import (
	"bufio"
	"fmt"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

type module struct {
	dir     string
	path    string
	goVer   string
	godebug string
}

type modFile struct {
	module  string
	goVer   string
	godebug []string
}

func parseModFile(name string) (modFile, error) {
	f, err := os.Open(name)
	if err != nil {
		return modFile{}, err
	}
	defer f.Close()
	var m modFile
	block := ""
	s := bufio.NewScanner(f)
	for s.Scan() {
		line := s.Text()
		if i := strings.Index(line, "//"); i >= 0 {
			line = line[:i]
		}
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		if block != "" {
			if fields[0] == ")" {
				block = ""
				continue
			}
			if block == "godebug" {
				m.godebug = append(m.godebug, strings.Join(fields, " "))
			}
			continue
		}
		if len(fields) == 2 && fields[1] == "(" {
			block = fields[0]
			continue
		}
		switch fields[0] {
		case "module":
			if len(fields) >= 2 {
				m.module = unquote(fields[1])
			}
		case "go":
			if len(fields) >= 2 {
				m.goVer = fields[1]
			}
		case "godebug":
			m.godebug = append(m.godebug, strings.Join(fields[1:], " "))
		}
	}
	return m, s.Err()
}

func unquote(s string) string {
	if u, err := strconv.Unquote(s); err == nil {
		return u
	}
	return s
}

func runModinfo(args []string) error {
	o, err := parse("modinfo", args)
	if err != nil {
		return err
	}
	if o.out == "" {
		return fmt.Errorf("modinfo needs -o")
	}
	var work *modFile
	if o.work != "" {
		w, err := parseModFile(o.work)
		if err != nil {
			return err
		}
		work = &w
	}
	var lines []string
	for _, src := range o.srcs {
		m, err := parseModFile(src)
		if err != nil {
			return err
		}
		if m.module == "" {
			return fmt.Errorf("%s has no module line", src)
		}
		goVer := m.goVer
		if goVer == "" {
			goVer = "1.16"
		}
		debugFrom := m
		if work != nil {
			debugFrom = *work
		}
		godebug, err := defaultGodebug(debugFrom)
		if err != nil {
			return fmt.Errorf("%s: %w", src, err)
		}
		dir := path.Dir(filepath.ToSlash(src))
		if dir == "." {
			dir = ""
		}
		lines = append(lines, strings.Join([]string{dir, m.module, goVer, godebug}, "\t"))
	}
	sort.Strings(lines)
	if err := os.MkdirAll(filepath.Dir(o.out), 0o755); err != nil {
		return err
	}
	return os.WriteFile(o.out, []byte(strings.Join(lines, "\n")+"\n"), 0o644)
}

func defaultGodebug(m modFile) (string, error) {
	dir, err := tempDir()
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(dir)
	var b strings.Builder
	b.WriteString("module sindri.local/godebug\n")
	if m.goVer != "" {
		b.WriteString("go " + m.goVer + "\n")
	}
	for _, d := range m.godebug {
		b.WriteString("godebug " + d + "\n")
	}
	if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte(b.String()), 0o644); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "main.go"), []byte("package main\n\nfunc main() {}\n"), 0o644); err != nil {
		return "", err
	}
	c := exec.Command("go", "list", "-find", "-f", "{{.DefaultGODEBUG}}", ".")
	c.Dir = dir
	c.Env = append(os.Environ(), "GOWORK=off", "GOFLAGS=-mod=mod")
	c.Stderr = os.Stderr
	out, err := c.Output()
	if err != nil {
		return "", fmt.Errorf("go list: %w", err)
	}
	return strings.TrimSpace(string(out)), nil
}

type modules []module

func readModinfo(name string) (modules, error) {
	if name == "" {
		return nil, fmt.Errorf("-modinfo is required")
	}
	data, err := os.ReadFile(name)
	if err != nil {
		return nil, err
	}
	var out modules
	for _, line := range strings.Split(strings.TrimRight(string(data), "\n"), "\n") {
		f := strings.Split(line, "\t")
		if len(f) != 4 {
			return nil, fmt.Errorf("%s: bad line %q", name, line)
		}
		out = append(out, module{dir: f[0], path: f[1], goVer: f[2], godebug: f[3]})
	}
	return out, nil
}

func (ms modules) of(dir string) (module, string, error) {
	best := -1
	for i, m := range ms {
		if m.dir == "" || dir == m.dir || strings.HasPrefix(dir, m.dir+"/") {
			if best < 0 || len(m.dir) > len(ms[best].dir) {
				best = i
			}
		}
	}
	if best < 0 {
		return module{}, "", fmt.Errorf("no module contains %s", dir)
	}
	m := ms[best]
	rel := strings.TrimPrefix(strings.TrimPrefix(dir, m.dir), "/")
	if rel == "" {
		return m, m.path, nil
	}
	return m, m.path + "/" + rel, nil
}

func langFlag(goVer string) string {
	parts := strings.SplitN(goVer, ".", 3)
	if len(parts) >= 2 {
		return "-lang=go" + parts[0] + "." + parts[1]
	}
	return "-lang=go" + goVer
}
