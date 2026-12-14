package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"go/build"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

type compileSpec struct {
	importPath string
	dir        string
	goFiles    []string
	sFiles     []string
	embeds     []string
	goVer      string
	trimPrefix string
	imports    map[string]string
	main       bool
	out        string
	linkobj    string
}

func compile(s compileSpec) error {
	e, err := env()
	if err != nil {
		return err
	}
	work, err := tempDir()
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	if err := checkImports(s); err != nil {
		return err
	}
	cfg := filepath.Join(work, "importcfg")
	if err := writeImportcfg(cfg, s.imports, nil); err != nil {
		return err
	}
	pkgPath := s.importPath
	if s.main {
		pkgPath = "main"
	}
	trim := abs(s.dir) + "=>" + s.trimPrefix
	args := []string{"-p", pkgPath, langFlag(s.goVer), "-trimpath", trim, "-importcfg", cfg, "-pack", "-nolocalimports", "-buildid=", "-c=4"}
	if len(s.embeds) > 0 {
		embedcfg, err := writeEmbedcfg(work, s.dir, s.embeds)
		if err != nil {
			return fmt.Errorf("%s: %w", s.importPath, err)
		}
		args = append(args, "-embedcfg", embedcfg)
	}
	var asmArgs []string
	if len(s.sFiles) > 0 {
		if err := os.WriteFile(filepath.Join(work, "go_asm.h"), nil, 0o644); err != nil {
			return err
		}
		asmArgs = []string{"-p", pkgPath, "-trimpath", trim, "-I", work, "-I", filepath.Join(e.GOROOT, "pkg", "include"), "-D", "GOOS_" + e.GOOS, "-D", "GOARCH_" + e.GOARCH}
		if e.GOARCH == "amd64" && e.GOAMD64 != "" {
			asmArgs = append(asmArgs, "-D", "GOAMD64_"+e.GOAMD64)
		}
		symabis := filepath.Join(work, "symabis")
		gen := append(append([]string{}, asmArgs...), "-gensymabis", "-o", symabis)
		if err := runTool("asm", append(gen, absAll(s.sFiles)...)...); err != nil {
			return err
		}
		args = append(args, "-symabis", symabis, "-asmhdr", filepath.Join(work, "go_asm.h"))
	} else {
		args = append(args, "-complete")
	}
	linkobj := s.linkobj
	if linkobj == "" {
		linkobj = filepath.Join(work, "link.a")
	}
	if err := mkdirFor(s.out, linkobj); err != nil {
		return err
	}
	args = append(args, "-o", s.out, "-linkobj", linkobj)
	if err := runTool("compile", append(args, absAll(s.goFiles)...)...); err != nil {
		return err
	}
	if len(s.sFiles) == 0 {
		return nil
	}
	var objs []string
	for i, sf := range s.sFiles {
		obj := filepath.Join(work, fmt.Sprintf("%d", i), strings.TrimSuffix(filepath.Base(sf), ".s")+".o")
		if err := mkdirFor(obj); err != nil {
			return err
		}
		a := append(append([]string{}, asmArgs...), "-o", obj, abs(sf))
		if err := runTool("asm", a...); err != nil {
			return err
		}
		objs = append(objs, obj)
	}
	return appendObjects(linkobj, objs)
}

func mkdirFor(paths ...string) error {
	for _, p := range paths {
		if p == "" {
			continue
		}
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			return err
		}
	}
	return nil
}

func absAll(paths []string) []string {
	out := make([]string, len(paths))
	for i, p := range paths {
		out[i] = abs(p)
	}
	return out
}

func checkImports(s compileSpec) error {
	fset := token.NewFileSet()
	for _, file := range s.goFiles {
		f, err := parser.ParseFile(fset, file, nil, parser.ImportsOnly)
		if err != nil {
			return err
		}
		for _, spec := range f.Imports {
			imp, err := strconv.Unquote(spec.Path.Value)
			if err != nil {
				return err
			}
			if imp == "C" || imp == "unsafe" {
				continue
			}
			if _, ok := s.imports[imp]; !ok {
				return fmt.Errorf("%s: import %q is not compiled by any dep of this target: depend on its go_library (./sindri sync derives it when the plugin go syncs its directory) or, for a third-party package, its go_third_party target", s.importPath, imp)
			}
		}
	}
	return nil
}

