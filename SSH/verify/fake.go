// Test only. Fake vault uses a Unix socket. The SSH transport uses TCP loopback.
// This program accepts no endpoint, username, key path or command from the user.
package main

import (
	"io"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"time"
)

const vault = "aaaaaaaaaaaaaaaaaaaaaaaaaa"
const item = "bbbbbbbbbbbbbbbbbbbbbbbbbb"
const username = "fixture-readonly"
const command = "1passagent-status-v1"
const answer = "1PA-STATUS-1 Darwin 7200 10485760 5242880\n"
const limit = 16384

func local(name string) string { return filepath.Join(os.Getenv("HOME"), name) }
func dial(name string) (net.Conn, error) {
	c, err := net.DialTimeout("unix", local(name), 2*time.Second)
	if err == nil {
		err = c.SetDeadline(time.Now().Add(4 * time.Second))
	}
	return c, err
}

// Run only as the test double expected by the unmodified service-account path.
func fakeProvider() bool {
	exe, e := os.Executable()
	if e != nil || !slices.Equal(os.Args[1:], []string{"--exec", "fixture", exe, "item", "get", item, "--vault", vault, "--format", "json"}) || os.Getenv("OP_CACHE") != "false" {
		return false
	}
	c, err := dial("mock.sock")
	if err != nil {
		return false
	}
	defer c.Close()
	n, err := io.Copy(os.Stdout, io.LimitReader(c, 32768))
	return err == nil && n > 0
}
func main() {
	if syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{Cur: 0, Max: 0}) != nil {
		os.Exit(90)
	}
	ok := false
	if len(os.Args) == 2 && os.Args[1] == "--test" {
		ok = testAll()
	} else if strings.HasPrefix(filepath.Base(os.Getenv("HOME")), "fixture-") {
		switch {
		case len(os.Args) > 1 && os.Args[1] == "--exec":
			ok = fakeProvider()
		default:
			os.WriteFile(local("unexpected"), nil, 0600)
		}
	}
	if !ok {
		os.Exit(1)
	}
}
