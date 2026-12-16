package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

const (
	testPort = 5432
	testHost = "db.example.com"
)

func serverCertificate(t *testing.T) tls.Certificate {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		NotAfter:     time.Now().Add(time.Hour),
		DNSNames:     []string{"*.example.com"},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

// fakeDatabase stands in for Postgres: it accepts both ways to start TLS,
// greets with its name, and echoes what it gets.
type fakeDatabase struct {
	name    string
	address string
	cancels chan []byte
}

func startDatabase(t *testing.T, name string) *fakeDatabase {
	t.Helper()
	listener := listen(t)
	db := &fakeDatabase{name: name, address: listener.Addr().String(), cancels: make(chan []byte, 10)}
	config := &tls.Config{Certificates: []tls.Certificate{serverCertificate(t)}}
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go db.serve(conn, config)
		}
	}()
	return db
}

func (db *fakeDatabase) serve(conn net.Conn, config *tls.Config) {
	defer closeQuietly(conn)
	opened, err := readOpening(conn)
	if err != nil {
		return
	}
	if opened.cancel != nil {
		db.cancels <- opened.cancel
		return
	}
	if opened.direct {
		conn = prefixedConn{conn, io.MultiReader(bytes.NewReader([]byte{opened.firstByte}), conn)}
	}
	session := tls.Server(conn, config)
	if _, err := fmt.Fprintf(session, "%-10s", db.name); err != nil {
		return
	}
	_, _ = io.Copy(session, session)
	_ = session.CloseWrite()
}

type prefixedConn struct {
	net.Conn
	reader io.Reader
}

func (c prefixedConn) Read(b []byte) (int, error) { return c.reader.Read(b) }

func listen(t *testing.T) net.Listener {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { closeQuietly(listener) })
	return listener
}

// testIngress is a proxy for fake databases, which have made up IPv6 addresses
// in the configuration.
type testIngress struct {
	*proxy
	t       *testing.T
	address string
	logs    *logBuffer
}

type logBuffer struct {
	mu     sync.Mutex
	buffer bytes.Buffer
}

func (l *logBuffer) Write(b []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buffer.Write(b)
}

func (l *logBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buffer.String()
}

func startIngress(t *testing.T, config string, databases map[string]*fakeDatabase) *testIngress {
	t.Helper()
	return startLimitedIngress(t, config, databases, 1000)
}

func startLimitedIngress(t *testing.T, config string, databases map[string]*fakeDatabase, maxConnections int64) *testIngress {
	t.Helper()
	c, err := parseConfig([]byte(config))
	if err != nil {
		t.Fatal(err)
	}
	logs := &logBuffer{}
	p := newProxy(c, slog.New(slog.NewJSONHandler(logs, nil)), maxConnections, 0)
	p.dial = func(ctx context.Context, address netip.AddrPort) (net.Conn, error) {
		db := databases[address.Addr().String()]
		if db == nil {
			return nil, fmt.Errorf("no route to %s", address)
		}
		return new(net.Dialer).DialContext(ctx, "tcp", db.address)
	}
	listener := listen(t)
	go func() { _ = p.serve(listener, testPort) }()
	return &testIngress{proxy: p, t: t, address: listener.Addr().String(), logs: logs}
}

// connect opens a TCP connection from a loopback address.
func (i *testIngress) connect(from string) net.Conn {
	i.t.Helper()
	dialer := net.Dialer{LocalAddr: &net.TCPAddr{IP: net.ParseIP(from)}}
	conn, err := dialer.Dial("tcp", i.address)
	if err != nil {
		i.t.Fatal(err)
	}
	i.t.Cleanup(func() { closeQuietly(conn) })
	if err := conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		i.t.Fatal(err)
	}
	return conn
}

func requestTLS(t *testing.T, conn net.Conn) {
	t.Helper()
	write(t, conn, sslRequest)
	if got := read(t, conn, 1); got != "S" {
		t.Fatalf("got %q for the SSLRequest", got)
	}
}

