#!/bin/sh
set -e

# Default to the built-in monero user's UID/GID; override for
# bind-mount/NAS setups where the data directory is owned elsewhere.
PUID="${PUID:-1000}"
PGID="${PGID:-1000}"

# Require --non-interactive so monerod stays attached as PID 1 and logs to stdout
set -- "monerod" "--non-interactive" "$@"

# musl turns every allocation above 128 KiB into its own mmap/munmap pair and
# keeps a single arena; monerod builds multi-megabyte response buffers per
# wallet request, making that a large share of serving CPU. Preload the image's
# C-only jemalloc for monerod only, and let operators opt out by setting
# LD_PRELOAD (including to an empty value) or tune via MALLOC_CONF.
if [ -e /usr/lib/libjemalloc.so.2 ] && [ -z "${LD_PRELOAD+x}" ]; then
    set -- env LD_PRELOAD=/usr/lib/libjemalloc.so.2 "$@"
fi

# Configure NUMA interleaving only when the kernel actually supports it:
# numactl exits nonzero on non-NUMA systems, which would kill the container.
if command -v numactl >/dev/null 2>&1 && numactl --show >/dev/null 2>&1; then
    set -- numactl --interleave=all "$@"
fi

# When started as root (the image default), normalize data-dir ownership for
# the requested UID/GID, then drop all privileges for the daemon itself.
if [ "$(id -u)" = "0" ]; then
    DATA_DIR="/home/monero/.bitmonero"
    CUR_UID="$(stat -c %u "$DATA_DIR" 2>/dev/null || echo "")"
    CUR_GID="$(stat -c %g "$DATA_DIR" 2>/dev/null || echo "")"
    if [ "${CUR_UID}" != "${PUID}" ] || [ "${CUR_GID}" != "${PGID}" ]; then
        chown -R "${PUID}:${PGID}" "$DATA_DIR"
    fi
    # su-exec derives HOME from the target UID's /etc/passwd entry and falls
    # back to "/" when there is none (e.g. PUID=1001 on a NAS), which would
    # move the daemon's default data dir to /.bitmonero and abort startup.
    # Re-assert the image's HOME after the privilege drop.
    set -- su-exec "${PUID}:${PGID}" env HOME="${HOME:-/home/monero}" "$@"
fi

exec "$@"
