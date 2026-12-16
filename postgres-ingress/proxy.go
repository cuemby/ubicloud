package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"runtime/debug"
	"strings"
	"sync/atomic"
	"time"
)

const (
	handshakeTimeout = 10 * time.Second
	connectTimeout   = 5 * time.Second
	// How long a client can keep its side of a session open after the database
	// closed the other
	closeTimeout = 10 * time.Second
)

// proxy passes Postgres sessions to the database that the client names in its
// ClientHello. It doesn't take part in the TLS session, so it neither has
// certificates nor can it read or change what is sent.
type proxy struct {
	config         atomic.Pointer[config]
	clients        *clientTable
	metrics        metrics
	log            *slog.Logger
	maxConnections int64
	peerPort       uint16
	peerClient     *http.Client
	dial           func(context.Context, netip.AddrPort) (net.Conn, error)
}

func newProxy(c *config, log *slog.Logger, maxConnections int64, peerPort uint16) *proxy {
	p := &proxy{
		clients:        newClientTable(),
		log:            log,
		maxConnections: maxConnections,
		peerPort:       peerPort,
		// Without the proxy settings of the environment
		peerClient: &http.Client{Transport: &http.Transport{
			DialContext:       (&net.Dialer{Timeout: cancelConnectTimeout}).DialContext,
			DisableKeepAlives: true,
		}},
		dial: func(ctx context.Context, address netip.AddrPort) (net.Conn, error) {
			return new(net.Dialer).DialContext(ctx, "tcp", address.String())
		},
	}
	p.config.Store(c)
	return p
}

// reload replaces the configuration for new connections. Open sessions are not
// affected, like those that a firewall rule was removed for.
func (p *proxy) reload(path string) error {
	c, err := loadConfig(path)
	if err != nil {
		p.metrics.failedReloads.Add(1)
		return err
	}
	p.config.Store(c)
	p.metrics.reloads.Add(1)
	return nil
}

// serve accepts connections until the listener is closed. They are passed to
// the given port of the database.
func (p *proxy) serve(listener net.Listener, port uint16) error {
	var delay time.Duration
	for {
		conn, err := listener.Accept()
		if errors.Is(err, net.ErrClosed) {
			return nil
		}
		if err != nil {
			// Such as having run out of file descriptors
			delay = min(max(2*delay, 5*time.Millisecond), time.Second)
			p.log.Error("accept failed", "error", err)
			time.Sleep(delay)
			continue
		}
		delay = 0
		go p.handle(conn, port)
	}
}

func (p *proxy) handle(conn net.Conn, port uint16) {
	defer closeQuietly(conn)
	from := conn.RemoteAddr().(*net.TCPAddr).AddrPort()
	from = netip.AddrPortFrom(from.Addr().Unmap(), from.Port())
	log := p.log.With("client", from, "port", port)
	// A bug that one client can trigger must not end the sessions of all others.
	defer func() {
		if r := recover(); r != nil {
			log.Error("panic", "error", r, "stack", string(debug.Stack()))
		}
	}()

	active := p.metrics.activeConnections.Add(1)
	defer p.metrics.activeConnections.Add(-1)
	if active > p.maxConnections || !p.clients.beginHandshake(from.Addr()) {
		p.metrics.connections[resultTooManyConnections].Add(1)
		log.Warn("connection rejected", "result", resultTooManyConnections.String())
		return
	}

	s, result, err := p.handshake(conn, from.Addr(), port)
	p.clients.endHandshake(from.Addr())
	p.metrics.connections[result].Add(1)
	if s == nil {
		switch result {
		case resultCancel:
			log.Info("cancel request")
		case resultClosedEarly:
			log.Debug("connection closed early", "error", err)
		default:
			log.Warn("connection rejected", "result", result.String(), "error", err)
		}
		return
	}
	defer p.clients.endSession(from.Addr(), s.to)
	defer closeQuietly(s.server)

	p.metrics.activeSessions.Add(1)
	defer p.metrics.activeSessions.Add(-1)
	// The database only sees the address of the ingress. The port that goes with
	// it is needed to find the client of a session in the database's log.
	log = log.With("database", s.to.databaseID, "server", s.to.address, "ingress", s.server.LocalAddr().String())
	log.Info("session started")
	start := time.Now()
	received, sent := relay(conn, s.server)
	p.metrics.bytesFromClients.Add(received)
	p.metrics.bytesToClients.Add(sent)
	log.Info("session ended", "seconds", time.Since(start).Seconds(), "received_bytes", received, "sent_bytes", sent)
}

