package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"sort"
	"strings"
)

const formatVersion = 1

const staleExit = 3

var defaultPlatforms = []string{"darwin/amd64", "darwin/arm64", "linux/amd64", "linux/arm64", "windows/amd64"}

type depsMap struct {
	Version   int                    `json:"sindri_go_deps"`
	Digest    string                 `json:"digest"`
	Inputs    []string               `json:"inputs"`
	Platforms []string               `json:"platforms"`
	Packages  map[string]packageDeps `json:"packages"`
}

type packageDeps struct {
	Build []string `json:"build"`
	Test  []string `json:"test"`
}

type modulePath struct {
	Path    string
	Version string
}

type replacement struct {
	Old modulePath
	New modulePath
}

type modFile struct {
	Module  struct{ Path string }
	Replace []replacement
}

type workUse struct {
	DiskPath   string
	ModulePath string
}

type workFile struct {
	Use     []workUse
	Replace []replacement
}

type listedModule struct {
	Path    string
	Version string
	Main    bool
	Dir     string
	Replace *listedModule
}

type packageError struct {
	Err string
}

type listedPackage struct {
	ImportPath string
	Dir        string
	Module     *listedModule
	Deps       []string
	ForTest    string
	Standard   bool
	Error      *packageError
	DepsErrors []*packageError
}

type staleError struct{ message string }

func (e staleError) Error() string { return e.message }

type tree interface {
	exists(rel string) (bool, error)
	read(rel string) ([]byte, error)
	modFile(rel string) (modFile, error)
}

type relFunc func(abs string) (string, error)

func main() {
	if err := run(os.Args[1:], os.Stdout, os.Stderr); err != nil {
		var stale staleError
		if errors.As(err, &stale) {
			fmt.Fprintln(os.Stderr, stale.message)
			os.Exit(staleExit)
		}
		fmt.Fprintf(os.Stderr, "sindri-go-deps: %v\n", err)
		os.Exit(1)
	}
}

func run(args []string, stdout, stderr io.Writer) error {
	flags := flag.NewFlagSet("sindri-go-deps", flag.ContinueOnError)
	flags.SetOutput(stderr)
	write := flags.String("write", "", "write the dependency map to this file")
	check := flags.String("check", "", "check that this file holds the current dependency map")
	platformList := flags.String("platforms", strings.Join(defaultPlatforms, ","), "comma-separated GOOS/GOARCH pairs")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return fmt.Errorf("unexpected arguments %q", flags.Args())
	}
	if (*write == "") == (*check == "") {
		return errors.New("give exactly one of -write <file> or -check <file>")
	}
	platforms, err := parsePlatforms(*platformList)
	if err != nil {
		return err
	}
	cwd, err := os.Getwd()
	if err != nil {
		return err
	}
	root, err := filepath.EvalSymlinks(cwd)
	if err != nil {
		return err
	}
	data, err := generate(root, platforms)
	if err != nil {
		return err
	}
	if *write != "" {
		if err := writeAtomic(*write, data); err != nil {
			return err
		}
		fmt.Fprintf(stdout, "sindri-go-deps: wrote %s\n", *write)
		return nil
	}
	have, err := os.ReadFile(*check)
	if errors.Is(err, os.ErrNotExist) {
		return staleError{message: fmt.Sprintf("%s does not exist", *check)}
	}
	if err != nil {
		return err
	}
	return compare(*check, have, data)
}

func parsePlatforms(list string) ([]string, error) {
	seen := map[string]bool{}
	var out []string
	for _, p := range strings.Split(list, ",") {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		parts := strings.Split(p, "/")
		if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
			return nil, fmt.Errorf("platform %q is not GOOS/GOARCH", p)
		}
		if !seen[p] {
			seen[p] = true
			out = append(out, p)
		}
	}
	if len(out) == 0 {
		return nil, errors.New("-platforms names no platform")
	}
	sort.Strings(out)
	return out, nil
}

