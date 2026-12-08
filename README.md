# Simple Monerod Docker

A simple and straightforward Dockerized monerod built from source and exposing standard ports.

## Actions

[![Latest Dockerfile build on push](https://github.com/sethforprivacy/simple-monerod-docker/actions/workflows/update-image-on-push.yml/badge.svg)](https://github.com/sethforprivacy/simple-monerod-docker/actions/workflows/update-image-on-push.yml)  

## Tags

I will always release the latest Monero version under the `latest` tag as well as the version number tag (i.e. `v0.18.0.0`).

`latest`: The latest tagged version of Monero from https://github.com/monero-project/monero/tags, built on an Alpine base image  
`vx.xx.x.x`: The version corresponding with the tagged version from https://github.com/monero-project/monero/tags, built on an Alpine base image  

## Recommended usage

I am using this container for my guide on running a Monero node:

https://sethforprivacy.com/guides/run-a-monero-node/

The ways I would generally recommend running this container for a personal or public Monero node are below.

monerod Docker w/o public RPC:

```bash
sudo docker run -d --restart unless-stopped --name="monerod" -v bitmonero:/home/monero/.bitmonero ghcr.io/sethforprivacy/simple-monerod:latest --rpc-restricted-bind-ip=0.0.0.0 --rpc-restricted-bind-port=18089 --no-igd --no-zmq --enable-dns-blocklist --ban-list=/home/monero/ban_list.txt
```

monerod Docker w/ public RPC:

```bash
sudo docker run -d --restart unless-stopped --name="monerod" -v bitmonero:/home/monero/.bitmonero ghcr.io/sethforprivacy/simple-monerod:latest  --rpc-restricted-bind-ip=0.0.0.0 --rpc-restricted-bind-port=18089 --public-node --no-igd --no-zmq --enable-dns-blocklist --ban-list=/home/monero/ban_list.txt
```

monerod Docker w/o public RPC (pruned):

```bash
sudo docker run -d --restart unless-stopped --name="monerod" -v bitmonero:/home/monero/.bitmonero ghcr.io/sethforprivacy/simple-monerod:latest  --rpc-restricted-bind-ip=0.0.0.0 --rpc-restricted-bind-port=18089 --no-igd --no-zmq --enable-dns-blocklist --ban-list=/home/monero/ban_list.txt --prune-blockchain
```

monerod Docker w/ public RPC (pruned):

```bash
sudo docker run -d --restart unless-stopped --name="monerod" -v bitmonero:/home/monero/.bitmonero ghcr.io/sethforprivacy/simple-monerod:latest  --rpc-restricted-bind-ip=0.0.0.0 --rpc-restricted-bind-port=18089 --public-node --no-igd --no-zmq --enable-dns-blocklist --ban-list=/home/monero/ban_list.txt --prune-blockchain
```

Learn more about all available options (flags) to configure monerod: [Monerod Reference Options](https://docs.getmonero.org/interacting/monerod-reference/#options)

## Security: Docker port publishing (0.0.0.0) and UFW

Docker publishes ports on all interfaces by default. If you use `-p` with `docker run` (for example, `-p 18089:18089`) or define `ports:` in `docker-compose.yml` (for example, `- 18089:18089`), Docker binds those ports to `0.0.0.0` unless you explicitly specify a host IP. This makes the service reachable from any network interface on the host.

This can also bypass UFW rules. Docker installs its own iptables rules that accept traffic to published ports before UFW’s filter rules are evaluated. As a result, even if UFW’s default policy is to deny incoming traffic, a published Docker port may still be reachable from the internet.

- If you do not want the restricted RPC exposed publicly, either do not publish it at all or bind it only to localhost:
  - docker run: `-p 127.0.0.1:18089:18089`
  - docker-compose.yml: `ports: ["127.0.0.1:18089:18089"]`
- For a public P2P node, it is normal to publish `18080`. Be deliberate about whether `18089` (restricted RPC) should be public.
- If you are running this container behind a firewall (e.g. at home behind a NAT router), it's usually okay to bind on 0.0.0.0

## Running as a different user

The container starts as root only briefly: the entrypoint normalizes ownership of the data directory (`/home/monero/.bitmonero`), then drops all privileges and runs the daemon as an unprivileged user via [su-exec](https://github.com/ncopa/su-exec). By default the daemon runs as UID/GID 1000 (the built-in `monero` user).

To run as a different UID/GID — for example when the data directory lives on an NFS mount or a Synology NAS owned by another host user — set the `PUID` and `PGID` environment variables:

- In `docker run` commands: `-e PUID=1001 -e PGID=1001`
- In `docker-compose.yml` files:

```yaml
environment:
  - PUID=${FIXUID:-1000}
  - PGID=${FIXGID:-1000}
```

The entrypoint re-owns the data directory to match before starting the daemon, so existing volumes are migrated automatically on first start. Unlike the previous fixuid-based setup, the image contains no setuid binaries and is compatible with `security-opt: ["no-new-privileges:true"]`.

## Allocator

Alpine uses musl's allocator, which serves every allocation above 128 KiB via its own `mmap`/`munmap` pair and serializes concurrent threads on a single arena. Because `monerod` allocates multi-megabyte buffers while serving wallet syncs (`/getblocks.bin`), the image builds a C-only `jemalloc` from source (no `libstdc++`/`libgcc_s`) and preloads it for `monerod` in the entrypoint.

- **Opt out:** pass `-e LD_PRELOAD=""` to fall back to musl's allocator.
- **Tune:** pass `MALLOC_CONF` (for example `-e MALLOC_CONF="narenas:4,dirty_decay_ms:2000,muzzy_decay_ms:0"` on memory-constrained hosts, or `-e MALLOC_CONF="thp:always"` if you want huge-page extents on a host with `madvise` THP).

## Image size

The published download is ~10 MB (arm64) / ~10.6 MB (amd64), about half of what
this image used to weigh. Four changes account for that:

- **No curl.** The healthcheck runs on the image's own busybox (`nc` + `md5sum`),
  which removes curl and its TLS/HTTP/Brotli/zstd/idn dependency chain (~2.4 MB
  compressed). The check still performs a real digest authentication against the
  RPC endpoint when `--rpc-login` is used, follows `--rpc-restricted-bind-ip` /
  `--rpc-bind-ip` (wildcards map to the matching loopback address), takes the
  address and port from the *same* endpoint, and handles IPv6.
- **A smaller daemon.** LTO plus `-ffunction-sections`, `--gc-sections`,
  `--exclude-libs,ALL`, RELR relocations and `--as-needed` shrink the binary, and
  libzmq is built from source and linked in statically. That removes `libzmq.so`,
  `libstdc++.so` and `libgcc_s.so` from the image. OpenSSL, libsodium and
  readline/ncurses stay shared on purpose: they are the dependencies that apk and
  Trivy's CVE scan should keep covering.
- **A C-only jemalloc.** `libjemalloc.so.2` is built from source with
  `--disable-cxx` (~250 KB compressed) so the runtime image keeps zero
  `libstdc++`/`libgcc_s` dependencies.
- **A flattened filesystem.** Docker layers cannot replace files from lower
  layers, so installing on a pinned base image and then running `apk upgrade`
  ships both the old and the new copy of every upgraded package (libcrypto alone
  was duplicated, ~2.2 MB compressed). The runtime filesystem is therefore built
  in a `rootfs` stage and copied into a `scratch` stage as a single layer, while
  the daemon binary keeps its own layer so a Monero version bump only
  re-downloads that layer.

Nothing else changes at runtime: `monerod` is a normal binary in the image, PID 1
handling and signals are untouched, and `--read-only` deployments work as before.

## Keeping the image small (maintainer notes)

A few deliberate choices keep the download at ~10 MB; each is worth megabytes if
it is undone:

- No `curl` in the image; extend `healthcheck.sh` (busybox) instead of adding it
  back.
- `libzmq` is linked in statically (built from source in the build stage, tracked
  by Renovate). Keep OpenSSL, libsodium and readline/ncurses shared so apk/Trivy
  keeps tracking them.
- The runtime filesystem is flattened (`FROM scratch` + one `COPY --from=rootfs`);
  don't reintroduce package layers on top of the base image.
- The CI smoke test enforces a 13 MB ceiling and fails if `libzmq`,
  `libstdc++` or `libgcc` reappear as shared libraries. That is also why
  jemalloc is built from source in the build stage instead of using Alpine's
  package (which pulls in `libstdc++`, `libgcc_s` and `jeprof`).

## Copyrights

Code from this repository is released under MIT license. [Monero License](https://github.com/monero-project/monero/blob/master/LICENSE), [@leonardochaia License](https://github.com/leonardochaia/docker-monerod/blob/master/LICENSE)

## Credits

The base for the Dockerfile was pulled from:

https://github.com/leonardochaia/docker-monerod

The migration to Alpine from a Ubuntu 20.04 base image was based largely on previous commits from:

https://github.com/cornfeedhobo/docker-monero
