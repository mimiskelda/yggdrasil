package main

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
)

func runThirdParty(args []string) error {
	o, err := parse("thirdparty", args)
	if err != nil {
		return err
	}
	if o.out == "" || o.stdX == "" {
		return fmt.Errorf("thirdparty needs -o and -std-x")
	}
	if len(o.srcs) == 0 {
		return nil
	}
	work, err := tempDir()
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	std, err := packagesIn(o.stdX, filepath.Join(work, "stdx"), ".x")
	if err != nil {
		return err
	}
	stdNames := map[string]bool{}
	for k := range std {
		stdNames[k] = true
	}
	var stdVetx map[string]string
	if o.stdVetx != "" {
		if stdVetx, err = packagesIn(o.stdVetx, filepath.Join(work, "stdvetx"), ".vetx"); err != nil {
			return err
		}
	}
	pkgs, err := goList(dirOrDot(o.dir), append([]string{"-e", "-deps", "-json=ImportPath,Dir,Standard,GoFiles,SFiles,EmbedPatterns,Imports,ImportMap,Deps,Module,Error,DepsErrors"}, o.srcs...)...)
	if err != nil {
		return err
	}
	roots := map[string]bool{}
	for _, imp := range o.srcs {
		roots[imp] = true
	}
	byPath := map[string]*listedPackage{}
	excluded := map[string]bool{}
	var problems []string
	var kept []*listedPackage
	for _, p := range pkgs {
		byPath[p.ImportPath] = p
		if o.optional && roots[p.ImportPath] && p.Error != nil && strings.Contains(p.Error.Err, "build constraints exclude all Go files") {
			excluded[p.ImportPath] = true
			continue
		}
		kept = append(kept, p)
		if p.Error != nil {
			problems = append(problems, p.ImportPath+": "+p.Error.Err)
		}
		for _, e := range p.DepsErrors {
			problems = append(problems, p.ImportPath+": "+e.Err)
		}
		if !p.Standard && p.Module != nil && p.Module.Main {
			problems = append(problems, p.ImportPath+" is a package of the workspace, not a third-party package")
		}
	}
	pkgs = kept
	if len(problems) > 0 {
		sort.Strings(problems)
		return fmt.Errorf("cannot load the third-party packages:\n  %s", strings.Join(dedupe(problems), "\n  "))
	}
	for _, imp := range o.srcs {
		if _, ok := byPath[imp]; !ok {
			return fmt.Errorf("go list did not report %s", imp)
		}
	}
	type result struct {
		x, a, vetx string
		err        error
		done       chan struct{}
	}
	results := map[string]*result{}
	for _, p := range pkgs {
		if !p.Standard {
			results[p.ImportPath] = &result{done: make(chan struct{})}
		}
	}
	sem := make(chan struct{}, runtime.NumCPU())
	var wg sync.WaitGroup
	for _, p := range pkgs {
		if p.Standard {
			continue
		}
		wg.Add(1)
		go func(p *listedPackage) {
			defer wg.Done()
			r := results[p.ImportPath]
			defer close(r.done)
			imports := map[string]string{}
			for k, v := range std {
				imports[k] = v
			}
			vetx := map[string]string{}
			for k, v := range stdVetx {
				vetx[k] = v
			}
			for _, imp := range p.Imports {
				dep, ok := results[imp]
				if !ok {
					continue
				}
				<-dep.done
				if dep.err != nil {
					r.err = fmt.Errorf("dependency %s failed", imp)
					return
				}
				imports[imp] = dep.x
				vetx[imp] = dep.vetx
			}
			sem <- struct{}{}
			defer func() { <-sem }()
			base := filepath.Join(work, "pkg", filepath.FromSlash(p.ImportPath))
			r.x, r.a = base+".x", base+".a"
			goVer := "1.16"
			prefix := p.ImportPath
			if p.Module != nil {
				if p.Module.GoVersion != "" {
					goVer = p.Module.GoVersion
				}
				prefix = p.Module.Path + "@" + p.Module.Version + strings.TrimPrefix(p.ImportPath, p.Module.Path)
			}
			r.err = compile(compileSpec{importPath: p.ImportPath, dir: p.Dir, goFiles: inDir(p.Dir, p.GoFiles), sFiles: inDir(p.Dir, p.SFiles), embeds: p.EmbedPatterns, goVer: goVer, trimPrefix: prefix, imports: imports, out: r.x, linkobj: r.a})
			if r.err == nil && o.stdVetx != "" {
				r.vetx = base + ".vetx"
				importMap := map[string]string{}
				packageFile := map[string]string{}
				for _, imp := range p.Imports {
					importMap[imp] = imp
					if f, ok := imports[imp]; ok {
						packageFile[imp] = f
					}
				}
				for k, v := range p.ImportMap {
					importMap[k] = v
				}
				r.err = runVetTool(vetSpec{importPath: p.ImportPath, dir: p.Dir, goFiles: inDir(p.Dir, p.GoFiles), importMap: importMap, packageFile: packageFile, packageVetx: vetx, standard: stdNames, goVersion: goVersionOf(goVer), vetxOnly: true, vetxOutput: r.vetx, cfg: base + ".vet.cfg"})
			}
			if r.err != nil {
				r.err = fmt.Errorf("%s: %w", p.ImportPath, r.err)
			}
		}(p)
	}
	wg.Wait()
	var errs []string
	for _, p := range pkgs {
		if r, ok := results[p.ImportPath]; ok && r.err != nil {
			errs = append(errs, r.err.Error())
		}
	}
	if len(errs) > 0 {
		return fmt.Errorf("%s", strings.Join(errs, "\n"))
	}
	for _, imp := range o.srcs {
		p := byPath[imp]
		if p.Standard {
			return fmt.Errorf("%s is a standard library package", imp)
		}
		dest := filepath.Join(o.out, filepath.FromSlash(imp))
		if excluded[imp] {
			if err := writeExcluded(dest); err != nil {
				return err
			}
			continue
		}
		data, err := os.ReadFile(results[imp].x)
		if err != nil {
			return err
		}
		if err := mkdirFor(dest + ".x"); err != nil {
			return err
		}
		if err := os.WriteFile(dest+".x", data, 0o644); err != nil {
			return err
		}
		entries := []tarEntry{{name: imp + ".a", path: results[imp].a}}
		for _, d := range p.Deps {
			if r, ok := results[d]; ok {
				entries = append(entries, tarEntry{name: d + ".a", path: r.a})
			}
		}
		if err := writeTar(dest+".a.tar", entries); err != nil {
			return err
		}
		if o.stdVetx == "" {
			continue
		}
		facts, err := os.ReadFile(results[imp].vetx)
		if err != nil {
			return err
		}
		if err := os.WriteFile(dest+".vetx", facts, 0o644); err != nil {
			return err
		}
	}
	return nil
}

func writeExcluded(dest string) error {
	if err := mkdirFor(dest + ".x"); err != nil {
		return err
	}
	if err := os.WriteFile(dest+".x", nil, 0o644); err != nil {
		return err
	}
	return writeTar(dest+".a.tar", nil)
}

func dedupe(items []string) []string {
	var out []string
	for i, s := range items {
		if i == 0 || items[i-1] != s {
			out = append(out, s)
		}
	}
	return out
}
