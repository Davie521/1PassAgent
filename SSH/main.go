// Restricted client for the 1PassAgent broker. No SSH agent, shell, or ~/.ssh/config.
package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"net/netip"
	"os"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/crypto/ssh"
)

type endpoint struct {
	Alias   string `json:"alias"`
	Address string `json:"address"`
	User    string `json:"user"`
	Port    int    `json:"port"`
	Server  string `json:"server"`
	Client  string `json:"client"`
}
type request struct {
	Target    endpoint `json:"target"`
	Operation string   `json:"operation"`
	Key       string   `json:"key"`
}

var account = regexp.MustCompile(`^[a-z_][a-z0-9_-]{0,30}$`)
var aliasName = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,38}$`)

func parsePublic(s string) ssh.PublicKey {
	b, e := base64.StdEncoding.Strict().DecodeString(s)
	if e != nil || len(b) != 51 {
		return nil
	}
	k, e := ssh.ParsePublicKey(b)
	if e != nil || k.Type() != ssh.KeyAlgoED25519 {
		return nil
	}
	return k
}

type limited []byte

func (o *limited) Write(p []byte) (int, error) {
	if len(*o)+len(p) > 1024 {
		return 0, io.ErrShortBuffer
	}
	*o = append(*o, p...)
	return len(p), nil
}

// Accept only the fixed telemetry protocol, never command text or server diagnostics.
func validate(b []byte) bool {
	fields := strings.Fields(string(b))
	if len(fields) != 5 || fields[0] != "1PA-STATUS-1" || fields[1] != "Darwin" {
		return false
	}
	for _, s := range fields[2:] {
		n, e := strconv.ParseUint(s, 10, 52)
		if e != nil || strconv.FormatUint(n, 10) != s {
			return false
		}
	}
	up, _ := strconv.ParseUint(fields[2], 10, 52)
	total, _ := strconv.ParseUint(fields[3], 10, 52)
	free, _ := strconv.ParseUint(fields[4], 10, 52)
	return up < 3155760000 && total > 0 && free <= total && string(b) == strings.Join(fields, " ")+"\n"
}

type dialer func(string) (net.Conn, error)

func run(q request, dial dialer, out io.Writer) int {
	t := q.Target
	ip, err := netip.ParseAddr(t.Address)
	if err != nil || ip.Zone() != "" || ip.IsUnspecified() || ip.IsMulticast() || t.Port < 1 || t.Port > 65535 ||
		!aliasName.MatchString(t.Alias) || !account.MatchString(t.User) || q.Operation != "status" {
		return 10
	}
	host, client := parsePublic(t.Server), parsePublic(t.Client)
	if host == nil || client == nil || bytes.Equal(host.Marshal(), client.Marshal()) {
		return 10
	}
	if !strings.HasPrefix(q.Key, "-----BEGIN OPENSSH PRIVATE KEY-----\n") ||
		!strings.HasSuffix(q.Key, "\n-----END OPENSSH PRIVATE KEY-----") ||
		strings.Count(q.Key, "-----BEGIN") != 1 || len(q.Key) > 4096 {
		return 11
	}
	data := []byte(q.Key + "\n")
	defer clear(data)
	raw, err := ssh.ParseRawPrivateKey(data)
	if err != nil {
		return 11
	}
	var key ed25519.PrivateKey
	switch v := raw.(type) {
	case *ed25519.PrivateKey:
		key = *v
	case ed25519.PrivateKey:
		key = v
	default:
		return 11
	}
	defer clear(key)
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil || !bytes.Equal(client.Marshal(), signer.PublicKey().Marshal()) {
		return 11
	}
	addr := net.JoinHostPort(ip.String(), strconv.Itoa(t.Port))
	conn, err := dial(addr)
	if err != nil {
		return 12
	}
	defer conn.Close()
	if conn.SetDeadline(time.Now().Add(10*time.Second)) != nil {
		return 12
	}
	matched := false
	cfg := ssh.ClientConfig{User: t.User, Auth: []ssh.AuthMethod{ssh.PublicKeys(signer)}, HostKeyAlgorithms: []string{ssh.KeyAlgoED25519},
		HostKeyCallback: func(n string, a net.Addr, k ssh.PublicKey) error {
			e := ssh.FixedHostKey(host)(n, a, k)
			matched = e == nil
			return e
		}}
	c, ch, r, err := ssh.NewClientConn(conn, addr, &cfg)
	if err != nil {
		if !matched {
			return 13
		}
		return 14
	}
	sshClient := ssh.NewClient(c, ch, r)
	defer sshClient.Close()
	s, err := sshClient.NewSession()
	if err != nil {
		return 15
	}
	defer s.Close()
	var result limited
	s.Stdout = &result
	s.Stderr = io.Discard
	if s.Run("1passagent-status-v1") != nil || !validate(result) {
		return 15
	}
	if _, err = out.Write(result); err != nil {
		return 16
	}
	return 0
}
func execute() int {
	if len(os.Args) != 1 || os.Getenv("ONEPASSAGENT_UNATTENDED") != "1" || os.Getenv("SSH_AUTH_SOCK") != "" {
		return 10
	}
	info, err := os.Stdin.Stat()
	if err != nil || info.Mode()&os.ModeNamedPipe == 0 {
		return 10
	}
	b, err := io.ReadAll(io.LimitReader(os.Stdin, 8193))
	defer clear(b)
	if err != nil || len(b) > 8192 {
		return 10
	}
	var q request
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if dec.Decode(&q) != nil || dec.Decode(new(any)) != io.EOF {
		return 10
	}
	return run(q, func(addr string) (net.Conn, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		return (&net.Dialer{}).DialContext(ctx, "tcp", addr)
	}, os.Stdout)
}
func main() {
	if syscall.Setrlimit(syscall.RLIMIT_CORE, &syscall.Rlimit{}) != nil {
		os.Exit(10)
	}
	os.Exit(execute())
}
