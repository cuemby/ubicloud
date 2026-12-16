package main

import (
	"fmt"
	"io"
	"net/http"
	"sync/atomic"
)

// result is how a connection ended, or where it got to.
type result int

const (
	resultSession result = iota
	resultCancel
	resultClosedEarly
	resultInvalid
	resultPlaintext
	resultUnknownHostname
	resultAccessDenied
	resultTooManyConnections
	resultDatabaseUnreachable
	resultCount
)

var resultNames = [resultCount]string{
	"session", "cancel", "closed_early", "invalid", "plaintext", "unknown_hostname",
	"access_denied", "too_many_connections", "database_unreachable",
}

func (r result) String() string { return resultNames[r] }

type metrics struct {
	connections       [resultCount]atomic.Int64
	activeConnections atomic.Int64
	activeSessions    atomic.Int64
	bytesFromClients  atomic.Int64
	bytesToClients    atomic.Int64
	cancelsOffered    atomic.Int64
	reloads           atomic.Int64
	failedReloads     atomic.Int64
}

func (p *proxy) writeMetrics(w io.Writer) {
	metric := func(name, kind, help string, value int64) {
		_, _ = fmt.Fprintf(w, "# HELP %[1]s %[3]s\n# TYPE %[1]s %[2]s\n%[1]s %[4]d\n", name, kind, help, value)
	}

	const connections = "postgres_ingress_connections_total"
	_, _ = fmt.Fprintf(w, "# HELP %[1]s Client connections by result.\n# TYPE %[1]s counter\n", connections)
	for i := range p.metrics.connections {
		_, _ = fmt.Fprintf(w, "%s{result=%q} %d\n", connections, result(i), p.metrics.connections[i].Load())
	}
	metric("postgres_ingress_active_connections", "gauge", "Open client connections.", p.metrics.activeConnections.Load())
	metric("postgres_ingress_active_sessions", "gauge", "Client connections that are connected to a database.", p.metrics.activeSessions.Load())
	metric("postgres_ingress_received_bytes_total", "counter", "Bytes passed from clients to databases in ended sessions.", p.metrics.bytesFromClients.Load())
	metric("postgres_ingress_sent_bytes_total", "counter", "Bytes passed from databases to clients in ended sessions.", p.metrics.bytesToClients.Load())
	metric("postgres_ingress_cancels_offered_total", "counter", "Cancel requests passed to a database.", p.metrics.cancelsOffered.Load())
	metric("postgres_ingress_config_reloads_total", "counter", "Successful configuration reloads.", p.metrics.reloads.Load())
	metric("postgres_ingress_config_reload_failures_total", "counter", "Configuration reloads that kept the old configuration.", p.metrics.failedReloads.Load())
	metric("postgres_ingress_databases", "gauge", "Databases in the configuration.", int64(len(p.config.Load().databases)))
}

func (p *proxy) metricsHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /metrics", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		p.writeMetrics(w)
	})
	return mux
}
