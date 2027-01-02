// Only ephemeral synthetic keys. Binds SSH to the IPv4 loopback interface only.
package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io/fs"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
)

func must(err error) {
	if err != nil {
		panic("fixture setup failed")
	}
}
func generate() ed25519.PrivateKey         { _, k, e := ed25519.GenerateKey(rand.Reader); must(e); return k }
func sign(k ed25519.PrivateKey) ssh.Signer { s, e := ssh.NewSignerFromKey(k); must(e); return s }

type object = map[string]any
type scenario struct {
	name                          string
	reads, connections, auth, ops int32
	success                       bool
}
type stats struct{ reads, connections, auth, ops atomic.Int32 }

func endpoint(l net.Listener, work func(net.Conn)) func() {
	var wait sync.WaitGroup
	wait.Add(1)
	go func() {
		defer wait.Done()
		for {
			c, e := l.Accept()
			if e != nil {
				return
			}
			c.SetDeadline(time.Now().Add(5 * time.Second))
			work(c)
			c.Close()
		}
	}()
	return func() { l.Close(); wait.Wait() }
}
func server(c net.Conn, host ssh.Signer, user ssh.PublicKey, name string, st *stats) {
	st.connections.Add(1)
	cfg := &ssh.ServerConfig{MaxAuthTries: 2, PublicKeyCallback: func(m ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
		if m.User() != username || !bytes.Equal(k.Marshal(), user.Marshal()) {
			return nil, fmt.Errorf("fixture denied")
		}
		return &ssh.Permissions{}, nil
	}}
	cfg.AddHostKey(host)
	server, chs, reqs, e := ssh.NewServerConn(c, cfg)
	if e != nil {
		return
	}
	defer server.Close()
	st.auth.Add(1)
	go ssh.DiscardRequests(reqs)
	for ch := range chs {
		if ch.ChannelType() != "session" {
			ch.Reject(ssh.Prohibited, "denied")
			continue
		}
		w, rr, e := ch.Accept()
		if e != nil {
			return
		}
		for req := range rr {
			var msg struct{ Command string }
			if req.Type != "exec" || ssh.Unmarshal(req.Payload, &msg) != nil || msg.Command != command || st.ops.Add(1) != 1 {
				req.Reply(false, nil)
				break
			}
			req.Reply(true, nil)
			if name == "bad-reply" {
				w.Write([]byte("invalid"))
			} else {
				w.Write([]byte(answer))
			}
			code := uint32(0)
			if name == "nonzero" {
				code = 1
			}
			w.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{code}))
			break
		}
		w.Close()
	}
}
func testCase(s scenario, root, exe, tool string) bool {
	home, e := os.MkdirTemp(root, "fixture-")
	must(e)
	at := func(p string) string { return filepath.Join(home, p) }
	must(os.Mkdir(at(".1passagent"), 0700))
	v := vault
	if s.name == "unbound" {
		v = strings.Repeat("c", 26)
	}
	config := object{"vault_ids": object{"AI": v}, "service_accounts": []any{object{"name": "fixture", "vaults": []string{v}}}, "allowed_vaults": []string{"AI"}, "protected_vaults": []string{"Protected-Test"}}
	if s.name == "protected" {
		config["vault_ids"] = object{"AI": vault, "Fixture": vault}
		config["protected_vaults"] = []string{"Fixture"}
	}
	cfg, e := json.Marshal(config)
	must(e)
	must(os.WriteFile(at(".1passagent/config.json"), cfg, 0600))
	key := generate()
	defer clear(key)
	host := sign(generate())
	pub := sign(key).PublicKey()
	pinClient, pinHost := pub, host.PublicKey()
	if s.name == "wrong-client" {
		pinClient = sign(generate()).PublicKey()
	}
	if s.name == "wrong-host" {
		pinHost = sign(generate()).PublicKey()
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	must(err)
	target := object{"alias": "fixture", "address": "127.0.0.1", "user": username, "server": base64.StdEncoding.EncodeToString(pinHost.Marshal()), "client": base64.StdEncoding.EncodeToString(pinClient.Marshal()), "port": listener.Addr().(*net.TCPAddr).Port}
	profile := object{"target": target, "vault": "AI", "vaultID": vault, "service": "fixture", "item": item, "operation": "status"}
	if s.name == "wrong-service" {
		profile["service"] = "other"
	}
	if s.name == "private" {
		profile["vault"] = "Personal"
	}
	if s.name == "other-profile" {
		profile["operation"] = "shell"
	}
	pdata, e := json.Marshal(profile)
	must(e)
	must(os.Mkdir(at(".1passagent/ssh"), 0700))
	pfile := at(".1passagent/ssh/fixture.json")
	must(os.WriteFile(pfile, pdata, 0600))
	if s.name == "insecure" {
		must(os.Chmod(pfile, 0644))
	}
	block, e := ssh.MarshalPrivateKey(key, "fixture")
	must(e)
	encoded := pem.EncodeToMemory(block)
	defer clear(encoded)
	val := strings.TrimSpace(string(encoded))
	if s.name == "bad-format" {
		val = "invalid fixture"
	}
	field := object{"id": "credential", "label": "credential", "type": "CONCEALED", "value": val}
	doc := object{"category": "API_CREDENTIAL", "id": item, "version": 1, "title": "fixture", "vault": object{"id": vault, "name": "Test"}, "fields": []any{field, object{"id": "username", "type": "STRING", "value": username}, object{"id": "hostname", "type": "STRING", "value": "fixture"}}}
	switch s.name {
	case "wrong-item":
		doc["id"] = strings.Repeat("d", 26)
	case "wrong-vault":
		doc["vault"] = object{"id": strings.Repeat("e", 26)}
	case "wrong-type":
		field["type"] = "STRING"
	case "wrong-category":
		doc["category"] = "LOGIN"
	case "duplicate":
		doc["fields"] = append(doc["fields"].([]any), field)
	case "wrong-user":
		doc["fields"].([]any)[1].(object)["value"] = "someone"
	case "wrong-label":
		doc["fields"].([]any)[2].(object)["value"] = "other"
	}
	st := new(stats)
	mock, e := net.Listen("unix", at("mock.sock"))
	must(e)
	closeMock := endpoint(mock, func(c net.Conn) {
		if st.reads.Add(1) != 1 || s.name == "read-failure" {
			return
		}
		if s.name == "changed" {
			must(os.Chmod(pfile, 0644))
		}
		json.NewEncoder(c).Encode(doc)
	})
	closeSSH := endpoint(listener, func(c net.Conn) { server(c, host, pub, s.name, st) })
	args := []string{"ssh", "--reason", "验证本机模拟服务的只读状态", "--unattended", "fixture", "status", "--json"}
	switch s.name {
	case "other-target":
		args[4] = "elsewhere"
	case "other-action":
		args[5] = "else"
	case "no-unattended":
		args = append(args[:3], args[4:]...)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, tool, args...)
	cmd.Dir = root
	cmd.Env = []string{"HOME=" + home, "PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", "CODEX_THREAD_ID=test-fixture",
		"ONEPASSAGENT_TEST_OP=" + exe, "ONEPASSAGENT_TEST_KEYCHAIN=" + exe, "ONEPASSAGENT_TEST_CARD=" + exe}
	output, runErr := cmd.CombinedOutput()
	closeMock()
	closeSSH()
	// Check only status and absence of key material. Never forward fixture stderr.
	clean := func(b []byte) bool {
		return !bytes.Contains(b, []byte("PRIVATE KEY-----")) && !bytes.Contains(b, bytes.Split(encoded, []byte("\n"))[1])
	}
	if cmd.ProcessState == nil {
		fmt.Printf("FAIL %s: could not start test command\n", s.name)
		return false
	}
	ok := ctx.Err() == nil && cmd.ProcessState.Exited() && clean(output)
	if s.success {
		ok = ok && runErr == nil && strings.TrimSpace(string(output)) == `{"freeKiB":5242880,"host":"fixture","totalKiB":10485760,"uptimeSeconds":7200}`
	} else {
		expected := 76
		switch s.name {
		case "no-unattended", "other-action":
			expected = 64
		case "insecure", "changed":
			expected = 69
		case "read-failure", "bad-format", "wrong-client", "wrong-host", "bad-reply", "nonzero":
			expected = 69
		}
		ok = ok && runErr != nil && cmd.ProcessState.ExitCode() == expected && !bytes.Contains(output, []byte("uptimeSeconds"))

		if s.name == "read-failure" {
			ok = ok && bytes.Contains(output, []byte("没有改用个人账户"))
		}
	}
	_, e = os.Stat(at("unexpected"))
	ok = ok && os.IsNotExist(e)
	e = filepath.WalkDir(home, func(path string, d fs.DirEntry, e error) error {
		if e != nil {
			return e
		}
		if d.Type().IsRegular() {
			b, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			if !clean(b) {
				ok = false
			}
		}
		return nil
	})
	ok = ok && e == nil && st.reads.Load() == s.reads && st.connections.Load() == s.connections && st.auth.Load() == s.auth && st.ops.Load() == s.ops
	label := "PASS"
	if !ok {
		label = "FAIL"
	}
	fmt.Printf("%s %-16s reads=%d  connections=%d  authenticated=%d  operations=%d  exit=%d\n", label, s.name, st.reads.Load(), st.connections.Load(), st.auth.Load(), st.ops.Load(), cmd.ProcessState.ExitCode())
	return ok
}
func testAll() bool {
	exe, e := os.Executable()
	must(e)
	exe, e = filepath.EvalSymlinks(exe)
	must(e)
	root := filepath.Dir(exe)
	tool := filepath.Join(root, "1passagent")
	probe := exec.Command(tool, "__test-mode")
	probe.Env = []string{"HOME=" + root, "PATH=/usr/bin:/bin"}
	b, e := probe.Output()
	if e != nil || strings.TrimSpace(string(b)) != "1passagent-fakes-enabled" {
		return false
	}
	cases := []scenario{{"openssh", 1, 1, 1, 1, true},
		{"no-unattended", 0, 0, 0, 0, false}, {"other-target", 0, 0, 0, 0, false}, {"other-action", 0, 0, 0, 0, false},
		{"wrong-service", 0, 0, 0, 0, false}, {"other-profile", 0, 0, 0, 0, false}, {"private", 0, 0, 0, 0, false}, {"insecure", 0, 0, 0, 0, false},
		{"changed", 1, 0, 0, 0, false}, {"wrong-user", 1, 0, 0, 0, false}, {"wrong-label", 1, 0, 0, 0, false}, {"unbound", 0, 0, 0, 0, false}, {"protected", 0, 0, 0, 0, false}, {"read-failure", 1, 0, 0, 0, false},
		{"wrong-vault", 1, 0, 0, 0, false}, {"wrong-item", 1, 0, 0, 0, false}, {"wrong-category", 1, 0, 0, 0, false},
		{"wrong-type", 1, 0, 0, 0, false}, {"duplicate", 1, 0, 0, 0, false}, {"bad-format", 1, 0, 0, 0, false},
		{"wrong-client", 1, 0, 0, 0, false}, {"wrong-host", 1, 1, 0, 0, false},
		{"bad-reply", 1, 1, 1, 1, false}, {"nonzero", 1, 1, 1, 1, false}}
	n := 0
	for _, s := range cases {
		if testCase(s, root, exe, tool) {
			n++
		}
	}
	fmt.Printf("Passed %d/%d\n", n, len(cases))
	return n == len(cases)
}
