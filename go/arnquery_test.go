package main

import (
	"bytes"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func mkpkg(t *testing.T, root, dir, desc string) {
	t.Helper()
	p := filepath.Join(root, dir)
	if err := os.MkdirAll(p, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(p, "desc"), []byte(desc), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestInstalled(t *testing.T) {
	root := t.TempDir()
	os.WriteFile(filepath.Join(root, "ALPM_DB_VERSION"), []byte("9\n"), 0o644)
	mkpkg(t, root, "bash-5.2-1", "%NAME%\nbash\n\n%VERSION%\n5.2-1\n\n%DESC%\n%weird%\n\n")
	mkpkg(t, root, "glibc-2.40-2", "%NAME%\nglibc\n\n%VERSION%\n1:2.40-2\n\n%REASON%\n1\n\n")
	mkpkg(t, root, "foo-1-1", "%NAME%\nfoo\n\n%VERSION%\n1-1\n\n%REASON%\n0\n\n")
	var buf bytes.Buffer
	if err := cmdInstalled(&buf, root); err != nil {
		t.Fatal(err)
	}
	want := "bash\t5.2-1\t1\nfoo\t1-1\t1\nglibc\t1:2.40-2\t0\n"
	if buf.String() != want {
		t.Fatalf("got %q want %q", buf.String(), want)
	}
}

func TestInstalledEmptyIsError(t *testing.T) {
	if err := cmdInstalled(&bytes.Buffer{}, t.TempDir()); err == nil {
		t.Fatal("esperava erro com banco vazio")
	}
}

func set(n ...string) map[string]bool {
	m := map[string]bool{}
	for _, x := range n {
		m[x] = true
	}
	return m
}

func TestResolve(t *testing.T) {
	pac := func([]string) (map[string]bool, error) { return set("firefox"), nil }
	aur := func([]string) (map[string]bool, error) { return set("firefox-bin", "firefox"), nil }
	got := resolve([]string{"firefox", "firefox-bin", "nada", "a b"}, pac, aur)
	want := map[string]string{"firefox": "pacman", "firefox-bin": "aur", "nada": "none", "a b": "unknown"}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s: got %q want %q", k, got[k], v)
		}
	}
}

func TestResolveErrors(t *testing.T) {
	boom := func([]string) (map[string]bool, error) { return nil, errors.New("x") }
	ok := func([]string) (map[string]bool, error) { return set("a"), nil }
	// AUR fora do ar: o que está no repo oficial ainda resolve
	got := resolve([]string{"a", "b"}, ok, boom)
	if got["a"] != "pacman" || got["b"] != "unknown" {
		t.Errorf("aur fora: %v", got)
	}
	// pacman falhou: não dá pra decidir nada
	got = resolve([]string{"a"}, boom, ok)
	if got["a"] != "unknown" {
		t.Errorf("pacman falhou: %v", got)
	}
}

func TestAurFind(t *testing.T) {
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if r.URL.Path != "/rpc/v5/info" || len(r.URL.Query()["arg[]"]) != 3 {
			t.Errorf("requisição inesperada: %s", r.URL)
		}
		w.Write([]byte(`{"resultcount":1,"results":[{"Name":"firefox-bin"}],"type":"multiinfo","version":5}`))
	}))
	defer srv.Close()
	t.Setenv("ARN_AUR_URL", srv.URL)
	got, err := aurFind([]string{"firefox-bin", "x", "y"})
	if err != nil || !got["firefox-bin"] || got["x"] || calls != 1 {
		t.Fatalf("got=%v err=%v calls=%d", got, err, calls)
	}
}

func TestAurFindError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"type":"error","error":"Too many package results.","results":[]}`))
	}))
	defer srv.Close()
	t.Setenv("ARN_AUR_URL", srv.URL)
	if _, err := aurFind([]string{"a"}); err == nil {
		t.Fatal("esperava erro")
	}
}

func TestParseNamesOnlyExact(t *testing.T) {
	got := parseNames(strings.NewReader("firefox\nfirefox-esr\n"), []string{"firefox", "zzz"})
	if !got["firefox"] || got["firefox-esr"] || got["zzz"] {
		t.Fatalf("%v", got)
	}
}
