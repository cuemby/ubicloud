# ubi

`ubi` the command line program for interacting with Ubicloud.

# Building

With `make`:

```
$ make
```

Directly with `go build`:

```
$ go build -ldflags "-s -w -X main.version=`cat version.txt`" -tags osusergo,netgo
```

To change the API URL used when `UBI_URL` is not set, add
`-X main.defaultURL=https://api.example.com/cli` to `-ldflags`, or set
`UBI_DEFAULT_URL` when running `rake ubi` or `rake ubi-release`.

# Running

First, make sure `UBI_TOKEN` in the environment is set to your Ubicloud personal
access token. Then run it:

```
$ ubi
```

# License

APGL
