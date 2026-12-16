package main

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func freePort(t *testing.T) string {
	t.Helper()
	listener := listen(t)
	defer closeQuietly(listener)
	_, port, err := net.SplitHostPort(listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	return port
}

func writeConfig(t *testing.T, path string, databases int) {
	t.Helper()
	entries := make([]string, databases)
	for i := range entries {
		entries[i] = fmt.Sprintf(`{"id": "pg%d", "hostname": "db%d.example.com", "address": "2001:db8::1"}`, i, i)
	}
	data := `{"max_connections_per_client": 1, "databases": [` + strings.Join(entries, ",") + `]}`
	if err := os.WriteFile(path, []byte(data), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestCheck(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.json")
	if err := run([]string{"-check", "-config", path}); err == nil {
		t.Error("missing file was accepted")
	}
	writeConfig(t, path, 1)
	if err := run([]string{"-check", "-config", path}); err != nil {
		t.Error(err)
	}
}

func TestRun(t *testing.T) {
	directory := t.TempDir()
	path := filepath.Join(directory, "config.json")
	writeConfig(t, path, 1)

	socket := filepath.Join(directory, "notify")
	notifications, err := net.ListenUnixgram("unixgram", &net.UnixAddr{Name: socket, Net: "unixgram"})
	if err != nil {
		t.Fatal(err)
	}
	defer closeQuietly(notifications)
	t.Setenv("NOTIFY_SOCKET", socket)

	port, metricsAddress := freePort(t), "127.0.0.1:"+freePort(t)
	stopped := make(chan error, 1)
	go func() {
		stopped <- run([]string{"-config", path, "-ports", port, "-metrics", metricsAddress, "-peer-port", freePort(t)})
	}()

	if err := notifications.SetReadDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}
	if got := read(t, notifications, len("READY=1")); got != "READY=1" {
		t.Fatalf("got notification %q", got)
	}
	conn, err := net.Dial("tcp", "127.0.0.1:"+port)
	if err != nil {
		t.Fatal(err)
	}
	defer closeQuietly(conn)
	requestTLS(t, conn)

	writeConfig(t, path, 2)
	if err := syscall.Kill(os.Getpid(), syscall.SIGHUP); err != nil {
		t.Fatal(err)
	}
	eventually(t, "the configuration is reloaded", func() bool {
		response, err := http.Get("http://" + metricsAddress + "/metrics")
		if err != nil {
			return false
		}
		defer closeQuietly(response.Body)
		body, err := io.ReadAll(response.Body)
		return err == nil && strings.Contains(string(body), "postgres_ingress_databases 2\n")
	})

	if err := syscall.Kill(os.Getpid(), syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	if err := <-stopped; err != nil {
		t.Error(err)
	}
}
