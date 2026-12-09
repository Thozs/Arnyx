package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

var validName = regexp.MustCompile(`^[A-Za-z0-9@._+-]+$`)

const aurChunk = 100

func aurBase() string {
	if u := os.Getenv("ARN_AUR_URL"); u != "" {
		return strings.TrimRight(u, "/")
	}
	return "https://aur.archlinux.org"
}

func pacmanFind(names []string) (map[string]bool, error) {
	quoted := make([]string, len(names))
	for i, n := range names {
		quoted[i] = regexp.QuoteMeta(n)
	}
	cmd := exec.Command("pacman", "-Ssq", "^("+strings.Join(quoted, "|")+")$")
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	var out bytes.Buffer
	cmd.Stdout = &out
	err := cmd.Run()
	if err != nil {
		var ee *exec.ExitError
		if !(errors.As(err, &ee) && ee.ExitCode() == 1 && out.Len() == 0) {
			return nil, err
		}
	}
	return parseNames(&out, names), nil
}

func parseNames(r io.Reader, wanted []string) map[string]bool {
	want := make(map[string]bool, len(wanted))
	for _, n := range wanted {
		want[n] = true
	}
	found := map[string]bool{}
	sc := bufio.NewScanner(r)
	for sc.Scan() {
		if n := strings.TrimSpace(sc.Text()); want[n] {
			found[n] = true
		}
	}
	return found
}

type aurReply struct {
	Type    string `json:"type"`
	Error   string `json:"error"`
	Results []struct {
		Name string `json:"Name"`
	} `json:"results"`
}

func aurFind(names []string) (map[string]bool, error) {
	client := &http.Client{Timeout: 8 * time.Second}
	found := map[string]bool{}
	for start := 0; start < len(names); start += aurChunk {
		end := start + aurChunk
		if end > len(names) {
			end = len(names)
		}
		q := url.Values{}
		for _, n := range names[start:end] {
			q.Add("arg[]", n)
		}
		req, err := http.NewRequest("GET", aurBase()+"/rpc/v5/info?"+q.Encode(), nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", "arn-query/"+version)
		resp, err := client.Do(req)
		if err != nil {
			return nil, err
		}
		var rep aurReply
		err = json.NewDecoder(resp.Body).Decode(&rep)
		resp.Body.Close()
		if err != nil {
			return nil, err
		}
		if resp.StatusCode != http.StatusOK || rep.Type == "error" {
			return nil, fmt.Errorf("AUR RPC: %s %s", resp.Status, rep.Error)
		}
		for _, r := range rep.Results {
			found[r.Name] = true
		}
	}
	return found, nil
}

type finder func([]string) (map[string]bool, error)

func resolve(names []string, pac, aur finder) map[string]string {
	res := make(map[string]string, len(names))
	var valid []string
	for _, n := range names {
		if validName.MatchString(n) {
			valid = append(valid, n)
		} else {
			res[n] = "unknown"
		}
	}
	if len(valid) == 0 {
		return res
	}

	var (
		wg           sync.WaitGroup
		pacSet, aSet map[string]bool
		pacErr, aErr error
	)
	wg.Add(2)
	go func() { defer wg.Done(); pacSet, pacErr = pac(valid) }()
	go func() { defer wg.Done(); aSet, aErr = aur(valid) }()
	wg.Wait()

	for _, n := range valid {
		switch {
		case pacErr != nil:
			res[n] = "unknown"
		case pacSet[n]:
			res[n] = "pacman"
		case aErr != nil:
			res[n] = "unknown"
		case aSet[n]:
			res[n] = "aur"
		default:
			res[n] = "none"
		}
	}
	return res
}

func cmdResolve(w io.Writer, names []string) error {
	if len(names) == 0 {
		return errors.New("uso: resolve PKG...")
	}
	res := resolve(names, pacmanFind, aurFind)
	bw := bufio.NewWriter(w)
	for _, n := range names {
		fmt.Fprintf(bw, "%s\t%s\n", n, res[n])
	}
	return bw.Flush()
}
