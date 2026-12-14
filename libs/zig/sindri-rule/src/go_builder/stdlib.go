package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"sort"
)

type listedPackage struct {
	ImportPath    string
	Dir           string
	Export        string
	Standard      bool
	GoFiles       []string
	SFiles        []string
	EmbedPatterns []string
	Imports       []string
	ImportMap     map[string]string
	Deps          []string
	Module        *struct {
		Path      string
		Version   string
		GoVersion string
		Main      bool
		Replace   *struct {
			Path    string
			Version string
		}
	}
	Error *struct {
		Err string
	}
	DepsErrors []*struct {
		Err string
	}
}

func goList(dir string, args ...string) ([]*listedPackage, error) {
	c := exec.Command("go", append([]string{"list"}, args...)...)
	c.Dir = dir
	c.Stderr = os.Stderr
	out, err := c.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := c.Start(); err != nil {
		return nil, err
	}
	dec := json.NewDecoder(out)
	var pkgs []*listedPackage
	for {
		p := &listedPackage{}
		if err := dec.Decode(p); err == io.EOF {
			break
		} else if err != nil {
			c.Wait()
			return nil, fmt.Errorf("go list: %w", err)
		}
		pkgs = append(pkgs, p)
	}
	if err := c.Wait(); err != nil {
		return nil, fmt.Errorf("go list %v: %w", args, err)
	}
	return pkgs, nil
}

func runStdlib(args []string) error {
	o, err := parse("stdlib", args)
	if err != nil {
		return err
	}
	if o.stdX == "" || len(o.stdA) == 0 {
		return fmt.Errorf("stdlib needs -std-x and at least one -std-a")
	}
	pkgs, err := goList("", "-export", "-trimpath", "-json=ImportPath,Dir,Export,Standard,GoFiles,Imports,ImportMap", "std")
	if err != nil {
		return err
	}
	var xs []tarEntry
	type sized struct {
		entry tarEntry
		size  int64
	}
	var as []sized
	for _, p := range pkgs {
		if p.Export == "" {
			continue
		}
		x, err := exportData(p.Export)
		if err != nil {
			return err
		}
		xs = append(xs, tarEntry{name: p.ImportPath + ".x", data: x})
		info, err := os.Stat(p.Export)
		if err != nil {
			return err
		}
		as = append(as, sized{tarEntry{name: p.ImportPath + ".a", path: p.Export}, info.Size()})
	}
	if err := writeTar(o.stdX, xs); err != nil {
		return err
	}
	if o.stdVetx != "" {
		if err := writeStdFacts(o.stdVetx, pkgs); err != nil {
			return err
		}
	}
	sort.Slice(as, func(i, j int) bool {
		if as[i].size != as[j].size {
			return as[i].size > as[j].size
		}
		return as[i].entry.name < as[j].entry.name
	})
	chunks := make([][]tarEntry, len(o.stdA))
	totals := make([]int64, len(o.stdA))
	for _, a := range as {
		best := 0
		for i := range totals {
			if totals[i] < totals[best] {
				best = i
			}
		}
		chunks[best] = append(chunks[best], a.entry)
		totals[best] += a.size
	}
	for i, dest := range o.stdA {
		if err := writeTar(dest, chunks[i]); err != nil {
			return err
		}
	}
	return nil
}

func writeStdFacts(dest string, pkgs []*listedPackage) error {
	work, err := tempDir()
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	facts, err := stdFacts(work, pkgs)
	if err != nil {
		return err
	}
	var entries []tarEntry
	for ip, f := range facts {
		entries = append(entries, tarEntry{name: ip + ".vetx", path: f})
	}
	return writeTar(dest, entries)
}