// open starts a session and returns the name of the database it got to.
func (i *testIngress) open(from, hostname string, direct bool) (*tls.Conn, string, error) {
	i.t.Helper()
	conn := i.connect(from)
	if !direct {
		requestTLS(i.t, conn)
	}
	session := tls.Client(conn, &tls.Config{ServerName: hostname, InsecureSkipVerify: true})
	if err := session.Handshake(); err != nil {
		return nil, "", err
	}
	return session, strings.TrimSpace(read(i.t, session, 10)), nil
}

func (i *testIngress) mustOpen(from, hostname string) *tls.Conn {
	i.t.Helper()
	session, _, err := i.open(from, hostname, false)
	if err != nil {
		i.t.Fatal(err)
	}
	return session
}

func read(t *testing.T, r io.Reader, length int) string {
	t.Helper()
	buffer := make([]byte, length)
	if _, err := io.ReadFull(r, buffer); err != nil {
		t.Fatal(err)
	}
	return string(buffer)
}

func write(t *testing.T, w io.Writer, data []byte) {
	t.Helper()
	if _, err := w.Write(data); err != nil {
		t.Fatal(err)
	}
}

func checkEcho(t *testing.T, session io.ReadWriter) {
	t.Helper()
	write(t, session, []byte("SELECT 1"))
	if got := read(t, session, 8); got != "SELECT 1" {
		t.Fatalf("got %q", got)
	}
}

func eventually(t *testing.T, what string, condition func() bool) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if condition() {
			return
		}
	}
	t.Fatalf("timeout waiting until %s", what)
}

func cancelRequest(key string) []byte {
	message := binary.BigEndian.AppendUint32(nil, uint32(12+len(key)))
	message = binary.BigEndian.AppendUint32(message, cancelRequestCode)
	message = binary.BigEndian.AppendUint32(message, 1234)
	return append(message, key...)
}

func expectCancel(t *testing.T, db *fakeDatabase, message []byte) {
	t.Helper()
	select {
	case got := <-db.cancels:
		if !bytes.Equal(got, message) {
			t.Errorf("%s got cancel request %x, want %x", db.name, got, message)
		}
	case <-time.After(5 * time.Second):
		t.Errorf("%s got no cancel request", db.name)
	}
}

func expectNoCancel(t *testing.T, db *fakeDatabase) {
	t.Helper()
	select {
	case got := <-db.cancels:
		t.Errorf("%s got cancel request %x", db.name, got)
	default:
	}
}

// sendCancel returns once the ingress is done with the request.
func (i *testIngress) sendCancel(from string, message []byte) {
	i.t.Helper()
	conn := i.connect(from)
	write(i.t, conn, message)
	if rest, err := io.ReadAll(conn); err != nil || len(rest) != 0 {
		i.t.Fatalf("got %q, %v for the cancel request", rest, err)
	}
}

const twoDatabases = `{
	"max_connections_per_client": 3,
	"databases": [
		{"id": "pg1", "hostname": "db.example.com", "address": "2001:db8::1", "allow": {"5432": ["127.0.0.0/30"]}},
		{"id": "pg2", "hostname": "db2.example.com", "address": "2001:db8::2", "allow": {"5432": ["0.0.0.0/0"]}},
		{"id": "pg3", "hostname": "down.example.com", "address": "2001:db8::3", "allow": {"5432": ["0.0.0.0/0"]}},
		{"id": "pg4", "hostname": "pooler.example.com", "address": "2001:db8::1", "allow": {"6432": ["0.0.0.0/0"]}}
	]
}`

func startTwoDatabases(t *testing.T) (*testIngress, *fakeDatabase, *fakeDatabase) {
	t.Helper()
	db1, db2 := startDatabase(t, "db1"), startDatabase(t, "db2")
	return startIngress(t, twoDatabases, map[string]*fakeDatabase{"2001:db8::1": db1, "2001:db8::2": db2}), db1, db2
}

