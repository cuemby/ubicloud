package main

import (
	"net/netip"
	"sync"
)

// A client can have this many connections that didn't get to a database yet.
// They are not counted as sessions, so that a client at its limit can still
// cancel queries.
const maxHandshakesPerClient = 100

// target is a database server that a session is connected to.
type target struct {
	databaseID string
	address    netip.AddrPort
}

// clientTable tracks the open connections by client address.
type clientTable struct {
	mu      sync.Mutex
	clients map[netip.Addr]*client
}

type client struct {
	handshakes int
	sessions   int
	targets    map[target]int
}

func newClientTable() *clientTable {
	return &clientTable{clients: make(map[netip.Addr]*client)}
}

// beginHandshake returns false if the client has too many unfinished ones.
func (t *clientTable) beginHandshake(address netip.Addr) bool {
	t.mu.Lock()
	defer t.mu.Unlock()

	c := t.clients[address]
	if c == nil {
		c = &client{targets: make(map[target]int)}
		t.clients[address] = c
	}
	if c.handshakes >= maxHandshakesPerClient {
		return false
	}
	c.handshakes++
	return true
}

func (t *clientTable) endHandshake(address netip.Addr) {
	t.mu.Lock()
	defer t.mu.Unlock()

	t.clients[address].handshakes--
	t.forgetIdle(address)
}

// beginSession returns false if the client already has limit sessions. The
// client must be in a handshake.
func (t *clientTable) beginSession(address netip.Addr, to target, limit int) bool {
	t.mu.Lock()
	defer t.mu.Unlock()

	c := t.clients[address]
	if c.sessions >= limit {
		return false
	}
	c.sessions++
	c.targets[to]++
	return true
}

func (t *clientTable) endSession(address netip.Addr, to target) {
	t.mu.Lock()
	defer t.mu.Unlock()

	c := t.clients[address]
	c.sessions--
	if c.targets[to]--; c.targets[to] == 0 {
		delete(c.targets, to)
	}
	t.forgetIdle(address)
}

func (t *clientTable) forgetIdle(address netip.Addr) {
	if c := t.clients[address]; c.handshakes == 0 && c.sessions == 0 {
		delete(t.clients, address)
	}
}

// targets returns the servers that the client has sessions with on the port.
func (t *clientTable) targets(address netip.Addr, port uint16) []target {
	t.mu.Lock()
	defer t.mu.Unlock()

	c := t.clients[address]
	if c == nil {
		return nil
	}
	var targets []target
	for to := range c.targets {
		if to.address.Port() == port {
			targets = append(targets, to)
		}
	}
	return targets
}
