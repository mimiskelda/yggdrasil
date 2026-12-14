package main

import (
	"encoding/json"
	"fmt"
	"go/build"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func write(t *testing.T, dir, name, content string) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestModFileReadsModuleGoAndGodebug(t *testing.T) {
	dir := t.TempDir()
	p := write(t, dir, "go.mod", "module \"example.com/m\" // c\n\ngo 1.24.2\n\ngodebug (\n\tpanicnil=1\n)\ngodebug x509sha1=1\nrequire (\n\tfoo.io/x v1.0.0\n)\n")
	m, err := parseModFile(p)
	if err != nil {
		t.Fatal(err)
	}
	want := modFile{module: "example.com/m", goVer: "1.24.2", godebug: []string{"panicnil=1", "x509sha1=1"}}
	if !reflect.DeepEqual(m, want) {
		t.Fatalf("got %+v, want %+v", m, want)
	}
}

func TestModulesMapDirectoriesToImportPaths(t *testing.T) {
	ms := modules{{dir: "", path: "example.com/root"}, {dir: "libs/x", path: "example.com/x"}}
	cases := map[string]string{"": "example.com/root", "apps/a": "example.com/root/apps/a", "libs/x": "example.com/x", "libs/x/y": "example.com/x/y", "libs/xy": "example.com/root/libs/xy"}
	for dir, want := range cases {
		_, got, err := ms.of(dir)
		if err != nil || got != want {
			t.Errorf("of(%q) = %q, %v; want %q", dir, got, err, want)
		}
	}
	if _, _, err := (modules{{dir: "libs/x", path: "example.com/x"}}).of("apps"); err == nil {
		t.Error("a directory outside every module resolved")
	}
}

func TestLangFlagKeepsMajorAndMinor(t *testing.T) {
	for in, want := range map[string]string{"1.25": "-lang=go1.25", "1.24.3": "-lang=go1.24", "1.21rc1": "-lang=go1.21rc1"} {
		if got := langFlag(in); got != want {
			t.Errorf("langFlag(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestExportDataKeepsOnlyThePackageDefinition(t *testing.T) {
	dir := t.TempDir()
	member := func(name, data string) string {
		h := name + strings.Repeat(" ", 16-len(name)) + "0           0     0     644     " + fmt.Sprintf("%-10d", len(data)) + "`\n"
		if len(data)%2 == 1 {
			data += "\n"
		}
		return h + data
	}
	archive := arMagic + member("__.PKGDEF", "go object exports") + member("_go_.o", "machine code!")
	p := write(t, dir, "p.a", archive)
	got, err := exportData(p)
	if err != nil {
		t.Fatal(err)
	}
	if want := arMagic + member("__.PKGDEF", "go object exports"); string(got) != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	if _, err := exportData(write(t, dir, "q.a", arMagic+member("_go_.o", "x"))); err == nil {
		t.Fatal("an archive without export data was accepted")
	}
}

func TestTarRoundTripIsSortedAndReproducible(t *testing.T) {
	dir := t.TempDir()
	a := filepath.Join(dir, "a.tar")
	b := filepath.Join(dir, "b.tar")
	entries := []tarEntry{{name: "z/p.a", data: []byte("z")}, {name: "a/q.a", data: []byte("a")}}
	if err := writeTar(a, entries); err != nil {
		t.Fatal(err)
	}
	if err := writeTar(b, []tarEntry{entries[1], entries[0]}); err != nil {
		t.Fatal(err)
	}
	da, _ := os.ReadFile(a)
	db, _ := os.ReadFile(b)
	if string(da) != string(db) {
		t.Fatal("the same entries in another order gave another archive")
	}
	got, err := packagesIn(a, filepath.Join(dir, "out"), ".a")
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got["z/p"] == "" || got["a/q"] == "" {
		t.Fatalf("got %v", got)
	}
}

func TestEmbedcfgResolvesFilesDirectoriesAndHiddenNames(t *testing.T) {
	dir := t.TempDir()
	write(t, dir, "a.txt", "a")
	write(t, dir, "static/b.txt", "b")
	write(t, dir, "static/.hidden", "h")
	write(t, dir, "static/_skip", "s")
	write(t, dir, "static/nested/go.mod", "module n\n")
	write(t, dir, "static/nested/c.txt", "c")
	work := t.TempDir()
	cfg, err := writeEmbedcfg(work, dir, []string{"*.txt", "static", "all:static"})
	if err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile(cfg)
	var got struct {
		Patterns map[string][]string
		Files    map[string]string
	}
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	want := map[string][]string{"*.txt": {"a.txt"}, "static": {"static/b.txt"}, "all:static": {"static/.hidden", "static/_skip", "static/b.txt"}}
	if !reflect.DeepEqual(got.Patterns, want) {
		t.Fatalf("patterns %v, want %v", got.Patterns, want)
	}
	if got.Files["static/b.txt"] != filepath.Join(dir, "static/b.txt") {
		t.Fatalf("files %v", got.Files)
	}
	if _, err := writeEmbedcfg(work, dir, []string{"missing/*"}); err == nil {
		t.Fatal("a pattern matching nothing was accepted")
	}
	if _, err := writeEmbedcfg(work, dir, []string{"../a.txt"}); err == nil {
		t.Fatal("a pattern leaving the package was accepted")
	}
}

func TestTestMainListsTestsBenchmarksFuzzExamplesAndTestMain(t *testing.T) {
	dir := t.TempDir()
	write(t, dir, "p_test.go", `package p

import "testing"

func TestA(t *testing.T)      {}
func Testlower(t *testing.T)  {}
func TestMain(m *testing.M)   {}
func BenchmarkB(b *testing.B) {}
func FuzzF(f *testing.F)      {}
func helper(t *testing.T)     {}

func ExampleOut() {
	// Output: hi
}

func ExampleNoOutput() {}
`)
	write(t, dir, "x_test.go", `package p_test

import "testing"

func TestX(t *testing.T) {}
`)
	tp := &testPkg{ip: "example.com/p", mod: module{path: "example.com"}, hasInt: true, hasX: true}
	tp.pkg = &build.Package{TestGoFiles: []string{"p_test.go"}, XTestGoFiles: []string{"x_test.go"}}
	src, err := testMain(tp, dir)
	if err != nil {
		t.Fatal(err)
	}
	s := string(src)
	for _, want := range []string{
		`_test "example.com/p"`,
		`_xtest "example.com/p_test"`,
		`{"TestA", _test.TestA}`,
		`{"TestX", _xtest.TestX}`,
		`{"BenchmarkB", _test.BenchmarkB}`,
		`{"FuzzF", _test.FuzzF}`,
		`{"ExampleOut", _test.ExampleOut, "hi\n", false}`,
		`_test.TestMain(m)`,
		`testdeps.ImportPath = "example.com/p"`,
	} {
		if !strings.Contains(s, want) {
			t.Errorf("testmain lacks %s:\n%s", want, s)
		}
	}
	for _, unwanted := range []string{"Testlower", "helper", "ExampleNoOutput"} {
		if strings.Contains(s, unwanted) {
			t.Errorf("testmain lists %s:\n%s", unwanted, s)
		}
	}
}

func TestCompileNamesAnImportNoDepCompiles(t *testing.T) {
	dir := t.TempDir()
	f := write(t, dir, "a.go", "package a\n\nimport (\n\t\"fmt\"\n\t\"example.com/gen/v1\"\n)\n\nvar _ = fmt.Sprint\nvar _ = v1.X\n")
	err := checkImports(compileSpec{importPath: "example.com/a", goFiles: []string{f}, imports: map[string]string{"fmt": "fmt.x"}})
	if err == nil || !strings.Contains(err.Error(), `import "example.com/gen/v1" is not compiled by any dep of this target`) {
		t.Fatalf("got %v", err)
	}
	if err := checkImports(compileSpec{importPath: "example.com/a", goFiles: []string{f}, imports: map[string]string{"fmt": "fmt.x", "example.com/gen/v1": "v1.x"}}); err != nil {
		t.Fatal(err)
	}
}

func stdExportTar(t *testing.T, dest string, roots ...string) {
	t.Helper()
	stdTars(t, dest, "", roots...)
}

func stdTars(t *testing.T, dest, archives string, roots ...string) {
	t.Helper()
	pkgs, err := goList("", append([]string{"-export", "-deps", "-trimpath", "-json=ImportPath,Export"}, roots...)...)
	if err != nil {
		t.Fatal(err)
	}
	var xs, as []tarEntry
	for _, p := range pkgs {
		if p.Export == "" {
			continue
		}
		x, err := exportData(p.Export)
		if err != nil {
			t.Fatal(err)
		}
		xs = append(xs, tarEntry{name: p.ImportPath + ".x", data: x})
		as = append(as, tarEntry{name: p.ImportPath + ".a", path: p.Export})
	}
	if err := writeTar(dest, xs); err != nil {
		t.Fatal(err)
	}
	if archives == "" {
		return
	}
	if err := writeTar(archives, as); err != nil {
		t.Fatal(err)
	}
}

func TestVetSeesPrintfWrappersOfAnotherPackageThroughItsFacts(t *testing.T) {
	ws := t.TempDir()
	t.Chdir(ws)
	stdExportTar(t, "std.x.tar", "fmt")
	write(t, ws, "modinfo", "\texample.com/m\t1.25\t\n")
	write(t, ws, "lib/lib.go", "package lib\n\nimport \"fmt\"\n\nfunc Logf(format string, args ...any) {\n\tfmt.Printf(format, args...)\n}\n")
	write(t, ws, "good/good.go", "package good\n\nimport \"example.com/m/lib\"\n\nfunc Run() {\n\tlib.Logf(\"%d\", 1)\n}\n")
	write(t, ws, "bad/bad.go", "package bad\n\nimport \"example.com/m/lib\"\n\nfunc Run() {\n\tlib.Logf(\"%d\", \"one\")\n}\n")
	common := []string{"-modinfo", "modinfo", "-std-x", "std.x.tar"}
	if err := runCompile(append(common, "-dir", "lib", "-o", "lib/lib.x", "-linkobj", "lib/lib.a", "-vetx-o", "lib/lib.vetx", "lib/lib.go")); err != nil {
		t.Fatal(err)
	}
	first, err := os.ReadFile("lib/lib.vetx")
	if err != nil || len(first) == 0 {
		t.Fatalf("lib has no facts: %v", err)
	}
	if err := runCompile(append(common, "-dir", "lib", "-o", "lib/again.x", "-vetx-o", "lib/again.vetx", "lib/lib.go")); err != nil {
		t.Fatal(err)
	}
	if again, _ := os.ReadFile("lib/again.vetx"); string(again) != string(first) {
		t.Fatal("the same package gave other facts")
	}
	if err := runVet(append(common, "-x", "lib/lib.x", "-dir", "bad", "bad/bad.go")); err != nil {
		t.Fatalf("without facts vet cannot see the wrapper, yet it failed: %v", err)
	}
	withFacts := append(common, "-x", "lib/lib.x", "-vetx", "lib/lib.vetx")
	if err := runVet(append(withFacts, "-dir", "good", "good/good.go")); err != nil {
		t.Fatalf("a correct call failed vet: %v", err)
	}
	if err := runVet(append(withFacts, "-dir", "bad", "bad/bad.go")); err == nil {
		t.Fatal("vet missed a bad format passed to a printf wrapper in another package")
	}
}

func TestCrossBuildsLinkForTheRequestedPlatformAndSkipPackagesItExcludes(t *testing.T) {
	ws := t.TempDir()
	t.Chdir(ws)
	t.Setenv("GOOS", "darwin")
	t.Setenv("GOARCH", "arm64")
	cachedEnv = nil
	t.Cleanup(func() { cachedEnv = nil })
	stdTars(t, "std.x.tar", "std.a.tar", "fmt")
	write(t, ws, "modinfo", "\texample.com/m\t1.25\t\n")
	write(t, ws, "linuxonly/l_linux.go", "package linuxonly\n\nfunc X() {}\n")
	write(t, ws, "cmd/main.go", "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tfmt.Println(\"hi\")\n}\n")
	common := []string{"-modinfo", "modinfo", "-std-x", "std.x.tar"}
	lib := append(append([]string{}, common...), "-dir", "linuxonly", "-o", "linuxonly/l.x", "-linkobj", "linuxonly/l.a", "linuxonly/l_linux.go")
	if err := runCompile(lib); err == nil {
		t.Fatal("a package with no files for the platform compiled without -optional")
	}
	if err := runCompile(append([]string{"-optional"}, lib...)); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat("linuxonly/l.x"); err != nil || info.Size() != 0 {
		t.Fatalf("an excluded package gave export data: %v", err)
	}
	if err := runBinary(append(common, "-std-a", "std.a.tar", "-dir", "cmd", "-o", "bin/hello", "cmd/main.go")); err != nil {
		t.Fatal(err)
	}
	bin, err := os.ReadFile("bin/hello")
	if err != nil {
		t.Fatal(err)
	}
	if len(bin) < 4 || string(bin[:4]) != "\xcf\xfa\xed\xfe" {
		t.Fatalf("bin/hello is not a 64-bit Mach-O binary: % x", bin[:4])
	}
}