// session is a client's connection to a database.
type session struct {
	to     target
	server net.Conn
}

// handshake reads what the client wants and does it, up to the point where the
// client talks to the database. The session is nil if it doesn't get there, and
// otherwise counted in the client table.
func (p *proxy) handshake(conn net.Conn, client netip.Addr, port uint16) (*session, result, error) {
	if err := conn.SetDeadline(time.Now().Add(handshakeTimeout)); err != nil {
		return nil, resultClosedEarly, err
	}

	opened, err := readOpening(conn)
	switch {
	case errors.Is(err, errPlaintext):
		return nil, resultPlaintext, err
	case errors.Is(err, errNotPostgres):
		return nil, resultInvalid, err
	case err != nil:
		return nil, resultClosedEarly, err
	case opened.cancel != nil:
		p.cancel(client, port, opened.cancel)
		return nil, resultCancel, nil
	}

	var reader io.Reader = conn
	if opened.direct {
		reader = io.MultiReader(bytes.NewReader([]byte{opened.firstByte}), conn)
	}
	hostname, hello, err := readClientHello(reader)
	if err != nil {
		// Health checks stop after the answer to the SSLRequest.
		if errors.Is(err, io.EOF) {
			return nil, resultClosedEarly, err
		}
		return nil, resultInvalid, err
	}

	reject := func(alert tlsAlert, r result, err error) (*session, result, error) {
		_, _ = conn.Write(alert.record())
		return nil, r, err
	}

	c := p.config.Load()
	db := c.databases[strings.ToLower(hostname)]
	if db == nil {
		return reject(alertUnrecognizedName, resultUnknownHostname, fmt.Errorf("no database with hostname %q", hostname))
	}
	if !db.allows(client, port) {
		return reject(alertAccessDenied, resultAccessDenied, fmt.Errorf("not allowed to connect to %s", db.id))
	}

	to := target{databaseID: db.id, address: netip.AddrPortFrom(db.address, port)}
	if !p.clients.beginSession(client, to, c.maxConnectionsPerClient) {
		return reject(alertInternalError, resultTooManyConnections, fmt.Errorf("client has %d sessions", c.maxConnectionsPerClient))
	}
	server, err := p.connect(to.address, opened.direct, hello)
	if err == nil {
		if err = conn.SetDeadline(time.Time{}); err != nil {
			closeQuietly(server)
		}
	}
	if err != nil {
		p.clients.endSession(client, to)
		return reject(alertInternalError, resultDatabaseUnreachable, fmt.Errorf("connecting to %s: %w", db.id, err))
	}
	return &session{to: to, server: server}, resultSession, nil
}

// connect opens a connection to the database, in the way that the client opened
// its own, and passes on the ClientHello.
func (p *proxy) connect(address netip.AddrPort, direct bool, hello []byte) (net.Conn, error) {
	ctx, stop := context.WithTimeout(context.Background(), connectTimeout)
	defer stop()
	conn, err := p.dial(ctx, address)
	if err != nil {
		return nil, err
	}

	if err := startTLS(conn, direct, hello); err != nil {
		closeQuietly(conn)
		return nil, err
	}
	return conn, nil
}

func startTLS(conn net.Conn, direct bool, hello []byte) error {
	if err := conn.SetDeadline(time.Now().Add(connectTimeout)); err != nil {
		return err
	}
	if !direct {
		if _, err := conn.Write(sslRequest); err != nil {
			return err
		}
		var answer [1]byte
		if _, err := io.ReadFull(conn, answer[:]); err != nil {
			return err
		}
		if answer[0] != 'S' {
			return fmt.Errorf("server answered %q to the SSLRequest", answer)
		}
	}
	if _, err := conn.Write(hello); err != nil {
		return err
	}
	return conn.SetDeadline(time.Time{})
}

// relay passes data in both directions until both are done, and returns how
// much that was.
func relay(client, server net.Conn) (received, sent int64) {
	done := make(chan struct{})
	go func() {
		defer close(done)
		received, _ = io.Copy(server, client)
		closeWrite(server)
	}()

	sent, _ = io.Copy(client, server)
	closeWrite(client)
	_ = client.SetReadDeadline(time.Now().Add(closeTimeout))
	<-done
	return received, sent
}

func closeWrite(conn net.Conn) {
	if c, ok := conn.(interface{ CloseWrite() error }); ok {
		_ = c.CloseWrite()
	}
}

func closeQuietly(c io.Closer) { _ = c.Close() }
