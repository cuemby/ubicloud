package main

import (
	"net/netip"
	"strings"
	"testing"
)

func TestParseConfig(t *testing.T) {
	c, err := parseConfig([]byte(`{
		"max_connections_per_client": 5,
		"peers": ["fd00::2"],
		"databases": [{
			"id": "pg1", "hostname": "DB.example.com", "address": "2001:db8::1",
			"allow": {"5432": ["192.0.2.0/24", "198.51.100.1/32"], "6432": []}
		}]
	}`))
	if err != nil {
		t.Fatal(err)
	}

	db := c.databases["db.example.com"]
	if db == nil || db.id != "pg1" || db.address != netip.MustParseAddr("2001:db8::1") {
		t.Fatalf("unexpected database: %+v", db)
	}
	for _, tc := range []struct {
		client  string
		port    uint16
		allowed bool
	}{
		{"192.0.2.7", 5432, true},
		{"198.51.100.1", 5432, true},
		{"198.51.100.2", 5432, false},
		{"192.0.2.7", 6432, false},
		{"192.0.2.7", 22, false},
		{"2001:db8::7", 5432, false},
	} {
		if got := db.allows(netip.MustParseAddr(tc.client), tc.port); got != tc.allowed {
			t.Errorf("allows(%s, %d) = %v", tc.client, tc.port, got)
		}
	}
	if !c.isPeer(netip.MustParseAddr("fd00::2")) || c.isPeer(netip.MustParseAddr("fd00::3")) {
		t.Error("wrong peers")
	}
}

func TestParseConfigErrors(t *testing.T) {
	database := func(fields string) string {
		return `{"max_connections_per_client": 1, "databases": [` + fields + `]}`
	}
	for name, tc := range map[string]struct{ data, want string }{
		"not JSON":       {`{`, "invalid configuration"},
		"unknown field":  {`{"max_connections_per_client": 1, "allow": []}`, "unknown field"},
		"trailing data":  {`{"max_connections_per_client": 1} {}`, "data after the end"},
		"no limit":       {`{}`, "must be positive"},
		"peer":           {`{"max_connections_per_client": 1, "peers": ["x"]}`, "invalid peer"},
		"no hostname":    {database(`{"id": "pg1", "address": "::1"}`), "are required"},
		"address":        {database(`{"id": "pg1", "hostname": "a", "address": "b"}`), `database "pg1"`},
		"port":           {database(`{"id": "pg1", "hostname": "a", "address": "::1", "allow": {"65536": []}}`), "invalid port"},
		"network":        {database(`{"id": "pg1", "hostname": "a", "address": "::1", "allow": {"5432": ["1.2.3.4"]}}`), "ParsePrefix"},
		"hostname twice": {database(`{"id": "pg1", "hostname": "a", "address": "::1"}, {"id": "pg2", "hostname": "A", "address": "::2"}`), "used twice"},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := parseConfig([]byte(tc.data)); err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Errorf("got error %v, want one with %q", err, tc.want)
			}
		})
	}
}