func TestRoutesByHostname(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	for _, direct := range []bool{false, true} {
		for hostname, want := range map[string]string{testHost: "db1", "db2.example.com": "db2", "DB2.Example.com": "db2"} {
			t.Run(fmt.Sprintf("%s direct=%v", hostname, direct), func(t *testing.T) {
				session, name, err := ingress.open("127.0.0.1", hostname, direct)
				if err != nil {
					t.Fatal(err)
				}
				if name != want {
					t.Errorf("got to %s, want %s", name, want)
				}
				checkEcho(t, session)
				// The end of the data has to get through in both directions.
				if err := session.CloseWrite(); err != nil {
					t.Fatal(err)
				}
				if _, err := io.ReadAll(session); err != nil {
					t.Error(err)
				}
				closeQuietly(session)
			})
		}
	}
	eventually(t, "all sessions are ended", func() bool {
		ingress.clients.mu.Lock()
		defer ingress.clients.mu.Unlock()
		return len(ingress.clients.clients) == 0 && ingress.metrics.activeConnections.Load() == 0
	})
	if logs := ingress.logs.String(); !strings.Contains(logs, `"msg":"session ended"`) || !strings.Contains(logs, `"client":"127.0.0.1:`) {
		t.Errorf("session not logged: %s", logs)
	}
}

func TestLargeTransfer(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	session := ingress.mustOpen("127.0.0.1", testHost)
	data := make([]byte, 8<<20)
	if _, err := rand.Read(data); err != nil {
		t.Fatal(err)
	}
	go func() { _, _ = session.Write(data) }()
	if got := read(t, session, len(data)); got != string(data) {
		t.Error("data was changed")
	}
}

// slowConn sends each byte on its own, so the ClientHello arrives in pieces.
type slowConn struct{ net.Conn }

func (c slowConn) Write(b []byte) (int, error) {
	for i := range b {
		if _, err := c.Conn.Write(b[i : i+1]); err != nil {
			return i, err
		}
	}
	return len(b), nil
}

func TestFragmentedClientHello(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	conn := ingress.connect("127.0.0.1")
	requestTLS(t, conn)
	session := tls.Client(slowConn{conn}, &tls.Config{ServerName: testHost, InsecureSkipVerify: true})
	if err := session.Handshake(); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(read(t, session, 10)); got != "db1" {
		t.Errorf("got to %s", got)
	}
}

func TestGSSAPIEncryptionIsDeclined(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	conn := ingress.connect("127.0.0.1")
	write(t, conn, []byte{0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x30})
	if got := read(t, conn, 1); got != "N" {
		t.Fatalf("got %q for the GSSENCRequest", got)
	}
	requestTLS(t, conn)
}

func TestRejections(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	for name, tc := range map[string]struct {
		from, hostname, want string
		result               result
	}{
		"unknown hostname":   {"127.0.0.1", "other.example.com", "unrecognized name", resultUnknownHostname},
		"no hostname":        {"127.0.0.1", "", "unrecognized name", resultUnknownHostname},
		"address not in net": {"127.0.0.9", testHost, "access denied", resultAccessDenied},
		"port not allowed":   {"127.0.0.1", "pooler.example.com", "access denied", resultAccessDenied},
		"unreachable":        {"127.0.0.1", "down.example.com", "internal error", resultDatabaseUnreachable},
	} {
		for _, direct := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s direct=%v", name, direct), func(t *testing.T) {
				before := ingress.metrics.connections[tc.result].Load()
				_, _, err := ingress.open(tc.from, tc.hostname, direct)
				if err == nil || !strings.Contains(err.Error(), tc.want) {
					t.Errorf("got error %v, want %q", err, tc.want)
				}
				eventually(t, "the rejection is logged", func() bool {
					return strings.Contains(ingress.logs.String(), fmt.Sprintf(`"result":%q`, tc.result))
				})
				eventually(t, "the rejection is counted", func() bool {
					return ingress.metrics.connections[tc.result].Load() == before+1
				})
			})
		}
	}
}

func TestPlaintextIsRejected(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	conn := ingress.connect("127.0.0.1")
	parameters := "user\x00postgres\x00\x00"
	message := binary.BigEndian.AppendUint32(nil, uint32(8+len(parameters)))
	message = binary.BigEndian.AppendUint32(message, 3<<16)
	write(t, conn, append(message, parameters...))
	response, err := io.ReadAll(conn)
	if err != nil {
		t.Fatal(err)
	}
	if want := "E\x00\x00\x00\x36SFATAL\x00VFATAL\x00C28000\x00MSSL connection is required\x00\x00"; string(response) != want {
		t.Errorf("got %q, want %q", response, want)
	}
}

