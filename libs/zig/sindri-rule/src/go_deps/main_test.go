package main

import (
	"errors"
	"reflect"
	"strings"
	"testing"
)

type fakeTree struct {
	files map[string]string
	mods  map[string]modFile
}

func (f fakeTree) exists(rel string) (bool, error) {
	_, ok := f.files[rel]
	return ok, nil
}

func (f fakeTree) read(rel string) ([]byte, error) {
	data, ok := f.files[rel]
	if !ok {
		return nil, errors.New("no " + rel)
	}
	return []byte(data), nil
}

func (f fakeTree) modFile(rel string) (modFile, error) {
	return f.mods[rel], nil
}

func localReplaceTo(p string) replacement {
	return replacement{Old: modulePath{Path: "example.com/x"}, New: modulePath{Path: p}}
}

func TestLockInputsOfAModuleAreItsGoModAndGoSum(t *testing.T) {
	tree := fakeTree{files: map[string]string{"go.mod": "", "go.sum": ""}}
	got, err := lockInputs(tree, nil, "/r")
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"go.mod", "go.sum"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %q, want %q", got, want)
	}
	got, err = lockInputs(fakeTree{files: map[string]string{"go.mod": ""}}, nil, "/r")
	if err != nil || !reflect.DeepEqual(got, []string{"go.mod"}) {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestLockInputsOfAWorkspaceAddUseModulesAndLocalReplaceTargets(t *testing.T) {
	tree := fakeTree{
		files: map[string]string{"go.work": "", "go.work.sum": "", "app/go.mod": "", "lib/go.mod": "", "lib/go.sum": "", "third_party/ext/go.mod": "", "tools/go.mod": ""},
		mods: map[string]modFile{
			"app/go.mod": {Replace: []replacement{localReplaceTo("../third_party/ext"), {New: modulePath{Path: "example.com/fork", Version: "v1.0.0"}}}},
			"lib/go.mod": {Replace: []replacement{localReplaceTo("../app")}},
		},
	}
	work := &workFile{Use: []workUse{{DiskPath: "./app"}, {DiskPath: "lib"}}, Replace: []replacement{localReplaceTo("./tools")}}
	got, err := lockInputs(tree, work, "/r")
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"app/go.mod", "go.work", "go.work.sum", "lib/go.mod", "lib/go.sum", "third_party/ext/go.mod", "tools/go.mod"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestLockInputsRejectPathsLeavingTheWorkspace(t *testing.T) {
	work := &workFile{Use: []workUse{{DiskPath: "../x"}}}
	_, err := lockInputs(fakeTree{files: map[string]string{"go.work": ""}}, work, "/r")
	if err == nil || err.Error() != "go.work: use ../x leaves the Go workspace at /r" {
		t.Fatalf("got %v", err)
	}
	tree := fakeTree{files: map[string]string{"go.mod": ""}, mods: map[string]modFile{"go.mod": {Replace: []replacement{localReplaceTo("./a/../../b")}}}}
	_, err = lockInputs(tree, nil, "/r")
	if err == nil || err.Error() != "go.mod: replace => ./a/../../b leaves the Go workspace at /r" {
		t.Fatalf("got %v", err)
	}
	tree.mods["go.mod"] = modFile{Replace: []replacement{localReplaceTo("/abs/x")}}
	if _, err = lockInputs(tree, nil, "/r"); err == nil || !strings.Contains(err.Error(), "absolute path") {
		t.Fatalf("got %v", err)
	}
	tree.mods["go.mod"] = modFile{Replace: []replacement{localReplaceTo("./missing")}}
	if _, err = lockInputs(tree, nil, "/r"); err == nil || !strings.Contains(err.Error(), "missing/go.mod does not exist") {
		t.Fatalf("got %v", err)
	}
	if _, err = lockInputs(fakeTree{files: map[string]string{"go.work": ""}}, &workFile{Use: []workUse{{DiskPath: "gone"}}}, "/r"); err == nil {
		t.Fatal("a use dir without go.mod passed")
	}
}

func TestDigestHashesEachSortedInputWithItsContentHash(t *testing.T) {
	tree := fakeTree{files: map[string]string{"go.sum": "x v1 h1:abc=\n", "go.mod": "module example.com/a\n"}}
	got, err := inputsDigest(tree, []string{"go.sum", "go.mod"})
	if err != nil {
		t.Fatal(err)
	}
	if got != "1172fe1b2840a0ecc0b1ef3042632a1fed819b64a9ee17c1ed5a53c7c21a3f44" {
		t.Fatalf("digest %s", got)
	}
	single, _ := inputsDigest(tree, []string{"go.mod"})
	if single != "e1873f208c3d9f8fc6603fab154c8032a71153acdabc27d37d43dd790ffd5d8c" {
		t.Fatalf("digest %s", single)
	}
}

func relUnder(root string) relFunc {
	return func(abs string) (string, error) {
		if abs == root {
			return ".", nil
		}
		return strings.TrimPrefix(abs, root+"/"), nil
	}
}

func TestModuleEntriesNameReplacements(t *testing.T) {
	rel := relUnder("/r")
	cases := []struct {
		m    listedModule
		want string
	}{
		{listedModule{Path: "rsc.io/quote/v3", Version: "v3.1.0"}, "rsc.io/quote/v3@v3.1.0"},
		{listedModule{Path: "a.io/x", Version: "v1.0.0", Replace: &listedModule{Path: "b.io/x", Version: "v1.2.0"}}, "a.io/x@v1.0.0=>b.io/x@v1.2.0"},
		{listedModule{Path: "a.io/x", Version: "v0.0.0", Replace: &listedModule{Path: "../ext", Dir: "/r/third_party/ext"}}, "a.io/x@v0.0.0=>dir:third_party/ext"},
		{listedModule{Path: "a.io/x", Replace: &listedModule{Path: "./ext", Dir: "/r/ext"}}, "a.io/x@=>dir:ext"},
	}
	for _, c := range cases {
		got, err := moduleEntry(&c.m, rel)
		if err != nil || got != c.want {
			t.Errorf("got %q, %v, want %q", got, err, c.want)
		}
	}
}

func goList(t *testing.T, records string) []*listedPackage {
	t.Helper()
	out, err := decodePackages([]byte(records))
	if err != nil {
		t.Fatal(err)
	}
	return out
}

const linuxList = `
{"ImportPath": "fmt", "Standard": true}
{"ImportPath": "testing", "Standard": true}
{"ImportPath": "golang.org/x/text/language", "Dir": "/m/text/language", "Module": {"Path": "golang.org/x/text", "Version": "v0.3.0"}}
{"ImportPath": "rsc.io/quote/v3", "Dir": "/m/quote", "Module": {"Path": "rsc.io/quote/v3", "Version": "v3.1.0"}, "Deps": ["golang.org/x/text/language"]}
{"ImportPath": "example.com/app/greet", "Dir": "/r/greet", "Module": {"Path": "example.com/app", "Main": true}, "Deps": ["fmt"]}
{"ImportPath": "example.com/app", "Dir": "/r", "Module": {"Path": "example.com/app", "Main": true}, "Deps": ["example.com/app/greet", "fmt", "golang.org/x/text/language", "rsc.io/quote/v3"]}
{"ImportPath": "example.com/app/greet [example.com/app/greet.test]", "Dir": "/r/greet", "ForTest": "example.com/app/greet", "Module": {"Path": "example.com/app", "Main": true}, "Deps": ["fmt", "rsc.io/quote/v3"]}
{"ImportPath": "example.com/app/greet.test", "Dir": "/r/greet", "Module": {"Path": "example.com/app", "Main": true}, "Deps": ["example.com/app/greet [example.com/app/greet.test]", "fmt", "golang.org/x/text/language", "rsc.io/quote/v3", "testing"]}
{"ImportPath": "example.com/app/winonly", "Dir": "/r/winonly", "Module": {"Path": "example.com/app", "Main": true}, "Error": {"Err": "build constraints exclude all Go files in /r/winonly"}}
`

const windowsList = `
{"ImportPath": "golang.org/x/sys/windows", "Dir": "/m/sys/windows", "Module": {"Path": "golang.org/x/sys", "Version": "v0.1.0"}}
{"ImportPath": "example.com/app/winonly", "Dir": "/r/winonly", "Module": {"Path": "example.com/app", "Main": true}, "Deps": ["golang.org/x/sys/windows"]}
`

func TestClosuresUniteThirdPartyModulesOverPlatforms(t *testing.T) {
	acc := newAccumulator()
	if err := acc.add(goList(t, linuxList), "linux/amd64", relUnder("/r")); err != nil {
		t.Fatal(err)
	}
	if err := acc.add(goList(t, windowsList), "windows/amd64", relUnder("/r")); err != nil {
		t.Fatal(err)
	}
	quote := []string{"golang.org/x/text@v0.3.0", "rsc.io/quote/v3@v3.1.0"}
	want := map[string]packageDeps{
		".":       {Build: quote, Test: quote},
		"greet":   {Build: []string{}, Test: quote},
		"winonly": {Build: []string{"golang.org/x/sys@v0.1.0"}, Test: []string{"golang.org/x/sys@v0.1.0"}},
	}
	if got := acc.packages(); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestPackageErrorsFailExceptExcludedFilesAndEmbedPatterns(t *testing.T) {
	ok := `{"ImportPath": "example.com/app/e", "Dir": "/r/e", "Module": {"Path": "example.com/app", "Main": true}, "Error": {"Err": "pattern static/*: no matching files found"}}`
	if err := newAccumulator().add(goList(t, ok), "linux/amd64", relUnder("/r")); err != nil {
		t.Fatal(err)
	}
	bad := `{"ImportPath": "example.com/app", "Dir": "/r", "Module": {"Path": "example.com/app", "Main": true}, "DepsErrors": [{"Err": "cannot find module providing package rsc.io/x"}]}`
	err := newAccumulator().add(goList(t, bad), "linux/amd64", relUnder("/r"))
	if err == nil || err.Error() != "example.com/app (linux/amd64): cannot find module providing package rsc.io/x" {
		t.Fatalf("got %v", err)
	}
}

func TestPlatformsAreSortedDeduplicatedAndChecked(t *testing.T) {
	got, err := parsePlatforms("linux/amd64, darwin/arm64,linux/amd64")
	if err != nil || !reflect.DeepEqual(got, []string{"darwin/arm64", "linux/amd64"}) {
		t.Fatalf("got %q, %v", got, err)
	}
	for _, bad := range []string{"linux", "linux/", "a/b/c", ""} {
		if _, err := parsePlatforms(bad); err == nil {
			t.Errorf("%q passed", bad)
		}
	}
}

func TestTheMapIsIndentedWithReadableArrowsAndEmptyLists(t *testing.T) {
	got, err := encodeMap(depsMap{Version: 1, Digest: "d", Inputs: []string{"go.mod"}, Platforms: []string{"linux/amd64"}, Packages: map[string]packageDeps{
		"b": {Build: []string{}, Test: []string{"a.io/x@v1=>dir:x"}},
		".": {Build: []string{}, Test: []string{}},
	}})
	if err != nil {
		t.Fatal(err)
	}
	want := `{
  "sindri_go_deps": 1,
  "digest": "d",
  "inputs": [
    "go.mod"
  ],
  "platforms": [
    "linux/amd64"
  ],
  "packages": {
    ".": {
      "build": [],
      "test": []
    },
    "b": {
      "build": [],
      "test": [
        "a.io/x@v1=>dir:x"
      ]
    }
  }
}
`
	if string(got) != want {
		t.Fatalf("got\n%s", got)
	}
}

func TestCompareNamesWhatChanged(t *testing.T) {
	old, _ := encodeMap(depsMap{Version: 1, Digest: "a", Inputs: []string{"go.mod"}, Platforms: []string{"linux/amd64"}, Packages: map[string]packageDeps{"x": {Build: []string{}, Test: []string{}}, "y": {Build: []string{}, Test: []string{}}}})
	cur, _ := encodeMap(depsMap{Version: 1, Digest: "b", Inputs: []string{"go.mod"}, Platforms: []string{"linux/amd64"}, Packages: map[string]packageDeps{"x": {Build: []string{"m@v1"}, Test: []string{}}, "z": {Build: []string{}, Test: []string{}}}})
	if err := compare("m.json", old, old); err != nil {
		t.Fatal(err)
	}
	err := compare("m.json", old, cur)
	var stale staleError
	if !errors.As(err, &stale) {
		t.Fatalf("got %v", err)
	}
	want := "m.json differs from the regenerated map:\n  digest: the lock files changed\n  packages: x has other modules\n  packages: y is no longer a package\n  packages: z is missing"
	if stale.message != want {
		t.Fatalf("got %q", stale.message)
	}
}