func writeImportcfg(name string, packages map[string]string, extra []string) error {
	keys := make([]string, 0, len(packages))
	for k := range packages {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var b strings.Builder
	for _, k := range keys {
		fmt.Fprintf(&b, "packagefile %s=%s\n", k, abs(packages[k]))
	}
	for _, line := range extra {
		b.WriteString(line + "\n")
	}
	return os.WriteFile(name, []byte(b.String()), 0o644)
}

func writeEmbedcfg(work, dir string, patterns []string) (string, error) {
	pmap := map[string][]string{}
	files := map[string]string{}
	for _, pattern := range patterns {
		glob, all := strings.CutPrefix(pattern, "all:")
		if _, err := path.Match(glob, ""); err != nil || !validEmbedPattern(glob) {
			return "", fmt.Errorf("invalid embed pattern %q", pattern)
		}
		matches, err := filepath.Glob(filepath.Join(dir, filepath.FromSlash(glob)))
		if err != nil {
			return "", err
		}
		var list []string
		seen := map[string]bool{}
		add := func(file string) {
			rel := filepath.ToSlash(strings.TrimPrefix(strings.TrimPrefix(file, dir), string(filepath.Separator)))
			if seen[rel] {
				return
			}
			seen[rel] = true
			list = append(list, rel)
			files[rel] = abs(file)
		}
		for _, m := range matches {
			info, err := os.Stat(m)
			if err != nil {
				return "", err
			}
			if !info.IsDir() {
				if !info.Mode().IsRegular() {
					return "", fmt.Errorf("cannot embed irregular file %s", m)
				}
				add(m)
				continue
			}
			count := 0
			err = filepath.WalkDir(m, func(p string, d fs.DirEntry, err error) error {
				if err != nil {
					return err
				}
				name := d.Name()
				if p != m && (isBadEmbedName(name) || ((name[0] == '.' || name[0] == '_') && !all)) {
					if d.IsDir() {
						return fs.SkipDir
					}
					return nil
				}
				if d.IsDir() {
					if p != m {
						if _, err := os.Stat(filepath.Join(p, "go.mod")); err == nil {
							return fs.SkipDir
						}
					}
					return nil
				}
				count++
				add(p)
				return nil
			})
			if err != nil {
				return "", err
			}
			if count == 0 {
				return "", fmt.Errorf("pattern %s: cannot embed directory %s: contains no embeddable files", pattern, m)
			}
		}
		if len(list) == 0 {
			return "", fmt.Errorf("pattern %s: no matching files found", pattern)
		}
		sort.Strings(list)
		pmap[pattern] = list
	}
	data, err := json.Marshal(struct {
		Patterns map[string][]string
		Files    map[string]string
	}{pmap, files})
	if err != nil {
		return "", err
	}
	name := filepath.Join(work, "embedcfg")
	return name, os.WriteFile(name, data, 0o644)
}

func validEmbedPattern(p string) bool {
	return p != "." && fs.ValidPath(p)
}

func isBadEmbedName(name string) bool {
	switch name {
	case "", ".bzr", ".hg", ".git", ".svn":
		return true
	}
	return false
}

func buildContext() (*build.Context, error) {
	e, err := env()
	if err != nil {
		return nil, err
	}
	c := build.Default
	c.GOOS = e.GOOS
	c.GOARCH = e.GOARCH
	c.GOROOT = e.GOROOT
	c.CgoEnabled = false
	return &c, nil
}

func listPackage(dir string, srcs []string) (*build.Package, error) {
	c, err := buildContext()
	if err != nil {
		return nil, err
	}
	names := map[string]bool{}
	for _, s := range srcs {
		if filepath.Dir(filepath.Clean(s)) == filepath.Clean(dirOrDot(dir)) {
			names[filepath.Base(s)] = true
		}
	}
	c.ReadDir = func(d string) ([]fs.FileInfo, error) {
		entries, err := os.ReadDir(d)
		if err != nil {
			return nil, err
		}
		var out []fs.FileInfo
		for _, e := range entries {
			if srcs != nil && !names[e.Name()] {
				continue
			}
			info, err := os.Stat(filepath.Join(d, e.Name()))
			if err != nil {
				return nil, err
			}
			out = append(out, info)
		}
		return out, nil
	}
	p, err := c.ImportDir(dirOrDot(dir), 0)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", dirOrDot(dir), err)
	}
	return p, nil
}