func TestGarbageIsRejected(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	for name, data := range map[string][]byte{
		"HTTP":                     []byte("GET / HTTP/1.1\r\n\r\n"),
		"cancel request too long":  {0, 0, 2, 0, 0x04, 0xd2, 0x16, 0x2e},
		"cancel request too short": {0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x2e},
		"not TLS":                  append(bytes.Clone(sslRequest), "SELECT 1"...),
	} {
		t.Run(name, func(t *testing.T) {
			before := ingress.metrics.connections[resultInvalid].Load()
			write(t, ingress.connect("127.0.0.1"), data)
			eventually(t, "it is counted as invalid", func() bool {
				return ingress.metrics.connections[resultInvalid].Load() == before+1
			})
		})
	}
}

func TestHealthCheckIsNotAnError(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	conn := ingress.connect("127.0.0.1")
	requestTLS(t, conn)
	closeQuietly(conn)
	eventually(t, "it is counted", func() bool {
		return ingress.metrics.connections[resultClosedEarly].Load() == 1
	})
	if logs := ingress.logs.String(); logs != "" {
		t.Errorf("unexpected logs: %s", logs)
	}
}

func TestCancelGoesToTheClientsDatabases(t *testing.T) {
	ingress, db1, db2 := startTwoDatabases(t)
	ingress.mustOpen("127.0.0.1", testHost)
	ingress.mustOpen("127.0.0.1", testHost)
	ingress.mustOpen("127.0.0.2", "db2.example.com")

	// Version 3.2 of the protocol has longer keys.
	for _, key := range []string{"key1", strings.Repeat("k", 256)} {
		message := cancelRequest(key)
		ingress.sendCancel("127.0.0.1", message)
		expectCancel(t, db1, message)
		expectNoCancel(t, db1)
		expectNoCancel(t, db2)
	}

	other := ingress.mustOpen("127.0.0.1", "db2.example.com")
	ingress.sendCancel("127.0.0.1", cancelRequest("key2"))
	expectCancel(t, db1, cancelRequest("key2"))
	expectCancel(t, db2, cancelRequest("key2"))

	closeQuietly(other)
	eventually(t, "the session is forgotten", func() bool {
		return len(ingress.clients.targets(netip.MustParseAddr("127.0.0.1"), testPort)) == 1
	})
	ingress.sendCancel("127.0.0.1", cancelRequest("key3"))
	expectCancel(t, db1, cancelRequest("key3"))
	expectNoCancel(t, db2)

	// From an address without sessions
	ingress.sendCancel("127.0.0.3", cancelRequest("key4"))
	expectNoCancel(t, db1)
	expectNoCancel(t, db2)
}

func TestCancelOnlyGoesToTheSamePort(t *testing.T) {
	table := newClientTable()
	address := netip.MustParseAddr("192.0.2.1")
	table.beginHandshake(address)
	to := target{"pg1", netip.MustParseAddrPort("[2001:db8::1]:5432")}
	table.beginSession(address, to, 1)
	if got := table.targets(address, 5432); len(got) != 1 || got[0] != to {
		t.Errorf("got %v", got)
	}
	if got := table.targets(address, 6432); len(got) != 0 {
		t.Errorf("got %v", got)
	}
}

