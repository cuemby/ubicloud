package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"sync"
	"time"
)

const (
	cancelTimeout = 5 * time.Second
	// The client waits for all of them, so don't spend long on one that is down.
	cancelConnectTimeout = time.Second
	// The servers that a cancel request is offered to at the same time
	cancelConcurrency = 16
)

// A cancel request has no hostname, and is usually not encrypted. It only has
// the process ID and secret key of the session, which the ingress doesn't know,
// as it can't read the session. So offer it to each database that the client
// has a session with: Postgres ignores it unless the secret key is right.
//
// The hostname of a database has the address of each ingress, and a client that
// looks it up again for the cancel request can get to another one than its
// session. So offer it to the other ingresses too.
func (p *proxy) cancel(client netip.Addr, port uint16, message []byte) {
	var wg sync.WaitGroup
	for _, peer := range p.config.Load().peers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := p.sendCancelToPeer(peer, client, port, message); err != nil {
				p.log.Warn("cancel request not passed to peer", "peer", peer, "client", client, "error", err)
			}
		}()
	}
	p.cancelLocal(client, port, message)
	wg.Wait()
}

func (p *proxy) cancelLocal(client netip.Addr, port uint16, message []byte) {
	var wg sync.WaitGroup
	slots := make(chan struct{}, cancelConcurrency)
	for _, to := range p.clients.targets(client, port) {
		wg.Add(1)
		slots <- struct{}{}
		go func() {
			defer wg.Done()
			defer func() { <-slots }()
			if err := p.offerCancel(to, message); err != nil {
				p.log.Warn("cancel request failed", "database", to.databaseID, "client", client, "error", err)
				return
			}
			p.metrics.cancelsOffered.Add(1)
		}()
	}
	wg.Wait()
}

func (p *proxy) offerCancel(to target, message []byte) error {
	ctx, stop := context.WithTimeout(context.Background(), cancelConnectTimeout)
	defer stop()
	conn, err := p.dial(ctx, to.address)
	if err != nil {
		return err
	}
	defer closeQuietly(conn)

	if err := conn.SetDeadline(time.Now().Add(cancelTimeout)); err != nil {
		return err
	}
	if _, err := conn.Write(message); err != nil {
		return err
	}
	// Postgres closes the connection once it has handled the request.
	_, err = io.Copy(io.Discard, conn)
	return err
}

type peerCancel struct {
	Client  netip.Addr `json:"client"`
	Port    uint16     `json:"port"`
	Message []byte     `json:"message"`
}

func (p *proxy) sendCancelToPeer(peer, client netip.Addr, port uint16, message []byte) error {
	body, err := json.Marshal(peerCancel{Client: client, Port: port, Message: message})
	if err != nil {
		return err
	}
	ctx, stop := context.WithTimeout(context.Background(), cancelTimeout)
	defer stop()
	url := "http://" + net.JoinHostPort(peer.String(), strconv.Itoa(int(p.peerPort))) + "/cancel"
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	response, err := p.peerClient.Do(request)
	if err != nil {
		return err
	}
	defer func() { _ = response.Body.Close() }()
	if response.StatusCode != http.StatusNoContent {
		return fmt.Errorf("status %d", response.StatusCode)
	}
	return nil
}

// peerHandler takes cancel requests from the other ingresses. Nobody else may
// send them, as they say which client they are from.
func (p *proxy) peerHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /cancel", func(w http.ResponseWriter, r *http.Request) {
		from, err := netip.ParseAddrPort(r.RemoteAddr)
		if err != nil || !p.config.Load().isPeer(from.Addr().Unmap()) {
			http.Error(w, "not a peer", http.StatusForbidden)
			return
		}
		request, err := parsePeerCancel(http.MaxBytesReader(w, r.Body, 4096))
		if err != nil {
			http.Error(w, "invalid cancel request", http.StatusBadRequest)
			return
		}
		p.cancelLocal(request.Client, request.Port, request.Message)
		w.WriteHeader(http.StatusNoContent)
	})
	return mux
}

func parsePeerCancel(body io.Reader) (peerCancel, error) {
	var request peerCancel
	if err := json.NewDecoder(body).Decode(&request); err != nil {
		return request, err
	}
	opened, err := readOpening(struct {
		io.Reader
		io.Writer
	}{bytes.NewReader(request.Message), io.Discard})
	if err != nil {
		return request, err
	}
	if len(opened.cancel) != len(request.Message) {
		return request, errors.New("not a cancel request")
	}
	return request, nil
}