func dirOrDot(dir string) string {
	if dir == "" {
		return "."
	}
	return dir
}

func inDir(dir string, names []string) []string {
	out := make([]string, len(names))
	for i, n := range names {
		out[i] = filepath.Join(dirOrDot(dir), n)
	}
	return out
}

type world struct {
	mods     modules
	std      map[string]string
	stdA     map[string]string
	stdNames map[string]bool
	deps     map[string]string
	vetx     map[string]string
	work     string
}

func loadWorld(o *options, withStdArchives bool) (*world, error) {
	mods, err := readModinfo(o.modinfo)
	if err != nil {
		return nil, err
	}
	work, err := tempDir()
	if err != nil {
		return nil, err
	}
	w := &world{mods: mods, deps: map[string]string{}, vetx: map[string]string{}, work: work, stdNames: map[string]bool{}}
	if o.stdX == "" {
		return nil, fmt.Errorf("-std-x is required")
	}
	if w.std, err = packagesIn(o.stdX, filepath.Join(work, "stdx"), ".x"); err != nil {
		return nil, err
	}
	for p := range w.std {
		w.stdNames[p] = true
	}
	if withStdArchives {
		w.stdA = map[string]string{}
		for _, t := range o.stdA {
			got, err := packagesIn(t, filepath.Join(work, "stda"), ".a")
			if err != nil {
				return nil, err
			}
			for k, v := range got {
				w.stdA[k] = v
			}
		}
	}
	for _, x := range o.x {
		_, ip, err := mods.of(pkgDirOf(x))
		if err != nil {
			return nil, err
		}
		w.deps[ip] = x
	}
	for _, x := range o.ext {
		ip, file, ok := strings.Cut(x, "=")
		if !ok {
			return nil, fmt.Errorf("bad -ext %q", x)
		}
		w.deps[ip] = file
	}
	if o.stdVetx != "" {
		if w.vetx, err = packagesIn(o.stdVetx, filepath.Join(work, "stdvetx"), ".vetx"); err != nil {
			return nil, err
		}
	}
	for _, f := range o.vetx {
		_, ip, err := mods.of(pkgDirOf(f))
		if err != nil {
			return nil, err
		}
		w.vetx[ip] = f
	}
	for _, x := range o.extVetx {
		ip, file, ok := strings.Cut(x, "=")
		if !ok {
			return nil, fmt.Errorf("bad -ext-vetx %q", x)
		}
		w.vetx[ip] = file
	}
	return w, nil
}

func pkgDirOf(file string) string {
	d := path.Dir(filepath.ToSlash(file))
	if d == "." {
		return ""
	}
	return d
}

func (w *world) close() { os.RemoveAll(w.work) }

func (w *world) importsFor(skip string) map[string]string {
	out := map[string]string{}
	for k, v := range w.std {
		out[k] = v
	}
	for k, v := range w.deps {
		if k != skip {
			out[k] = v
		}
	}
	return out
}

func (w *world) linkArchives(o *options, skip string) (map[string]string, error) {
	out := map[string]string{}
	for k, v := range w.stdA {
		out[k] = v
	}
	for _, a := range o.a {
		if strings.HasSuffix(a, ".tar") {
			got, err := packagesIn(a, filepath.Join(w.work, "ext"), ".a")
			if err != nil {
				return nil, err
			}
			for k, v := range got {
				out[k] = v
			}
			continue
		}
		_, ip, err := w.mods.of(pkgDirOf(a))
		if err != nil {
			return nil, err
		}
		if ip != skip {
			out[ip] = a
		}
	}
	return out, nil
}

func runCompile(args []string) error {
	o, err := parse("compile", args)
	if err != nil {
		return err
	}
	w, err := loadWorld(o, false)
	if err != nil {
		return err
	}
	defer w.close()
	p, err := listPackage(o.dir, o.srcs)
	var noGo *build.NoGoError
	if o.optional && errors.As(err, &noGo) {
		return writeEmpty(o.out, o.linkobj)
	}
	if err != nil {
		return err
	}
	m, ip, err := w.mods.of(o.dir)
	if err != nil {
		return err
	}
	imports := w.importsFor(ip)
	facts := make(chan error, 1)
	if o.vetxOut != "" {
		go func() {
			facts <- packageFacts(w, ip, o.dir, p.GoFiles, p.Imports, m.goVer, imports, o.vetxOut)
		}()
	} else {
		facts <- nil
	}
	err = compile(compileSpec{importPath: ip, dir: dirOrDot(o.dir), goFiles: inDir(o.dir, p.GoFiles), sFiles: inDir(o.dir, p.SFiles), embeds: p.EmbedPatterns, goVer: m.goVer, trimPrefix: ip, imports: imports, main: p.Name == "main", out: o.out, linkobj: o.linkobj})
	if ferr := <-facts; err == nil {
		err = ferr
	}
	return err
}

