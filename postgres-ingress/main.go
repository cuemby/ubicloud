// Postgres ingress: lets clients without IPv6 connect to databases that only
// have an IPv6 address. See README.md.
package main

import (
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		slog.Error("postgres-ingress failed", "error", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	flags := flag.NewFlagSet("postgres-ingress", flag.ExitOnError)
	configPath := flags.String("config", "/etc/postgres-ingress/config.json", "configuration file, which is read again on SIGHUP")
	check := flags.Bool("check", false, "check the configuration file and exit")
	ports := flags.String("ports", "5432,6432", "ports to accept connections on, and to connect to on the databases")
	metricsAddress := flags.String("metrics", "127.0.0.1:9434", "address to serve metrics on")
	peerPort := flags.Uint("peer-port", 5434, "port on which the ingresses exchange cancel requests")
	maxConnections := flags.Int64("max-connections", 20000, "maximum number of client connections")
	_ = flags.Parse(args)

	c, err := loadConfig(*configPath)
	if err != nil || *check {
		return err
	}
	if *peerPort == 0 || *peerPort > 65535 {
		return errors.New("invalid peer port")
	}

	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	p := newProxy(c, log, *maxConnections, uint16(*peerPort))

	// Before telling systemd that the service is ready, as a signal would
	// otherwise end the process
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGHUP, syscall.SIGTERM, syscall.SIGINT)

	failed := make(chan error, 1)
	start := func(serve func() error) {
		go func() {
			if err := serve(); err != nil {
				select {
				case failed <- err:
				default:
				}
			}
		}()
	}

	for _, portString := range strings.Split(*ports, ",") {
		port, err := strconv.ParseUint(portString, 10, 16)
		if err != nil {
			return fmt.Errorf("invalid port: %w", err)
		}
		listener, err := net.Listen("tcp", ":"+portString)
		if err != nil {
			return err
		}
		start(func() error { return p.serve(listener, uint16(port)) })
	}
	for address, handler := range map[string]http.Handler{
		*metricsAddress: p.metricsHandler(),
		":" + strconv.FormatUint(uint64(*peerPort), 10): p.peerHandler(),
	} {
		listener, err := net.Listen("tcp", address)
		if err != nil {
			return err
		}
		server := &http.Server{Handler: handler, ReadTimeout: 10 * time.Second, IdleTimeout: 2 * time.Minute}
		start(func() error { return server.Serve(listener) })
	}

	if err := notifyReady(); err != nil {
		return err
	}
	log.Info("started", "ports", *ports, "databases", len(c.databases))

	for {
		select {
		case err := <-failed:
			return err
		case s := <-signals:
			if s != syscall.SIGHUP {
				log.Info("stopping", "signal", s.String(), "sessions", p.metrics.activeSessions.Load())
				return nil
			}
			if err := p.reload(*configPath); err != nil {
				log.Error("configuration not reloaded", "error", err)
				continue
			}
			log.Info("configuration reloaded", "databases", len(p.config.Load().databases))
		}
	}
}

// notifyReady tells systemd that connections are accepted, if it started the
// process. See sd_notify(3).
func notifyReady() error {
	path := os.Getenv("NOTIFY_SOCKET")
	if path == "" {
		return nil
	}
	conn, err := net.Dial("unixgram", path)
	if err != nil {
		return err
	}
	defer closeQuietly(conn)
	_, err = conn.Write([]byte("READY=1"))
	return err
}
