# Boot images

Virtual machines start from boot images that hosts download from a bucket
you run (see [External services](external-services.md#boot-images) for the
bucket settings). In production the control plane only accepts an image if
it knows the SHA-256 checksum of that image name, architecture and version.

The checksums of the images the upstream project publishes are in the code.
Some of those images, such as the PostgreSQL ones, are not available to the
public, so you have to build your own. This page covers how to:

1. [build the PostgreSQL image](#build-the-postgresql-image);
2. [copy the Ubuntu images](#copy-the-ubuntu-images);
3. [upload them](#upload-the-images) to your bucket;
4. [register their versions](#register-the-versions) with the control plane;
5. [download them to hosts](#download-to-hosts).

## Names and versions

The key of an object in the bucket is
`<image name>-<architecture>-<version>.<suffix>`:

| Image | Image name | Suffix | Example key |
| --- | --- | --- | --- |
| PostgreSQL on Ubuntu 26.04 | `postgres-ubuntu-2604` | `raw` | `postgres-ubuntu-2604-x64-20261215.1.0-example.raw` |
| PostgreSQL on Ubuntu 22.04 | `postgres-ubuntu-2204` | `raw` | `postgres-ubuntu-2204-x64-20261215.1.0-example.raw` |
| Ubuntu 26.04 | `ubuntu-resolute` | `img` | `ubuntu-resolute-x64-20260520.img` |
| Ubuntu 24.04 | `ubuntu-noble` | `img` | `ubuntu-noble-x64-20250502.1.img` |
| Ubuntu 22.04 | `ubuntu-jammy` | `img` | `ubuntu-jammy-x64-20250508.img` |
| Debian 13, for new MinIO servers | `debian-13` | `raw` | `debian-13-x64-20260601-2496.raw` |

The architecture is `x64` or `arm64`.

Versions are compared **as text**, and the highest one is the latest. Use
the build date, two counters and a name of your own,
`YYYYMMDD.X.Y-<operator>`, for the images you build, and keep each counter
to one digit: `20261215.10.0-example` sorts before `20261215.9.0-example`.
Never reuse a version for a different file, because hosts that already have
the version do not download it again.

The name at the end keeps your versions apart from those of the upstream
project, which uses `YYYYMMDD.X.Y` for the same image names. If an upgrade
added a version you already use to the code, with the checksum of a
different file, the control plane would refuse to start. The name can have
letters, digits, `.`, `_` and `-`. `20261215.1.0-example` sorts just after
`20261215.1.0`, and before any later upstream version.

Ubuntu images that you copy without changes keep the version Ubuntu gave
them: the file is the same, so its checksum is too.

The control plane also compares the version of a PostgreSQL image with the
oldest image that supports an upgrade to a PostgreSQL version
(`UPGRADE_IMAGE_MIN_VERSIONS` in `model/postgres/postgres_resource.rb`), so
the date has to be the real build date.

## Build the PostgreSQL image

The image is built with the scripts in
[ubicloud/postgres-vm-images](https://github.com/ubicloud/postgres-vm-images),
which are under the MIT licence. They start from the Ubuntu cloud image and
add the PostgreSQL packages, extensions, WAL-G, PgBouncer and the monitoring
programs.

You need:

- A machine with Ubuntu 24.04 or newer, of the same architecture as your
  hosts. The script does not build for another architecture.
- Root access. The script mounts disk images with loop devices, so most
  containers do not work.
- At least 12 GB of free disk space for the default image size. The script's
  own instructions recommend 20 GB, and at least 4 GB of memory.
- Internet access, for the Ubuntu image, packages and source code.

Use a machine that you can throw away afterwards: the script installs and
upgrades packages on the machine itself. The build was not tried for this
guide; the commands below follow the scripts and their instructions.

```sh
git clone https://github.com/ubicloud/postgres-vm-images
cd postgres-vm-images
git rev-parse HEAD   # Note the commit, to know what the image contains

# Arguments: disk size in GB, upgrade packages first, Ubuntu release
sudo ./build.sh 12 true 2604
```

The result is `postgres-x64-image.raw`, or `postgres-arm64-image.raw` on an
arm64 machine. Give it the name of its key in the bucket, and compute the
checksum:

```sh
version=$(date -u +%Y%m%d).1.0-example   # Use your own name for "example"
image=postgres-ubuntu-2604-x64-$version.raw
sudo mv postgres-x64-image.raw "$image"
sha256sum "$image" | tee "$image.sha256"
```

For Ubuntu 22.04, pass `2204` as the last argument of `build.sh` and use
`postgres-ubuntu-2204` in the name. New databases use the image that
`POSTGRES_DEFAULT_IMAGE_FAMILY` names without `postgres-`, by default
`ubuntu-2604`, so you only need the 22.04 image if you change that setting or
already have databases on it.

## Copy the Ubuntu images

In production, hosts download the Ubuntu images from your bucket too. Their
checksums are already in `BOOT_IMAGE_SHA256` in
`prog/download_boot_image.rb`, so versions listed there need no registering.

Download the version you want from Ubuntu, under the name of its key in the
bucket. Ubuntu calls the x64 architecture `amd64`:

```sh
version=20250502.1
image=ubuntu-noble-x64-$version.img
curl -fL -o "$image" \
  "https://cloud-images.ubuntu.com/releases/noble/release-$version/ubuntu-24.04-server-cloudimg-amd64.img"
sha256sum "$image"
```

The checksum must be the one in `BOOT_IMAGE_SHA256`. Do not convert the
file: the checksum is of the file as downloaded, and hosts convert it
themselves.

| Image name | Directory | File name |
| --- | --- | --- |
| `ubuntu-resolute` | `releases/resolute/release-<version>/` | `ubuntu-26.04-server-cloudimg-<amd64 or arm64>.img` |
| `ubuntu-noble` | `releases/noble/release-<version>/` | `ubuntu-24.04-server-cloudimg-<amd64 or arm64>.img` |
| `ubuntu-jammy` | `releases/jammy/release-<version>/` | `ubuntu-22.04-server-cloudimg-<amd64 or arm64>.img` |

Ubuntu removes old releases after a while. If the version in the table is
gone, download a newer one, compare it with the `SHA256SUMS` file in the same
directory, and [register](#register-the-versions) it.

Debian and AlmaLinux images work the same way. Their addresses are in
`Prog::DownloadBootImage.upstream_url`, and their suffixes are `raw` and
`qcow2`.

## Upload the images

Any S3 client works. With the AWS command line client, and credentials that
can write to the bucket:

```sh
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... AWS_DEFAULT_REGION=auto
aws s3 cp "$image" "s3://<bucket>/$image" --endpoint-url "<endpoint>"
```

Put the files at the top of the bucket, not in a directory, and keep the
bucket private: hosts get a download link that is valid for an hour. Give
the control plane its own credentials, which only need to read the bucket,
in `UBICLOUD_IMAGES_R2_ACCESS_KEY` and `UBICLOUD_IMAGES_R2_SECRET_KEY`.

## Register the versions

List the versions you added in a YAML or JSON file, by image name,
architecture and version:

```yaml
postgres-ubuntu-2604:
  x64:
    "20261215.1.0-example": "<SHA-256 of postgres-ubuntu-2604-x64-20261215.1.0-example.raw>"
ubuntu-noble:
  x64:
    "20261201": "<SHA-256 of ubuntu-noble-x64-20261201.img>"
```

Put quotes around versions and checksums, because YAML reads some of them as
numbers otherwise. Then set `BOOT_IMAGES_FILE` to the path of the file for
all control-plane processes, and restart them.

The entries are added to the versions in the code. The file cannot change
the checksum of a version that is also in the code: an entry for such a
version must have the same checksum. Without `BOOT_IMAGES_FILE`, only the
versions in the code are accepted.

Write each image name once, each architecture once per image, and each
version once per architecture. For example, put `x64` and `arm64` under the
same `postgres-ubuntu-2604`.

The file is read once, when a process starts. In production, a process
refuses to start if the file is missing or has a mistake, such as a repeated
key, an unknown architecture or a checksum that is not 64 hexadecimal
digits. The error begins with `invalid boot images file`.

**The latest version must be in your bucket.** When no version is given, a
host downloads the highest version of the image in the code and the file
together. If the code has a higher version than yours, the download fails,
because your bucket does not have that file. To check, run this in
[`bin/pry`](production-install.md#ruby-console):

```ruby
Prog::DownloadBootImage::BOOT_IMAGE_SHA256.dig("postgres-ubuntu-2604", "x64").keys.max
```

Check it again after every [upgrade](upgrades.md#boot-images), because a new
commit can add versions. If the result is not your version, build a newer
image, or give the version explicitly when you download.

Before you deploy an upgrade, also check that it does not add a version from
your file with a different checksum. In production, the control plane then
refuses to start, with an error that ends in `is already in the code with a
different SHA-256 checksum`. Versions that end in
[your own name](#names-and-versions) avoid this.

## Download to hosts

New hosts download the images in the `default_boot_images` argument of
`Prog::Vm::HostNexus.assemble` (see [Region bring-up](region-bring-up.md)).
For hosts you already have, use **Download Boot Image** on the page of the
host in the admin site, or in
[`bin/pry`](production-install.md#ruby-console):

```ruby
VmHost["<host ubid>"].download_boot_image("postgres-ubuntu-2604", version: "20261215.1.0-example")
```

To download an image to many hosts, use the boot image rollout described in
[Upgrades](upgrades.md#boot-images). Try a new image on one host first: make
a test database there, and check that it starts, takes a backup and can be
restored, before you use the image for customers.

A host deletes a downloaded file whose checksum is wrong. The control plane
tries again up to 10 times, then logs `Failed to download boot image`.