func writeEmpty(paths ...string) error {
	for _, p := range paths {
		if p == "" {
			continue
		}
		if err := mkdirFor(p); err != nil {
			return err
		}
		if err := os.WriteFile(p, nil, 0o644); err != nil {
			return err
		}
	}
	return nil
}

func packageFacts(w *world, ip, dir string, goFiles, imps []string, goVer string, available map[string]string, out string) error {
	importMap, packageFile, err := importMapOf(ip, imps, available)
	if err != nil {
		return err
	}
	return runVetTool(vetSpec{importPath: ip, dir: dir, goFiles: inDir(dir, goFiles), importMap: importMap, packageFile: packageFile, packageVetx: w.vetx, standard: w.stdNames, goVersion: goVersionOf(goVer), vetxOnly: true, vetxOutput: out, cfg: filepath.Join(w.work, "facts.cfg")})
}

func runBinary(args []string) error {
	o, err := parse("binary", args)
	if err != nil {
		return err
	}
	w, err := loadWorld(o, true)
	if err != nil {
		return err
	}
	defer w.close()
	p, err := listPackage(o.dir, o.srcs)
	if err != nil {
		return err
	}
	if p.Name != "main" {
		return fmt.Errorf("%s is package %s, not main", dirOrDot(o.dir), p.Name)
	}
	m, ip, err := w.mods.of(o.dir)
	if err != nil {
		return err
	}
	mainA := filepath.Join(w.work, "main.a")
	if err := compile(compileSpec{importPath: ip, dir: dirOrDot(o.dir), goFiles: inDir(o.dir, p.GoFiles), sFiles: inDir(o.dir, p.SFiles), embeds: p.EmbedPatterns, goVer: m.goVer, trimPrefix: ip, imports: w.importsFor(ip), main: true, out: filepath.Join(w.work, "main.x"), linkobj: mainA}); err != nil {
		return err
	}
	archives, err := w.linkArchives(o, ip)
	if err != nil {
		return err
	}
	return link(w, archives, mainA, o.out, m, ip, false)
}

func link(w *world, archives map[string]string, mainA, out string, m module, ip string, test bool) error {
	e, err := env()
	if err != nil {
		return err
	}
	cfg := filepath.Join(w.work, "link.importcfg")
	info := "path\t" + ip + "\nmod\t" + m.path + "\t(devel)\t\nbuild\t-trimpath=true\nbuild\tCGO_ENABLED=0\nbuild\tGOARCH=" + e.GOARCH + "\nbuild\tGOOS=" + e.GOOS + "\n"
	if test {
		info = ""
	}
	var extra []string
	if info != "" {
		start := "\x30\x77\xaf\x0c\x92\x74\x08\x02\x41\xe1\xc1\x07\xe6\xd6\x18\xe6"
		end := "\xf9\x32\x43\x31\x86\x18\x20\x72\x00\x82\x42\x10\x41\x16\xd8\xf2"
		extra = append(extra, "modinfo "+strconv.Quote(start+info+end))
	}
	if err := writeImportcfg(cfg, archives, extra); err != nil {
		return err
	}
	if err := mkdirFor(out); err != nil {
		return err
	}
	args := []string{"-importcfg", cfg, "-buildid=", "-buildmode=exe"}
	if m.godebug != "" {
		args = append(args, "-X=runtime.godebugDefault="+m.godebug)
	}
	if test {
		args = append(args, "-X", "testing.testBinary=1")
	}
	args = append(args, "-o", out, mainA)
	return runTool("link", args...)
}

type testPkg struct {
	pkg    *build.Package
	mod    module
	ip     string
	hasX   bool
	hasInt bool
}

