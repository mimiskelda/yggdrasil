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
