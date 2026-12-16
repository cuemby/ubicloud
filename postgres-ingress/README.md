# postgres-ingress

Lets clients that only have IPv4 connect to PostgreSQL databases that only
have an IPv6 address. All databases share one IPv4 address: the program
reads the hostname that the client wants to connect to from the start of
the TLS handshake (SNI), and passes the connection on to that database.

It does not decrypt anything and has no certificates. TLS is between the
client and the database, so `sslmode=verify-full` and
`channel_binding=require` work.

How to run it as part of the control plane is described in
[Postgres ingress](../docs/operator/postgres-ingress.md).

## What it does with a connection

1. It answers the `SSLRequest` that PostgreSQL clients start with. Clients
   that start with TLS directly (`sslnegotiation=direct`) are supported too.
2. It reads the `ClientHello`, and looks up the hostname in its
   configuration. If there is no such database, the client gets the TLS
   alert "unrecognized name".
3. It checks that the client's address is allowed to connect to this port
   of the database. If not, the client gets the TLS alert "access denied".
4. It connects to the same port of the database, in the same way as the
   client did, and passes on the `ClientHello` and all that follows.

A cancel request has no hostname. It is offered to each database that the
client's address has open sessions with, on the same port. PostgreSQL
ignores it unless it has the secret key of the session. As the hostname of a
database can have the addresses of several ingresses, the request is also
sent to the others, which do the same.

## Building

It only needs the Go standard library.

```
$ CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" .
```

## Running

```
$ ./postgres-ingress -config config.json
```

`-help` lists the options. `-check` only checks the configuration file.
`SIGHUP` loads it again. That affects new connections, and keeps the open
ones. If the new file is invalid, the old configuration stays in use.

```json
{
  "max_connections_per_client": 500,
  "peers": ["fd00::2"],
  "databases": [
    {
      "id": "pg1",
      "hostname": "db.example.com",
      "address": "2001:db8::1",
      "allow": {"5432": ["0.0.0.0/0"], "6432": ["192.0.2.0/24"]}
    }
  ]
}
```

It logs JSON to the standard output, with the client's address for each
session and the address and port that the database sees instead. Metrics in
the Prometheus format are on `http://127.0.0.1:9434/metrics`.

## Limits

- A client address can have `max_connections_per_client` sessions, and 100
  connections that did not get to a database yet.
- A cancel request that is sent over TLS, as with `PQcancelBlocking` in
  `libpq` 17, looks like a new session. It counts as one, and is rejected if
  the client's address is at its limit. Unencrypted cancel requests are not.
- A client has 10 seconds to send its `ClientHello`.
- `-max-connections` limits all client connections, 20000 by default.

Only other ingresses may connect to the `-peer-port`. The program checks
that they are in `peers`, and a firewall should do so too.

## Testing

```
$ go test -race ./...
```
