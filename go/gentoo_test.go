package main

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

func write(t *testing.T, path, data string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestGentooInstalled(t *testing.T) {
	d := t.TempDir()
	write(t, filepath.Join(d, "db/app-misc/foo-bar-1.2.3_p4-r1/PF"), "")
	write(t, filepath.Join(d, "db/x11-libs/gtk+-3.24.0/PF"), "")
	write(t, filepath.Join(d, "world"), "app-misc/foo-bar:0\n")
	var out bytes.Buffer
	if err := gentooInstalled(&out, filepath.Join(d, "db"), filepath.Join(d, "world")); err != nil {
		t.Fatal(err)
	}
	want := "app-misc/foo-bar\t1.2.3_p4-r1\t1\nx11-libs/gtk+\t3.24.0\t0\n"
	if out.String() != want {
		t.Fatalf("got %q", out.String())
	}
}

func TestGentooResolve(t *testing.T) {
	d := t.TempDir()
	write(t, filepath.Join(d, "guru/app-misc/duf/duf-1.ebuild"), "")
	var out bytes.Buffer
	if err := gentooResolve(&out, d, []string{"duf", "app-misc/duf", "nada", "*"}); err != nil {
		t.Fatal(err)
	}
	want := "duf\tportage\napp-misc/duf\tportage\nnada\tnone\n*\tunknown\n"
	if out.String() != want {
		t.Fatalf("got %q", out.String())
	}
}