func TestCancelReachesSessionsOfPeers(t *testing.T) {
	withSession, db1, _ := startTwoDatabases(t)
	peer := httptest.NewServer(withSession.peerHandler())
	t.Cleanup(peer.Close)
	withSession.mustOpen("127.0.0.1", testHost)

	ingress := startIngress(t, `{"max_connections_per_client": 1, "peers": ["127.0.0.1"]}`, nil)
	ingress.peerPort = netip.MustParseAddrPort(peer.Listener.Addr().String()).Port()

	// The peer doesn't know the ingress yet.
	ingress.sendCancel("127.0.0.1", cancelRequest("key1"))
	expectNoCancel(t, db1)
	if logs := ingress.logs.String(); !strings.Contains(logs, "status 403") {
		t.Errorf("unexpected logs: %s", logs)
	}

	withPeer, err := parseConfig([]byte(strings.Replace(twoDatabases, "{", `{"peers": ["127.0.0.1"],`, 1)))
	if err != nil {
		t.Fatal(err)
	}
	withSession.config.Store(withPeer)
	ingress.sendCancel("127.0.0.1", cancelRequest("key2"))
	expectCancel(t, db1, cancelRequest("key2"))

	for _, message := range [][]byte{sslRequest, append(cancelRequest("key3"), 0), nil} {
		body, err := json.Marshal(peerCancel{Client: netip.MustParseAddr("127.0.0.1"), Port: testPort, Message: message})
		if err != nil {
			t.Fatal(err)
		}
		response, err := http.Post(peer.URL+"/cancel", "application/json", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		closeQuietly(response.Body)
		if response.StatusCode != http.StatusBadRequest {
			t.Errorf("got status %d for message %x", response.StatusCode, message)
		}
	}
	expectNoCancel(t, db1)
}

// silentAddress returns an address that doesn't answer new connections, like
// that of a host that is down: the queue of its listener is full.
func silentAddress(t *testing.T) netip.AddrPort {
	t.Helper()
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = syscall.Close(fd) })
	if err := syscall.Bind(fd, &syscall.SockaddrInet4{Addr: [4]byte{127, 0, 0, 1}}); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Listen(fd, 0); err != nil {
		t.Fatal(err)
	}
	name, err := syscall.Getsockname(fd)
	if err != nil {
		t.Fatal(err)
	}
	address := netip.AddrPortFrom(netip.MustParseAddr("127.0.0.1"), uint16(name.(*syscall.SockaddrInet4).Port))
	for range 100 {
		conn, err := net.DialTimeout("tcp", address.String(), 200*time.Millisecond)
		if err != nil {
			return address
		}
		t.Cleanup(func() { closeQuietly(conn) })
	}
	t.Fatal("the queue of the listener did not fill up")
	return address
}

func (i *testIngress) expectFastCancel(message []byte) {
	i.t.Helper()
	start := time.Now()
	i.sendCancel("127.0.0.1", message)
	if elapsed := time.Since(start); elapsed > 3*time.Second {
		i.t.Errorf("the client waited %s for its cancel request", elapsed)
	}
}

func TestCancelDoesNotWaitForSilentPeer(t *testing.T) {
	db := startDatabase(t, "db1")
	config := strings.Replace(twoDatabases, "{", `{"peers": ["127.0.0.1"],`, 1)
	ingress := startIngress(t, config, map[string]*fakeDatabase{"2001:db8::1": db})
	ingress.peerPort = silentAddress(t).Port()
	ingress.mustOpen("127.0.0.1", testHost)

	ingress.expectFastCancel(cancelRequest("key1"))
	expectCancel(t, db, cancelRequest("key1"))
	if logs := ingress.logs.String(); !strings.Contains(logs, "cancel request not passed to peer") {
		t.Errorf("unexpected logs: %s", logs)
	}
}

func TestCancelDoesNotWaitForSilentDatabase(t *testing.T) {
	ingress, db1, db2 := startTwoDatabases(t)
	silent := silentAddress(t)
	var down atomic.Bool
	dial := ingress.dial
	ingress.dial = func(ctx context.Context, address netip.AddrPort) (net.Conn, error) {
		if down.Load() && address.Addr() == netip.MustParseAddr("2001:db8::2") {
			return new(net.Dialer).DialContext(ctx, "tcp", silent.String())
		}
		return dial(ctx, address)
	}
	ingress.mustOpen("127.0.0.1", testHost)
	ingress.mustOpen("127.0.0.1", "db2.example.com")
	down.Store(true)

	ingress.expectFastCancel(cancelRequest("key1"))
	expectCancel(t, db1, cancelRequest("key1"))
	expectNoCancel(t, db2)
}

