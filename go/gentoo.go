package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

var gentooPF = regexp.MustCompile(`^(.+?)-(\d+(?:\.\d+)*[a-z]?(?:_(?:alpha|beta|pre|rc|p)\d*)*(?:-r\d+)?)$`)

var gentooAtom = regexp.MustCompile(`^(?:[A-Za-z0-9_][A-Za-z0-9+_.-]*/)?[A-Za-z0-9_][A-Za-z0-9+_-]*$`)

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func readWorld(path string) (map[string]bool, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return map[string]bool{}, nil
	}
	if err != nil {
		return nil, err
	}
	world := map[string]bool{}
	for _, line := range strings.Split(string(data), "\n") {
		atom, _, _ := strings.Cut(strings.TrimSpace(line), ":")
		if atom != "" {
			world[atom] = true
		}
	}
	return world, nil
}

func gentooInstalled(w io.Writer, db, worldPath string) error {
	world, err := readWorld(worldPath)
	if err != nil {
		return err
	}
	dirs, err := filepath.Glob(filepath.Join(db, "*", "*"))
	if err != nil {
		return err
	}
	sort.Strings(dirs)
	bw := bufio.NewWriter(w)
	count := 0
	for _, dir := range dirs {
		pf := filepath.Base(dir)
		m := gentooPF.FindStringSubmatch(pf)
		if m == nil || strings.HasPrefix(pf, "-") {
			continue
		}
		cat := filepath.Base(filepath.Dir(dir))
		exp := 0
		if world[cat+"/"+m[1]] || world[m[1]] {
			exp = 1
		}
		fmt.Fprintf(bw, "%s/%s\t%s\t%d\n", cat, m[1], m[2], exp)
		count++
	}
	if count == 0 {
		return fmt.Errorf("nenhum pacote encontrado em %s", db)
	}
	return bw.Flush()
}

func gentooResolve(w io.Writer, repos string, names []string) error {
	if len(names) == 0 {
		return errors.New("uso: gentoo resolve PKG...")
	}
	if entries, err := os.ReadDir(repos); err != nil || len(entries) == 0 {
		return fmt.Errorf("repositórios não encontrados em %s", repos)
	}
	bw := bufio.NewWriter(w)
	for _, n := range names {
		where := "unknown"
		if gentooAtom.MatchString(n) {
			pattern := filepath.Join(repos, "*", "*", n, "*.ebuild")
			if strings.Contains(n, "/") {
				pattern = filepath.Join(repos, "*", n, "*.ebuild")
			}
			found, err := filepath.Glob(pattern)
			if err != nil {
				return err
			}
			if len(found) > 0 {
				where = "portage"
			} else {
				where = "none"
			}
		}
		fmt.Fprintf(bw, "%s\t%s\n", n, where)
	}
	return bw.Flush()
}

func runGentoo(args []string) error {
	if len(args) == 0 {
		return errors.New("uso: gentoo installed | resolve PKG...")
	}
	switch args[0] {
	case "installed":
		return gentooInstalled(os.Stdout,
			envOr("ARN_PORTAGE_DB", "/var/db/pkg"),
			envOr("ARN_PORTAGE_WORLD", "/var/lib/portage/world"))
	case "resolve":
		return gentooResolve(os.Stdout, envOr("ARN_PORTAGE_REPOS", "/var/db/repos"), args[1:])
	}
	return fmt.Errorf("comando desconhecido: %s", args[0])
}