func runTest(args []string) error {
	o, err := parse("test", args)
	if err != nil {
		return err
	}
	w, err := loadWorld(o, true)
	if err != nil {
		return err
	}
	defer w.close()
	t, err := loadTestPkg(w, o)
	if err != nil {
		return err
	}
	work := w.work
	imports := w.importsFor(t.ip)
	internalX := filepath.Join(work, "internal.x")
	internalA := filepath.Join(work, "internal.a")
	if err := compile(compileSpec{importPath: t.ip, dir: dirOrDot(o.dir), goFiles: inDir(o.dir, append(append([]string{}, t.pkg.GoFiles...), t.pkg.TestGoFiles...)), sFiles: inDir(o.dir, t.pkg.SFiles), embeds: append(append([]string{}, t.pkg.EmbedPatterns...), t.pkg.TestEmbedPatterns...), goVer: t.mod.goVer, trimPrefix: t.ip, imports: imports, out: internalX, linkobj: internalA}); err != nil {
		return err
	}
	archives, err := w.linkArchives(o, t.ip)
	if err != nil {
		return err
	}
	archives[t.ip] = internalA
	imports[t.ip] = internalX
	if err := testVariants(w, o, t, imports, archives); err != nil {
		return err
	}
	if t.hasX {
		xtestX := filepath.Join(work, "xtest.x")
		xtestA := filepath.Join(work, "xtest.a")
		if err := compile(compileSpec{importPath: t.ip + "_test", dir: dirOrDot(o.dir), goFiles: inDir(o.dir, t.pkg.XTestGoFiles), embeds: t.pkg.XTestEmbedPatterns, goVer: t.mod.goVer, trimPrefix: t.ip, imports: imports, out: xtestX, linkobj: xtestA}); err != nil {
			return err
		}
		imports[t.ip+"_test"] = xtestX
		archives[t.ip+"_test"] = xtestA
	}
	src, err := testMain(t, o.dir)
	if err != nil {
		return err
	}
	mainGo := filepath.Join(work, "_testmain.go")
	if err := os.WriteFile(mainGo, src, 0o644); err != nil {
		return err
	}
	mainA := filepath.Join(work, "testmain.a")
	if err := compile(compileSpec{importPath: t.ip + ".test", dir: work, goFiles: []string{mainGo}, goVer: t.mod.goVer, trimPrefix: t.ip + ".test", imports: imports, main: true, out: filepath.Join(work, "testmain.x"), linkobj: mainA}); err != nil {
		return err
	}
	return link(w, archives, mainA, o.out, t.mod, t.ip+".test", true)
}

func loadTestPkg(w *world, o *options) (*testPkg, error) {
	p, err := listPackage(o.dir, o.srcs)
	if err != nil {
		return nil, err
	}
	m, ip, err := w.mods.of(o.dir)
	if err != nil {
		return nil, err
	}
	return &testPkg{pkg: p, mod: m, ip: ip, hasX: len(p.XTestGoFiles) > 0, hasInt: len(p.TestGoFiles) > 0}, nil
}

func runVet(args []string) error {
	o, err := parse("vet", args)
	if err != nil {
		return err
	}
	w, err := loadWorld(o, false)
	if err != nil {
		return err
	}
	defer w.close()
	t, err := loadTestPkg(w, o)
	if err != nil {
		return err
	}
	imports := w.importsFor(t.ip)
	vetx := map[string]string{}
	for k, v := range w.vetx {
		if k != t.ip {
			vetx[k] = v
		}
	}
	internal := append(append([]string{}, t.pkg.GoFiles...), t.pkg.TestGoFiles...)
	internalImports := append(append([]string{}, t.pkg.Imports...), t.pkg.TestImports...)
	if len(internal) > 0 {
		if err := vet(w, t, "internal", o.dir, t.ip, inDir(o.dir, internal), inDir(o.dir, t.pkg.SFiles), internalImports, imports, vetx); err != nil {
			return err
		}
		vetx[t.ip] = filepath.Join(w.work, "vet-internal.out")
	}
	if t.hasX {
		internalX := filepath.Join(w.work, "internal.x")
		if len(internal) > 0 {
			if err := compile(compileSpec{importPath: t.ip, dir: dirOrDot(o.dir), goFiles: inDir(o.dir, internal), sFiles: inDir(o.dir, t.pkg.SFiles), embeds: append(append([]string{}, t.pkg.EmbedPatterns...), t.pkg.TestEmbedPatterns...), goVer: t.mod.goVer, trimPrefix: t.ip, imports: imports, out: internalX}); err != nil {
				return err
			}
			imports[t.ip] = internalX
		}
		if err := vet(w, t, "xtest", o.dir, t.ip+"_test", inDir(o.dir, t.pkg.XTestGoFiles), nil, t.pkg.XTestImports, imports, vetx); err != nil {
			return err
		}
	}
	if o.out == "" {
		return nil
	}
	if err := mkdirFor(o.out); err != nil {
		return err
	}
	return os.WriteFile(o.out, []byte(t.ip+" is vetted\n"), 0o644)
}

