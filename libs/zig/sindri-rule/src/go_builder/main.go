package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

type multi []string

func (m *multi) String() string { return strings.Join(*m, ",") }

func (m *multi) Set(v string) error {
	*m = append(*m, v)
	return nil
}

type options struct {
	modinfo  string
	work     string
	dir      string
	out      string
	linkobj  string
	stdX     string
	stdVetx  string
	vetxOut  string
	vetx     multi
	extVetx  multi
	stdA     multi
	x        multi
	ext      multi
	a        multi
	srcs     []string
	external string
	optional bool
}

func main() {
	if len(os.Args) < 2 {
		fail("usage: go-builder <command> [options]")
	}
	cmd, args := os.Args[1], os.Args[2:]
	var err error
	switch cmd {
	case "modinfo":
		err = runModinfo(args)
	case "stdlib":
		err = runStdlib(args)
	case "thirdparty":
		err = runThirdParty(args)
	case "compile":
		err = runCompile(args)
	case "binary":
		err = runBinary(args)
	case "test":
		err = runTest(args)
	case "vet":
		err = runVet(args)
	default:
		err = fmt.Errorf("unknown command %q", cmd)
	}
	if err != nil {
		fail(err.Error())
	}
}

func fail(msg string) {
	fmt.Fprintln(os.Stderr, "go-builder: "+msg)
	os.Exit(1)
}

func parse(name string, args []string) (*options, error) {
	o := &options{}
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.StringVar(&o.modinfo, "modinfo", "", "")
	fs.StringVar(&o.work, "work", "", "")
	fs.StringVar(&o.dir, "dir", "", "")
	fs.StringVar(&o.out, "o", "", "")
	fs.StringVar(&o.linkobj, "linkobj", "", "")
	fs.StringVar(&o.stdX, "std-x", "", "")
	fs.StringVar(&o.external, "external", "", "")
	fs.StringVar(&o.stdVetx, "std-vetx", "", "")
	fs.BoolVar(&o.optional, "optional", false, "")
	fs.StringVar(&o.vetxOut, "vetx-o", "", "")
	fs.Var(&o.vetx, "vetx", "")
	fs.Var(&o.extVetx, "ext-vetx", "")
	fs.Var(&o.stdA, "std-a", "")
	fs.Var(&o.x, "x", "")
	fs.Var(&o.ext, "ext", "")
	fs.Var(&o.a, "a", "")
	if err := fs.Parse(args); err != nil {
		return nil, err
	}
	o.srcs = fs.Args()
	if o.dir == "." {
		o.dir = ""
	}
	return o, nil
}

type goEnv struct {
	GOROOT    string
	GOTOOLDIR string
	GOOS      string
	GOARCH    string
	GOAMD64   string
	GOARM64   string
	GOVERSION string
}

var cachedEnv *goEnv

func env() (*goEnv, error) {
	if cachedEnv != nil {
		return cachedEnv, nil
	}
	out, err := exec.Command("go", "env", "-json", "GOROOT", "GOTOOLDIR", "GOOS", "GOARCH", "GOAMD64", "GOARM64", "GOVERSION").Output()
	if err != nil {
		return nil, fmt.Errorf("go env: %w", err)
	}
	e := &goEnv{}
	if err := json.Unmarshal(out, e); err != nil {
		return nil, fmt.Errorf("go env: %w", err)
	}
	cachedEnv = e
	return e, nil
}

func tool(name string) (string, error) {
	e, err := env()
	if err != nil {
		return "", err
	}
	return filepath.Join(e.GOTOOLDIR, name), nil
}

func run(dir string, name string, args ...string) error {
	c := exec.Command(name, args...)
	c.Dir = dir
	c.Stdout = os.Stderr
	c.Stderr = os.Stderr
	if err := c.Run(); err != nil {
		return fmt.Errorf("%s %s: %w", filepath.Base(name), strings.Join(args, " "), err)
	}
	return nil
}

func runTool(name string, args ...string) error {
	path, err := tool(name)
	if err != nil {
		return err
	}
	return run("", path, args...)
}

func abs(p string) string {
	a, err := filepath.Abs(p)
	if err != nil {
		return p
	}
	return a
}

func tempDir() (string, error) {
	return os.MkdirTemp("", "go-builder")
}