func generate(root string, platforms []string) ([]byte, error) {
	disk := diskTree{root: root}
	work, err := workFileOf(root)
	if err != nil {
		return nil, err
	}
	inputs, err := lockInputs(disk, work, root)
	if err != nil {
		return nil, err
	}
	digest, err := inputsDigest(disk, inputs)
	if err != nil {
		return nil, err
	}
	mainModules, err := listMainModules(root)
	if err != nil {
		return nil, err
	}
	rel := func(abs string) (string, error) { return relativeDir(root, abs) }
	acc := newAccumulator()
	for _, platform := range platforms {
		records, err := listPackages(root, mainModules, platform)
		if err != nil {
			return nil, err
		}
		if err := acc.add(records, platform, rel); err != nil {
			return nil, err
		}
	}
	return encodeMap(depsMap{Version: formatVersion, Digest: digest, Inputs: inputs, Platforms: platforms, Packages: acc.packages()})
}

func encodeMap(m depsMap) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(m); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

type diskTree struct{ root string }

func (d diskTree) abs(rel string) string { return filepath.Join(d.root, filepath.FromSlash(rel)) }

func (d diskTree) exists(rel string) (bool, error) {
	_, err := os.Stat(d.abs(rel))
	if err == nil {
		return true, nil
	}
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	return false, err
}

func (d diskTree) read(rel string) ([]byte, error) { return os.ReadFile(d.abs(rel)) }

func (d diskTree) modFile(rel string) (modFile, error) {
	var mf modFile
	err := goJSON(d.root, &mf, "mod", "edit", "-json", d.abs(rel))
	return mf, err
}

func goOutput(dir string, env []string, args ...string) ([]byte, error) {
	cmd := exec.Command("go", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), env...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("go %s: %v\n%s", strings.Join(args, " "), err, strings.TrimSpace(stderr.String()))
	}
	return out, nil
}

func goJSON(dir string, v any, args ...string) error {
	out, err := goOutput(dir, nil, args...)
	if err != nil {
		return err
	}
	return json.Unmarshal(out, v)
}

func workFileOf(root string) (*workFile, error) {
	out, err := goOutput(root, nil, "env", "GOWORK")
	if err != nil {
		return nil, err
	}
	work := strings.TrimSpace(string(out))
	if work == "" || work == "off" {
		return nil, nil
	}
	real, err := filepath.EvalSymlinks(work)
	if err != nil {
		return nil, err
	}
	if filepath.Dir(real) != root {
		return nil, fmt.Errorf("GOWORK %s is not the go.work of %s", work, root)
	}
	var wf workFile
	if err := goJSON(root, &wf, "work", "edit", "-json", real); err != nil {
		return nil, err
	}
	return &wf, nil
}

type localReplace struct {
	from   string
	dir    string
	target modulePath
}

func lockInputs(t tree, work *workFile, root string) ([]string, error) {
	set := map[string]bool{}
	addIfExists := func(rel string) error {
		ok, err := t.exists(rel)
		if ok {
			set[rel] = true
		}
		return err
	}
	var modules []string
	var replaces []localReplace
	if work != nil {
		set["go.work"] = true
		if err := addIfExists("go.work.sum"); err != nil {
			return nil, err
		}
		for _, u := range work.Use {
			d, err := insideRoot(".", u.DiskPath)
			if err != nil {
				return nil, fmt.Errorf("go.work: use %s %v at %s", u.DiskPath, err, root)
			}
			modules = append(modules, d)
		}
		for _, r := range work.Replace {
			replaces = append(replaces, localReplace{from: "go.work", dir: ".", target: r.New})
		}
	} else {
		modules = []string{"."}
	}
	for _, d := range modules {
		mod := joinRel(d, "go.mod")
		if ok, err := t.exists(mod); err != nil {
			return nil, err
		} else if !ok {
			return nil, fmt.Errorf("module %s has no go.mod", d)
		}
		set[mod] = true
		if err := addIfExists(joinRel(d, "go.sum")); err != nil {
			return nil, err
		}
		mf, err := t.modFile(mod)
		if err != nil {
			return nil, err
		}
		for _, r := range mf.Replace {
			replaces = append(replaces, localReplace{from: mod, dir: d, target: r.New})
		}
	}
	for _, r := range replaces {
		if r.target.Version != "" {
			continue
		}
		target, err := insideRoot(r.dir, r.target.Path)
		if err != nil {
			return nil, fmt.Errorf("%s: replace => %s %v at %s", r.from, r.target.Path, err, root)
		}
		mod := joinRel(target, "go.mod")
		if ok, err := t.exists(mod); err != nil {
			return nil, err
		} else if !ok {
			return nil, fmt.Errorf("%s: replace => %s: %s does not exist", r.from, r.target.Path, mod)
		}
		set[mod] = true
	}
	return sortedKeys(set), nil
}

