package main

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
)

type pkgInfo struct {
	name     string
	version  string
	explicit bool
}

func localDBPath() string {
	if p := os.Getenv("ARN_PACMAN_LOCAL"); p != "" {
		return p
	}
	return "/var/lib/pacman/local"
}

// readDesc lê só %NAME%, %VERSION% e %REASON% do arquivo desc de um
// pacote. %REASON% ausente ou 0 = instalado explicitamente; 1 = dependência.
func readDesc(path string) (pkgInfo, error) {
	f, err := os.Open(path)
	if err != nil {
		return pkgInfo{}, err
	}
	defer f.Close()

	info := pkgInfo{explicit: true}
	cur := ""
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := sc.Text()
		switch {
		case line == "":
			cur = ""
		case cur == "" && len(line) > 2 && line[0] == '%' && line[len(line)-1] == '%':
			cur = line
		default:
			switch cur {
			case "%NAME%":
				info.name = line
			case "%VERSION%":
				info.version = line
			case "%REASON%":
				if strings.TrimSpace(line) != "0" {
					info.explicit = false
				}
			}
		}
	}
	return info, sc.Err()
}

func listInstalled(dir string) ([]pkgInfo, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	var (
		mu  sync.Mutex
		wg  sync.WaitGroup
		out []pkgInfo
	)
	jobs := make(chan string)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for p := range jobs {
				info, err := readDesc(p)
				if err != nil || info.name == "" {
					continue
				}
				mu.Lock()
				out = append(out, info)
				mu.Unlock()
			}
		}()
	}
	for _, e := range entries {
		if e.IsDir() {
			jobs <- filepath.Join(dir, e.Name(), "desc")
		}
	}
	close(jobs)
	wg.Wait()
	sort.Slice(out, func(i, j int) bool { return out[i].name < out[j].name })
	return out, nil
}

// Formato de saída: nome<TAB>versão<TAB>1|0 (1 = explícito) — o mesmo
// que o cache do arn já usa.
func cmdInstalled(w io.Writer, dir string) error {
	pkgs, err := listInstalled(dir)
	if err != nil {
		return err
	}
	if len(pkgs) == 0 {
		return fmt.Errorf("nenhum pacote encontrado em %s", dir)
	}
	bw := bufio.NewWriter(w)
	for _, p := range pkgs {
		exp := 0
		if p.explicit {
			exp = 1
		}
		fmt.Fprintf(bw, "%s\t%s\t%d\n", p.name, p.version, exp)
	}
	return bw.Flush()
}