func vet(w *world, t *testPkg, tag, dir, ip string, goFiles, sFiles, imps []string, available, vetx map[string]string) error {
	importMap, packageFile, err := importMapOf(ip, imps, available)
	if err != nil {
		return err
	}
	return runVetTool(vetSpec{importPath: ip, dir: dir, goFiles: goFiles, nonGoFiles: sFiles, importMap: importMap, packageFile: packageFile, packageVetx: vetx, standard: w.stdNames, goVersion: goVersionOf(t.mod.goVer), vetxOutput: filepath.Join(w.work, "vet-"+tag+".out"), cfg: filepath.Join(w.work, "vet-"+tag+".cfg")})
}

type variantDep struct {
	dir     string
	ip      string
	pkg     *build.Package
	mod     module
	needs   int
	visited bool
}

func testVariants(w *world, o *options, t *testPkg, imports, archives map[string]string) error {
	deps := map[string]*variantDep{}
	for _, a := range o.a {
		if strings.HasSuffix(a, ".tar") {
			continue
		}
		dir := pkgDirOf(a)
		m, ip, err := w.mods.of(dir)
		if err != nil {
			return err
		}
		if ip == t.ip {
			continue
		}
		deps[ip] = &variantDep{dir: dir, ip: ip, mod: m}
	}
	var visit func(d *variantDep) (bool, error)
	visit = func(d *variantDep) (bool, error) {
		if d.visited {
			return d.needs > 0, nil
		}
		d.visited = true
		if d.pkg == nil {
			p, err := listPackage(d.dir, nil)
			if err != nil {
				return false, fmt.Errorf("%s imports the package under test, but its sources are not inputs: %w", d.ip, err)
			}
			d.pkg = p
		}
		d.needs = -1
		for _, imp := range d.pkg.Imports {
			if imp == t.ip {
				d.needs = 1
				continue
			}
			if dep, ok := deps[imp]; ok {
				need, err := visit(dep)
				if err != nil {
					return false, err
				}
				if need {
					d.needs = 1
				}
			}
		}
		return d.needs > 0, nil
	}
	var order []*variantDep
	var topo func(d *variantDep)
	seen := map[string]bool{}
	topo = func(d *variantDep) {
		if seen[d.ip] {
			return
		}
		seen[d.ip] = true
		for _, imp := range d.pkg.Imports {
			if dep, ok := deps[imp]; ok && dep.needs > 0 {
				topo(dep)
			}
		}
		order = append(order, d)
	}
	keys := make([]string, 0, len(deps))
	for k := range deps {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		d := deps[k]
		if dir := d.dir; !hasGoFiles(dir) {
			d.visited = true
			d.needs = -1
			continue
		}
		if _, err := visit(d); err != nil {
			return err
		}
	}
	for _, k := range keys {
		if deps[k].needs > 0 {
			topo(deps[k])
		}
	}
	for i, d := range order {
		x := filepath.Join(w.work, "variant", fmt.Sprintf("%d.x", i))
		a := filepath.Join(w.work, "variant", fmt.Sprintf("%d.a", i))
		if err := compile(compileSpec{importPath: d.ip, dir: dirOrDot(d.dir), goFiles: inDir(d.dir, d.pkg.GoFiles), sFiles: inDir(d.dir, d.pkg.SFiles), embeds: d.pkg.EmbedPatterns, goVer: d.mod.goVer, trimPrefix: d.ip, imports: imports, out: x, linkobj: a}); err != nil {
			return err
		}
		imports[d.ip] = x
		archives[d.ip] = a
	}
	return nil
}

func hasGoFiles(dir string) bool {
	entries, err := os.ReadDir(dirOrDot(dir))
	if err != nil {
		return false
	}
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".go") {
			return true
		}
	}
	return false
}
