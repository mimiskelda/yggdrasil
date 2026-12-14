package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
)

type vetSpec struct {
	importPath  string
	dir         string
	goFiles     []string
	nonGoFiles  []string
	importMap   map[string]string
	packageFile map[string]string
	packageVetx map[string]string
	standard    map[string]bool
	goVersion   string
	vetxOnly    bool
	vetxOutput  string
	cfg         string
}

func runVetTool(s vetSpec) error {
	vetx := map[string]string{}
	for imp := range s.packageFile {
		if f, ok := s.packageVetx[imp]; ok {
			vetx[imp] = abs(f)
		}
	}
	files := map[string]string{}
	for k, v := range s.packageFile {
		files[k] = abs(v)
	}
	cfg := map[string]any{
		"ID":                        s.importPath,
		"Compiler":                  "gc",
		"Dir":                       abs(dirOrDot(s.dir)),
		"ImportPath":                s.importPath,
		"GoFiles":                   absAll(s.goFiles),
		"NonGoFiles":                absAll(s.nonGoFiles),
		"ImportMap":                 s.importMap,
		"PackageFile":               files,
		"Standard":                  s.standard,
		"PackageVetx":               vetx,
		"VetxOnly":                  s.vetxOnly,
		"VetxOutput":                abs(s.vetxOutput),
		"GoVersion":                 s.goVersion,
		"SucceedOnTypecheckFailure": s.vetxOnly,
	}
	data, err := json.Marshal(cfg)
	if err != nil {
		return err
	}
	if err := mkdirFor(s.cfg, s.vetxOutput); err != nil {
		return err
	}
	if err := os.WriteFile(s.cfg, data, 0o644); err != nil {
		return err
	}
	vetTool, err := tool("vet")
	if err != nil {
		return err
	}
	if err := run(dirOrDot(s.dir), vetTool, abs(s.cfg)); err != nil {
		return err
	}
	if _, err := os.Stat(s.vetxOutput); os.IsNotExist(err) {
		return os.WriteFile(s.vetxOutput, nil, 0o644)
	}
	return nil
}

func goVersionOf(goVer string) string {
	if goVer == "" {
		return ""
	}
	return langFlag(goVer)[len("-lang="):]
}

func importMapOf(ip string, imps []string, available map[string]string) (map[string]string, map[string]string, error) {
	importMap := map[string]string{}
	packageFile := map[string]string{}
	for _, imp := range imps {
		if imp == "C" {
			continue
		}
		if imp == "unsafe" {
			importMap[imp] = imp
			continue
		}
		file, ok := available[imp]
		if !ok {
			return nil, nil, fmt.Errorf("%s: import %q is not compiled by any dep of this target: depend on its go_library (./sindri sync derives it when the plugin go syncs its directory) or, for a third-party package, its go_third_party target", ip, imp)
		}
		importMap[imp] = imp
		packageFile[imp] = file
	}
	return importMap, packageFile, nil
}

func stdFacts(work string, pkgs []*listedPackage) (map[string]string, error) {
	standard := map[string]bool{}
	files := map[string]string{}
	for _, p := range pkgs {
		standard[p.ImportPath] = true
		if p.Export != "" {
			files[p.ImportPath] = p.Export
		}
	}
	type result struct {
		vetx string
		err  error
		done chan struct{}
	}
	results := map[string]*result{}
	for _, p := range pkgs {
		if p.Export != "" && len(p.GoFiles) > 0 {
			results[p.ImportPath] = &result{done: make(chan struct{})}
		}
	}
	sem := make(chan struct{}, runtime.NumCPU())
	var wg sync.WaitGroup
	for _, p := range pkgs {
		r, ok := results[p.ImportPath]
		if !ok {
			continue
		}
		wg.Add(1)
		go func(p *listedPackage, r *result) {
			defer wg.Done()
			defer close(r.done)
			importMap := map[string]string{}
			packageFile := map[string]string{}
			vetx := map[string]string{}
			for _, imp := range p.Imports {
				importMap[imp] = imp
				if f, ok := files[imp]; ok {
					packageFile[imp] = f
				}
				if dep, ok := results[imp]; ok {
					<-dep.done
					if dep.err != nil {
						r.err = fmt.Errorf("dependency %s failed", imp)
						return
					}
					vetx[imp] = dep.vetx
				}
			}
			for k, v := range p.ImportMap {
				importMap[k] = v
			}
			sem <- struct{}{}
			defer func() { <-sem }()
			base := filepath.Join(work, "vetx", filepath.FromSlash(p.ImportPath))
			r.vetx = base + ".vetx"
			r.err = runVetTool(vetSpec{importPath: p.ImportPath, dir: p.Dir, goFiles: inDir(p.Dir, p.GoFiles), importMap: importMap, packageFile: packageFile, packageVetx: vetx, standard: standard, vetxOnly: true, vetxOutput: r.vetx, cfg: base + ".cfg"})
			if r.err != nil {
				r.err = fmt.Errorf("%s: %w", p.ImportPath, r.err)
			}
		}(p, r)
	}
	wg.Wait()
	out := map[string]string{}
	for _, p := range pkgs {
		r, ok := results[p.ImportPath]
		if !ok {
			continue
		}
		if r.err != nil {
			return nil, r.err
		}
		out[p.ImportPath] = r.vetx
	}
	return out, nil
}
