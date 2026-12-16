package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"strconv"
	"strings"
)

// configFile is the format of the configuration file, which the control plane
// writes.
type configFile struct {
	// MaxConnectionsPerClient limits the sessions of one client address.
	MaxConnectionsPerClient int `json:"max_connections_per_client"`
	// Peers are the addresses of the other ingresses that clients can reach by
	// the same hostnames. Cancel requests are exchanged with them.
	Peers     []string         `json:"peers"`
	Databases []configDatabase `json:"databases"`
}

type configDatabase struct {
	ID       string `json:"id"`
	Hostname string `json:"hostname"`
	Address  string `json:"address"`
	// Allow has the networks that can connect, by port. A port that isn't
	// listed can't be connected to.
	Allow map[string][]string `json:"allow"`
}

// config is a validated configuration. It is never modified, only replaced.
type config struct {
	maxConnectionsPerClient int
	peers                   []netip.Addr
	// databases by hostname, in lower case
	databases map[string]*database
}

type database struct {
	id      string
	address netip.Addr
	allow   map[uint16][]netip.Prefix
}

func (d *database) allows(client netip.Addr, port uint16) bool {
	for _, prefix := range d.allow[port] {
		if prefix.Contains(client) {
			return true
		}
	}
	return false
}

func (c *config) isPeer(address netip.Addr) bool {
	for _, peer := range c.peers {
		if peer == address {
			return true
		}
	}
	return false
}

func loadConfig(path string) (*config, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return parseConfig(data)
}

func parseConfig(data []byte) (*config, error) {
	var file configFile
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&file); err != nil {
		return nil, fmt.Errorf("invalid configuration: %w", err)
	}
	if _, err := decoder.Token(); !errors.Is(err, io.EOF) {
		return nil, errors.New("invalid configuration: data after the end")
	}

	if file.MaxConnectionsPerClient < 1 {
		return nil, errors.New("max_connections_per_client must be positive")
	}

	c := &config{
		maxConnectionsPerClient: file.MaxConnectionsPerClient,
		databases:               make(map[string]*database, len(file.Databases)),
	}

	for _, peer := range file.Peers {
		address, err := netip.ParseAddr(peer)
		if err != nil {
			return nil, fmt.Errorf("invalid peer: %w", err)
		}
		c.peers = append(c.peers, address.Unmap())
	}

	for _, entry := range file.Databases {
		db, err := parseDatabase(entry)
		if err != nil {
			return nil, fmt.Errorf("database %q: %w", entry.ID, err)
		}
		hostname := strings.ToLower(entry.Hostname)
		if _, ok := c.databases[hostname]; ok {
			return nil, fmt.Errorf("database %q: hostname %q is used twice", entry.ID, hostname)
		}
		c.databases[hostname] = db
	}

	return c, nil
}

func parseDatabase(entry configDatabase) (*database, error) {
	if entry.ID == "" || entry.Hostname == "" {
		return nil, errors.New("id and hostname are required")
	}

	address, err := netip.ParseAddr(entry.Address)
	if err != nil {
		return nil, err
	}

	db := &database{id: entry.ID, address: address, allow: make(map[uint16][]netip.Prefix, len(entry.Allow))}
	for portString, cidrs := range entry.Allow {
		port, err := strconv.ParseUint(portString, 10, 16)
		if err != nil {
			return nil, fmt.Errorf("invalid port: %w", err)
		}
		for _, cidr := range cidrs {
			prefix, err := netip.ParsePrefix(cidr)
			if err != nil {
				return nil, err
			}
			db.allow[uint16(port)] = append(db.allow[uint16(port)], prefix)
		}
	}
	return db, nil
}
