package main

import (
	"bytes"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
)

// The requests a client can start a connection with. See
// https://www.postgresql.org/docs/current/protocol-message-formats.html
const (
	cancelRequestCode = 80877102
	sslRequestCode    = 80877103
	gssEncRequestCode = 80877104

	// The secret key of a cancel request has 4 bytes, and up to 256 since
	// version 3.2 of the protocol.
	minCancelRequestLength = 16
	maxCancelRequestLength = 268

	// As in Postgres (MAX_STARTUP_PACKET_LENGTH)
	maxStartupLength = 10000

	tlsHandshakeRecord = 22
)

var sslRequest = []byte{0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x2f}

// TLS alerts, which tell a client that is waiting for the answer to its
// ClientHello why it can't connect.
type tlsAlert byte

const (
	alertAccessDenied     tlsAlert = 49
	alertInternalError    tlsAlert = 80
	alertUnrecognizedName tlsAlert = 112
)

func (a tlsAlert) record() []byte {
	const alertRecord, fatal = 21, 2
	return []byte{alertRecord, 3, 1, 0, 2, fatal, byte(a)}
}

var (
	errNotPostgres = errors.New("not a Postgres client")
	errPlaintext   = errors.New("client did not request TLS")
)

// opening is how a client started its connection.
type opening struct {
	// cancel is the cancel request, or nil if the client wants a session.
	cancel []byte
	// direct is set if the client started with TLS instead of asking for it
	// with an SSLRequest.
	direct bool
	// firstByte is the already read first byte of the ClientHello, if direct.
	firstByte byte
}

// readOpening reads what the client sends before its ClientHello, and accepts
// its request for TLS.
func readOpening(conn io.ReadWriter) (opening, error) {
	// A client that supports GSSAPI encryption asks for that first, and for TLS
	// if it is turned down.
	for gssRequested := false; ; gssRequested = true {
		var header [8]byte
		if _, err := io.ReadFull(conn, header[:1]); err != nil {
			return opening{}, err
		}
		if header[0] == tlsHandshakeRecord && !gssRequested {
			return opening{direct: true, firstByte: header[0]}, nil
		}
		if _, err := io.ReadFull(conn, header[1:]); err != nil {
			return opening{}, err
		}

		length := binary.BigEndian.Uint32(header[:4])
		code := binary.BigEndian.Uint32(header[4:])
		switch {
		case code == sslRequestCode && length == 8:
			_, err := conn.Write([]byte{'S'})
			return opening{}, err
		case code == gssEncRequestCode && length == 8 && !gssRequested:
			if _, err := conn.Write([]byte{'N'}); err != nil {
				return opening{}, err
			}
		case code == cancelRequestCode && length >= minCancelRequestLength && length <= maxCancelRequestLength:
			message := make([]byte, length)
			copy(message, header[:])
			_, err := io.ReadFull(conn, message[8:])
			return opening{cancel: message}, err
		case code>>16 == 3 && length >= 8 && length <= maxStartupLength:
			// Closing a connection with unread data resets it, and the client may
			// not get to see the error.
			if _, err := io.CopyN(io.Discard, conn, int64(length)-8); err != nil {
				return opening{}, err
			}
			if _, err := conn.Write(errorResponse("28000", "SSL connection is required")); err != nil {
				return opening{}, err
			}
			return opening{}, errPlaintext
		default:
			return opening{}, errNotPostgres
		}
	}
}

// errorResponse is the message that Postgres reports errors with before a
// session is encrypted.
func errorResponse(sqlState, message string) []byte {
	var body bytes.Buffer
	for _, field := range []string{"SFATAL", "VFATAL", "C" + sqlState, "M" + message} {
		body.WriteString(field)
		body.WriteByte(0)
	}
	body.WriteByte(0)

	response := binary.BigEndian.AppendUint32([]byte{'E'}, uint32(body.Len()+4))
	return append(response, body.Bytes()...)
}

// readOnlyConn lets the TLS library read a ClientHello without answering it.
type readOnlyConn struct {
	net.Conn
	reader io.Reader
}

func (c readOnlyConn) Read(b []byte) (int, error)  { return c.reader.Read(b) }
func (c readOnlyConn) Write(b []byte) (int, error) { return 0, io.ErrClosedPipe }

// readClientHello returns the hostname that the client wants to connect to,
// which is empty if it doesn't send one, and all bytes that were read. These
// have to be passed on, as the ingress is not part of the TLS session.
func readClientHello(reader io.Reader) (string, []byte, error) {
	var (
		raw        bytes.Buffer
		serverName string
		peeked     = errors.New("peeked")
	)

	err := tls.Server(readOnlyConn{reader: io.TeeReader(reader, &raw)}, &tls.Config{
		GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
			serverName = hello.ServerName
			return nil, peeked
		},
	}).Handshake()
	if !errors.Is(err, peeked) {
		return "", nil, fmt.Errorf("reading ClientHello: %w", err)
	}
	return serverName, raw.Bytes(), nil
}