func TestSessionLimit(t *testing.T) {
	ingress, db1, _ := startTwoDatabases(t)
	first := ingress.mustOpen("127.0.0.1", testHost)
	ingress.mustOpen("127.0.0.1", testHost)
	ingress.mustOpen("127.0.0.1", "db2.example.com")
	if _, _, err := ingress.open("127.0.0.1", testHost, false); err == nil || !strings.Contains(err.Error(), "internal error") {
		t.Errorf("got error %v", err)
	}

	// A client at its limit can still cancel, and other clients can connect.
	ingress.sendCancel("127.0.0.1", cancelRequest("key1"))
	expectCancel(t, db1, cancelRequest("key1"))
	ingress.mustOpen("127.0.0.2", testHost)

	closeQuietly(first)
	eventually(t, "the client can connect again", func() bool {
		_, _, err := ingress.open("127.0.0.1", testHost, false)
		return err == nil
	})
}

func TestHandshakeLimit(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	for range maxHandshakesPerClient {
		ingress.connect("127.0.0.1")
	}
	eventually(t, "all connections are accepted", func() bool {
		return ingress.metrics.activeConnections.Load() == maxHandshakesPerClient
	})
	if _, err := ingress.connect("127.0.0.1").Read(make([]byte, 1)); err == nil {
		t.Error("connection was not closed")
	}
	ingress.mustOpen("127.0.0.2", testHost)
}

func TestConnectionLimit(t *testing.T) {
	ingress := startLimitedIngress(t, twoDatabases, map[string]*fakeDatabase{"2001:db8::1": startDatabase(t, "db1")}, 1)
	ingress.mustOpen("127.0.0.1", testHost)
	if _, err := ingress.connect("127.0.0.2").Read(make([]byte, 1)); err == nil {
		t.Error("connection was not closed")
	}
}

func TestReloadKeepsSessions(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	session := ingress.mustOpen("127.0.0.1", testHost)

	path := filepath.Join(t.TempDir(), "config.json")
	if err := os.WriteFile(path, []byte(`{"max_connections_per_client": 3, "databases": [
		{"id": "pg1", "hostname": "db.example.com", "address": "2001:db8::1", "allow": {"5432": []}},
		{"id": "pg5", "hostname": "new.example.com", "address": "2001:db8::2", "allow": {"5432": ["127.0.0.1/32"]}}
	]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := ingress.reload(path); err != nil {
		t.Fatal(err)
	}

	checkEcho(t, session)
	if _, _, err := ingress.open("127.0.0.1", testHost, false); err == nil || !strings.Contains(err.Error(), "access denied") {
		t.Errorf("got error %v", err)
	}
	ingress.mustOpen("127.0.0.1", "new.example.com")

	// A broken file doesn't replace the configuration.
	if err := os.WriteFile(path, []byte(`{`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := ingress.reload(path); err == nil {
		t.Error("broken configuration was loaded")
	}
	ingress.mustOpen("127.0.0.1", "new.example.com")
}

func TestDatabaseWithoutTLS(t *testing.T) {
	listener := listen(t)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		_, _ = io.ReadFull(conn, make([]byte, 8))
		_, _ = conn.Write([]byte{'N'})
	}()
	ingress := startIngress(t, twoDatabases, map[string]*fakeDatabase{"2001:db8::1": {address: listener.Addr().String()}})
	if _, _, err := ingress.open("127.0.0.1", testHost, false); err == nil || !strings.Contains(err.Error(), "internal error") {
		t.Errorf("got error %v", err)
	}
	eventually(t, "the answer is logged", func() bool {
		return strings.Contains(ingress.logs.String(), "server answered")
	})
}

func TestMetrics(t *testing.T) {
	ingress, _, _ := startTwoDatabases(t)
	ingress.mustOpen("127.0.0.1", testHost)
	recorder := httptest.NewRecorder()
	ingress.metricsHandler().ServeHTTP(recorder, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	for _, want := range []string{
		"postgres_ingress_connections_total{result=\"session\"} 1\n",
		"postgres_ingress_connections_total{result=\"access_denied\"} 0\n",
		"postgres_ingress_active_sessions 1\n",
		"postgres_ingress_databases 4\n",
	} {
		if !strings.Contains(recorder.Body.String(), want) {
			t.Errorf("no %q in:\n%s", want, recorder.Body)
		}
	}
}
