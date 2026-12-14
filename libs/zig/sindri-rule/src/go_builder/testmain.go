package main

import (
	"bytes"
	"go/ast"
	"go/doc"
	"go/parser"
	"go/token"
	"strings"
	"text/template"
	"unicode"
	"unicode/utf8"
)

type testFunc struct {
	Package string
	Name    string
}

type testExample struct {
	Package   string
	Name      string
	Output    string
	Unordered bool
}

type testMainData struct {
	ImportPath  string
	ModulePath  string
	ImportTest  bool
	NeedTest    bool
	ImportXtest bool
	NeedXtest   bool
	TestMain    *testFunc
	Tests       []testFunc
	Benchmarks  []testFunc
	FuzzTargets []testFunc
	Examples    []testExample
}

var testMainTmpl = template.Must(template.New("main").Parse(`package main

import (
	"os"
{{- if .TestMain}}
	"reflect"
{{- end}}
	"testing"
	"testing/internal/testdeps"
{{- if .ImportTest}}
	{{if .NeedTest}}_test{{else}}_{{end}} {{printf "%q" .ImportPath}}
{{- end}}
{{- if .ImportXtest}}
	{{if .NeedXtest}}_xtest{{else}}_{{end}} {{printf "%s_test" .ImportPath | printf "%q"}}
{{- end}}
)

var tests = []testing.InternalTest{
{{- range .Tests}}
	{"{{.Name}}", {{.Package}}.{{.Name}}},
{{- end}}
}

var benchmarks = []testing.InternalBenchmark{
{{- range .Benchmarks}}
	{"{{.Name}}", {{.Package}}.{{.Name}}},
{{- end}}
}

var fuzzTargets = []testing.InternalFuzzTarget{
{{- range .FuzzTargets}}
	{"{{.Name}}", {{.Package}}.{{.Name}}},
{{- end}}
}

var examples = []testing.InternalExample{
{{- range .Examples}}
	{"{{.Name}}", {{.Package}}.{{.Name}}, {{printf "%q" .Output}}, {{.Unordered}}},
{{- end}}
}

func init() {
	testdeps.ModulePath = {{printf "%q" .ModulePath}}
	testdeps.ImportPath = {{printf "%q" .ImportPath}}
}

func main() {
	m := testing.MainStart(testdeps.TestDeps{}, tests, benchmarks, fuzzTargets, examples)
{{- with .TestMain}}
	{{.Package}}.{{.Name}}(m)
	os.Exit(int(reflect.ValueOf(m).Elem().FieldByName("exitCode").Int()))
{{- else}}
	os.Exit(m.Run())
{{- end}}
}
`))

func testMain(t *testPkg, dir string) ([]byte, error) {
	d := &testMainData{ImportPath: t.ip, ModulePath: t.mod.path, ImportTest: t.hasInt, ImportXtest: t.hasX}
	if err := scanTests(d, "_test", inDir(dir, t.pkg.TestGoFiles), &d.NeedTest); err != nil {
		return nil, err
	}
	if err := scanTests(d, "_xtest", inDir(dir, t.pkg.XTestGoFiles), &d.NeedXtest); err != nil {
		return nil, err
	}
	var b bytes.Buffer
	if err := testMainTmpl.Execute(&b, d); err != nil {
		return nil, err
	}
	return b.Bytes(), nil
}

func scanTests(d *testMainData, pkg string, files []string, need *bool) error {
	fset := token.NewFileSet()
	var parsed []*ast.File
	for _, f := range files {
		file, err := parser.ParseFile(fset, f, nil, parser.ParseComments|parser.SkipObjectResolution)
		if err != nil {
			return err
		}
		parsed = append(parsed, file)
		for _, decl := range file.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Recv != nil || fn.Type.TypeParams != nil {
				continue
			}
			name := fn.Name.Name
			switch {
			case name == "TestMain":
				if isTestFunc(fn, "T") {
					d.Tests = append(d.Tests, testFunc{pkg, name})
					*need = true
					continue
				}
				if isTestFunc(fn, "M") {
					d.TestMain = &testFunc{pkg, name}
					*need = true
				}
			case isTest(name, "Test") && isTestFunc(fn, "T"):
				d.Tests = append(d.Tests, testFunc{pkg, name})
				*need = true
			case isTest(name, "Benchmark") && isTestFunc(fn, "B"):
				d.Benchmarks = append(d.Benchmarks, testFunc{pkg, name})
				*need = true
			case isTest(name, "Fuzz") && isTestFunc(fn, "F"):
				d.FuzzTargets = append(d.FuzzTargets, testFunc{pkg, name})
				*need = true
			}
		}
	}
	for _, e := range doc.Examples(parsed...) {
		if e.Output == "" && !e.EmptyOutput {
			continue
		}
		d.Examples = append(d.Examples, testExample{Package: pkg, Name: "Example" + e.Name, Output: e.Output, Unordered: e.Unordered})
		*need = true
	}
	return nil
}

func isTestFunc(fn *ast.FuncDecl, arg string) bool {
	if fn.Type.Results != nil && len(fn.Type.Results.List) > 0 || fn.Type.Params.List == nil || len(fn.Type.Params.List) != 1 || len(fn.Type.Params.List[0].Names) > 1 {
		return false
	}
	ptr, ok := fn.Type.Params.List[0].Type.(*ast.StarExpr)
	if !ok {
		return false
	}
	if name, ok := ptr.X.(*ast.Ident); ok && name.Name == arg {
		return true
	}
	if sel, ok := ptr.X.(*ast.SelectorExpr); ok && sel.Sel.Name == arg {
		return true
	}
	return false
}

func isTest(name, prefix string) bool {
	rest, ok := strings.CutPrefix(name, prefix)
	if !ok {
		return false
	}
	if rest == "" {
		return true
	}
	r, _ := utf8.DecodeRuneInString(rest)
	return !unicode.IsLower(r)
}