func insideRoot(dir, p string) (string, error) {
	if filepath.IsAbs(p) || path.IsAbs(filepath.ToSlash(p)) {
		return "", errors.New("is an absolute path, which leaves the Go workspace")
	}
	clean := path.Clean(path.Join(dir, filepath.ToSlash(p)))
	if clean == ".." || strings.HasPrefix(clean, "../") {
		return "", errors.New("leaves the Go workspace")
	}
	return clean, nil
}

func joinRel(dir, name string) string {
	if dir == "." || dir == "" {
		return name
	}
	return dir + "/" + name
}

func inputsDigest(t tree, inputs []string) (string, error) {
	sorted := append([]string(nil), inputs...)
	sort.Strings(sorted)
	h := sha256.New()
	for _, p := range sorted {
		data, err := t.read(p)
		if err != nil {
			return "", err
		}
		sum := sha256.Sum256(data)
		fmt.Fprintf(h, "%s\x00%s\n", p, hex.EncodeToString(sum[:]))
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func listMainModules(root string) ([]listedModule, error) {
	out, err := goOutput(root, nil, "list", "-m", "-json")
	if err != nil {
		return nil, err
	}
	var mods []listedModule
	dec := json.NewDecoder(bytes.NewReader(out))
	for {
		var m listedModule
		if err := dec.Decode(&m); err == io.EOF {
			break
		} else if err != nil {
			return nil, err
		}
		if m.Main {
			mods = append(mods, m)
		}
	}
	if len(mods) == 0 {
		return nil, errors.New("go list -m names no main module")
	}
	return mods, nil
}

func listPackages(root string, mainModules []listedModule, platform string) ([]*listedPackage, error) {
	goos, goarch, _ := strings.Cut(platform, "/")
	args := []string{"list", "-e", "-deps", "-test", "-json=ImportPath,Dir,Module,Deps,ForTest,Standard,Error,DepsErrors"}
	for _, m := range mainModules {
		args = append(args, m.Path+"/...")
	}
	out, err := goOutput(root, []string{"GOOS=" + goos, "GOARCH=" + goarch}, args...)
	if err != nil {
		return nil, err
	}
	return decodePackages(out)
}

func decodePackages(data []byte) ([]*listedPackage, error) {
	var out []*listedPackage
	dec := json.NewDecoder(bytes.NewReader(data))
	for {
		p := &listedPackage{}
		if err := dec.Decode(p); err == io.EOF {
			return out, nil
		} else if err != nil {
			return nil, err
		}
		out = append(out, p)
	}
}

func excludedByConstraints(e *packageError) bool {
	return e != nil && strings.Contains(e.Err, "build constraints exclude all Go files")
}

func tolerated(e *packageError) bool {
	if e == nil || excludedByConstraints(e) {
		return true
	}
	return strings.HasPrefix(e.Err, "pattern ") || strings.Contains(e.Err, "go:embed")
}

func packageFailure(p *listedPackage, platform string) error {
	for _, e := range append([]*packageError{p.Error}, p.DepsErrors...) {
		if !tolerated(e) {
			return fmt.Errorf("%s (%s): %s", p.ImportPath, platform, strings.TrimSpace(e.Err))
		}
	}
	return nil
}

func moduleEntry(m *listedModule, rel relFunc) (string, error) {
	entry := m.Path + "@" + m.Version
	r := m.Replace
	if r == nil {
		return entry, nil
	}
	if r.Version != "" {
		return entry + "=>" + r.Path + "@" + r.Version, nil
	}
	dir := r.Dir
	if dir == "" {
		dir = r.Path
	}
	d, err := rel(dir)
	if err != nil {
		return "", err
	}
	return entry + "=>dir:" + d, nil
}

func relativeDir(root, dir string) (string, error) {
	if real, err := filepath.EvalSymlinks(dir); err == nil {
		dir = real
	}
	rel, err := filepath.Rel(root, dir)
	if err != nil {
		return "", err
	}
	return filepath.ToSlash(rel), nil
}

type sets struct {
	build, test map[string]bool
}

type accumulator struct {
	byKey map[string]*sets
}

func newAccumulator() *accumulator {
	return &accumulator{byKey: map[string]*sets{}}
}

func isTestVariant(byPath map[string]*listedPackage, p *listedPackage) bool {
	if p.ForTest != "" || strings.Contains(p.ImportPath, " [") {
		return true
	}
	if !strings.HasSuffix(p.ImportPath, ".test") {
		return false
	}
	under := byPath[strings.TrimSuffix(p.ImportPath, ".test")]
	return under != nil && under.Dir == p.Dir
}

func closure(byPath map[string]*listedPackage, deps []string, rel relFunc, into map[string]bool) error {
	for _, d := range deps {
		p := byPath[d]
		if p == nil || p.Standard || p.Module == nil || p.Module.Main {
			continue
		}
		entry, err := moduleEntry(p.Module, rel)
		if err != nil {
			return err
		}
		into[entry] = true
	}
	return nil
}

func (a *accumulator) add(records []*listedPackage, platform string, rel relFunc) error {
	byPath := map[string]*listedPackage{}
	for _, p := range records {
		if err := packageFailure(p, platform); err != nil {
			return err
		}
		byPath[p.ImportPath] = p
	}
	for _, p := range records {
		if p.Module == nil || !p.Module.Main || isTestVariant(byPath, p) || excludedByConstraints(p.Error) {
			continue
		}
		key, err := rel(p.Dir)
		if err != nil {
			return err
		}
		s := a.byKey[key]
		if s == nil {
			s = &sets{build: map[string]bool{}, test: map[string]bool{}}
			a.byKey[key] = s
		}
		if err := closure(byPath, p.Deps, rel, s.build); err != nil {
			return err
		}
		testDeps := p.Deps
		if t := byPath[p.ImportPath+".test"]; t != nil {
			testDeps = t.Deps
		}
		if err := closure(byPath, testDeps, rel, s.test); err != nil {
			return err
		}
	}
	return nil
}

func (a *accumulator) packages() map[string]packageDeps {
	out := map[string]packageDeps{}
	for key, s := range a.byKey {
		out[key] = packageDeps{Build: sortedKeys(s.build), Test: sortedKeys(s.test)}
	}
	return out
}

func sortedKeys(set map[string]bool) []string {
	out := make([]string, 0, len(set))
	for k := range set {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func writeAtomic(file string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(file), ".sindri-go-deps-*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	defer os.Remove(name)
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Chmod(0o644); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(name, file)
}

func compare(file string, have, want []byte) error {
	if bytes.Equal(have, want) {
		return nil
	}
	return staleError{message: fmt.Sprintf("%s differs from the regenerated map:\n%s", file, describeDiff(have, want))}
}

func describeDiff(have, want []byte) string {
	var old, cur depsMap
	if err := json.Unmarshal(have, &old); err != nil {
		return "  the committed file is not valid JSON: " + err.Error()
	}
	if err := json.Unmarshal(want, &cur); err != nil {
		return "  " + err.Error()
	}
	var lines []string
	if old.Version != cur.Version {
		lines = append(lines, fmt.Sprintf("  sindri_go_deps: %d, want %d", old.Version, cur.Version))
	}
	if strings.Join(old.Inputs, "\n") != strings.Join(cur.Inputs, "\n") {
		lines = append(lines, fmt.Sprintf("  inputs: %q, want %q", old.Inputs, cur.Inputs))
	}
	if old.Digest != cur.Digest {
		lines = append(lines, "  digest: the lock files changed")
	}
	if strings.Join(old.Platforms, ",") != strings.Join(cur.Platforms, ",") {
		lines = append(lines, fmt.Sprintf("  platforms: %q, want %q", old.Platforms, cur.Platforms))
	}
	keys := map[string]bool{}
	for k := range old.Packages {
		keys[k] = true
	}
	for k := range cur.Packages {
		keys[k] = true
	}
	for _, k := range sortedKeys(keys) {
		o, inOld := old.Packages[k]
		c, inCur := cur.Packages[k]
		switch {
		case !inOld:
			lines = append(lines, fmt.Sprintf("  packages: %s is missing", k))
		case !inCur:
			lines = append(lines, fmt.Sprintf("  packages: %s is no longer a package", k))
		case strings.Join(o.Build, " ") != strings.Join(c.Build, " ") || strings.Join(o.Test, " ") != strings.Join(c.Test, " "):
			lines = append(lines, fmt.Sprintf("  packages: %s has other modules", k))
		}
	}
	if len(lines) == 0 {
		lines = append(lines, "  the content matches; the formatting differs")
	}
	return strings.Join(lines, "\n")
}
