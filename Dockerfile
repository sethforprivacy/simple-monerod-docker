# renovate: datasource=github-releases depName=monero-project/monero versioning=loose
ARG MONERO_BRANCH=v0.18.5.5
ARG MONERO_COMMIT_HASH=618450bc6b3c9fc87f82156c9b6153f6af00b814

# Select Alpine 3 for the build image base
FROM alpine:3.25.0@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc AS build
LABEL author="seth@sethforprivacy.com" \
      maintainer="seth@sethforprivacy.com"

# Upgrade base image
RUN set -ex && apk --update --no-cache upgrade

# Install all dependencies for a static build
RUN set -ex && apk add --update --no-cache \
    boost-atomic \
    boost-chrono \
    boost-date_time \
    boost-dev \
    boost-filesystem \
    boost-program_options \
    boost-random \
    boost-regex \
    boost-serialization \
    boost-static \
    boost-system \
    boost-thread \
    bison \
    ccache \
    ca-certificates \
    cmake \
    eudev-dev \
    file \
    flex \
    g++ \
    git \
    gnupg \
    libsodium-dev \
    libusb-dev \
    linux-headers \
    make \
    miniupnpc-dev \
    ncurses-dev \
    openssl-dev \
    pcsc-lite-dev \
    pkgconf \
    protobuf-dev \
    rapidjson-dev \
    readline-dev

# Set necessary args and environment variables for building Monero
ARG MONERO_BRANCH
ARG MONERO_COMMIT_HASH
ARG NPROC
ARG TARGETARCH
ENV CFLAGS='-fPIC'
ENV CXXFLAGS='-fPIC'
ENV CCACHE_DIR=/ccache
# Build expat, a dependency for libunbound
# renovate: datasource=github-release-attachments depName=libexpat/libexpat versioning=semver-coerced
ARG EXPAT_VERSION=R_2_6_4
ARG EXPAT_CHECKSUM=8dc480b796163d4436e6f1352e71800a774f73dbae213f1860b60607d2a83ada
RUN set -ex && EXPAT_SEMVER="$(echo ${EXPAT_VERSION} | sed 's/R_//;s/_/./g')" && \
    wget "https://github.com/libexpat/libexpat/releases/download/${EXPAT_VERSION}/expat-${EXPAT_SEMVER}.tar.bz2" && \
    echo "${EXPAT_CHECKSUM}  expat-${EXPAT_SEMVER}.tar.bz2" | sha256sum -c && \
    tar -xf expat-${EXPAT_SEMVER}.tar.bz2 && \
    rm expat-${EXPAT_SEMVER}.tar.bz2 && \
    cd expat-${EXPAT_SEMVER} && \
    ./configure --enable-static --disable-shared --prefix=/usr \
        CFLAGS="-O2 -ffunction-sections -fdata-sections" && \
    make -j${NPROC:-$(nproc)} && \
    make -j${NPROC:-$(nproc)} install

# Build libunbound for static builds
WORKDIR /tmp
# renovate: datasource=github-release-attachments depName=NLnetLabs/unbound versioning=semver-coerced
ARG LIBUNBOUND_VERSION=release-1.22.0
ARG LIBUNBOUND_CHECKSUM=4e32a36d57cda666b1c8ee02185ba73462330452162d1b9c31a5b91a853ba946
RUN set -ex && wget "https://github.com/NLnetLabs/unbound/archive/refs/tags/${LIBUNBOUND_VERSION}.tar.gz"  && \
    echo "${LIBUNBOUND_CHECKSUM}" "${LIBUNBOUND_VERSION}.tar.gz" | sha256sum -c && \
    tar -xzf ${LIBUNBOUND_VERSION}.tar.gz && \
    rm ${LIBUNBOUND_VERSION}.tar.gz && \
    cd unbound-${LIBUNBOUND_VERSION} && \
    ./configure --disable-shared --enable-static --without-pyunbound --with-libexpat=/usr --with-ssl=/usr --with-libevent=no --without-pythonmodule --disable-flto --with-pthreads --with-libunbound-only --with-pic \
        CFLAGS="-O2 -ffunction-sections -fdata-sections" && \
    make -j${NPROC:-$(nproc)} && \
    make -j${NPROC:-$(nproc)} install

# Build libzmq statically. libzmq is monerod's only C++ runtime dependency, so
# linking it in removes libzmq.so, libstdc++.so and libgcc_s.so from the final
# image (~1.2 MB compressed). CURVE support is disabled because monerod only
# publishes ZMQ messages and never negotiates CURVE.
# renovate: datasource=github-releases depName=zeromq/libzmq versioning=semver
# (libzmq releases publish no per-asset digests, so a bump PR only carries the
# new version; update ZEROMQ_CHECKSUM from the downloaded tarball by hand)
ARG ZEROMQ_VERSION=v4.3.5
ARG ZEROMQ_CHECKSUM=6653ef5910f17954861fe72332e68b03ca6e4d9c7160eb3a8de5a5a913bfab43
RUN set -ex && ZEROMQ_SEMVER="${ZEROMQ_VERSION#v}" && \
    wget -q "https://github.com/zeromq/libzmq/releases/download/${ZEROMQ_VERSION}/zeromq-${ZEROMQ_SEMVER}.tar.gz" && \
    echo "${ZEROMQ_CHECKSUM}  zeromq-${ZEROMQ_SEMVER}.tar.gz" | sha256sum -c && \
    tar -xzf "zeromq-${ZEROMQ_SEMVER}.tar.gz" && \
    rm "zeromq-${ZEROMQ_SEMVER}.tar.gz" && \
    cd "zeromq-${ZEROMQ_SEMVER}" && \
    ./configure --disable-shared --enable-static --disable-curve --disable-curve-keygen \
        --disable-Werror --enable-libunwind=no --without-docs \
        CFLAGS="-O2 -ffunction-sections -fdata-sections" \
        CXXFLAGS="-O2 -ffunction-sections -fdata-sections" && \
    make -j${NPROC:-$(nproc)} && \
    make -j${NPROC:-$(nproc)} install

# Backport of monero-project/monero#11399 + #11328 (RPC write timeouts), the
# closed release-v0.18 versions of #11398 + #11329 on master. v0.18 cuts off
# any RPC reply that is not fully sent within 10 s of accepting a connection,
# truncating get_blocks.bin for slow wallets. Branch-only; never merge to main.
COPY patches/rpc-timeouts-11399-11328.patch /patches/rpc-timeouts.patch

# Switch to Monero source directory
WORKDIR /monero

# Git pull Monero source at specified tag/branch and compile statically-linked monerod binary.
# Size flags: LTO plus -ffunction-sections/-fdata-sections let --gc-sections drop
# unreferenced code; --exclude-libs,ALL keeps symbols from statically linked
# libraries (boost, unbound, zmq, ...) out of the dynamic symbol table;
# -z,pack-relative-relocs packs PIE relocations into RELR; --as-needed keeps
# unused libraries out of DT_NEEDED; --build-id=none drops the note section.
RUN --mount=type=cache,target=/ccache set -ex && git clone --recursive --branch ${MONERO_BRANCH} \
    --depth 1 --shallow-submodules \
    https://github.com/monero-project/monero . \
    && test `git rev-parse HEAD` = ${MONERO_COMMIT_HASH} || exit 1 \
    && git apply --verbose /patches/rpc-timeouts.patch \
    && case ${TARGETARCH:-amd64} in \
        "arm64") CMAKE_ARCH="armv8-a"; CMAKE_BUILD_TAG="linux-armv8" ;; \
        "amd64") CMAKE_ARCH="x86-64"; CMAKE_BUILD_TAG="linux-x64" ;; \
        *) echo "Dockerfile does not support this platform"; exit 1 ;; \
    esac \
    && mkdir -p build/release && cd build/release \
    && cmake -D ARCH=${CMAKE_ARCH} -D STATIC=ON -D BUILD_64=ON -D CMAKE_BUILD_TYPE=Release -D BUILD_TAG=${CMAKE_BUILD_TAG} -D STACK_TRACE=OFF -D CMAKE_C_COMPILER_LAUNCHER=ccache -D CMAKE_CXX_COMPILER_LAUNCHER=ccache \
        -D USE_LTO=ON \
        -D CMAKE_C_FLAGS="-ffunction-sections -fdata-sections" \
        -D CMAKE_CXX_FLAGS="-ffunction-sections -fdata-sections" \
        -D CMAKE_EXE_LINKER_FLAGS="-flto=${NPROC:-$(nproc)} -Wl,--as-needed -Wl,--gc-sections -Wl,--build-id=none -Wl,--exclude-libs,ALL -Wl,-z,pack-relative-relocs" \
        ../.. \
    && cd /monero && nice -n 19 ionice -c2 -n7 make -j${NPROC:-$(nproc)} -C build/release daemon \
    && ccache -s

# Strip debug symbols from the shipped binary (STACK_TRACE=OFF, so none needed)
RUN set -ex && strip --strip-unneeded /monero/build/release/bin/monerod

# Build a C-only jemalloc for the daemon. Alpine's jemalloc package links
# libstdc++ and libgcc_s, which the runtime image deliberately does not ship
# (monerod links them in statically), and it drags in jeprof/perl. A C-only
# build is ~250 KB compressed and needs nothing but musl. monerod's
# block-serving path allocates multi-MB buffers per request, and musl's
# allocator turns every allocation above 128 KiB into an mmap/munmap pair from
# a single arena. Built after monerod so allocator updates never invalidate the
# daemon compile cache.
# renovate: datasource=github-release-attachments depName=jemalloc/jemalloc versioning=semver
ARG JEMALLOC_VERSION=5.3.0
ARG JEMALLOC_CHECKSUM=2db82d1e7119df3e71b7640219b6dfe84789bc0537983c3b7ac4f7189aecfeaa
RUN set -ex && cd /tmp \
    && wget -q "https://github.com/jemalloc/jemalloc/releases/download/${JEMALLOC_VERSION}/jemalloc-${JEMALLOC_VERSION}.tar.bz2" \
    && echo "${JEMALLOC_CHECKSUM}  jemalloc-${JEMALLOC_VERSION}.tar.bz2" | sha256sum -c \
    && tar -xf "jemalloc-${JEMALLOC_VERSION}.tar.bz2" \
    && rm "jemalloc-${JEMALLOC_VERSION}.tar.bz2" \
    && cd "jemalloc-${JEMALLOC_VERSION}" \
    && case ${TARGETARCH:-amd64} in \
        "arm64") JEMALLOC_LG_PAGE=16 ;; \
        *) JEMALLOC_LG_PAGE=12 ;; \
    esac \
    && ./configure --prefix=/usr --disable-cxx --disable-static --enable-shared \
        --disable-prof --disable-doc --with-lg-page=${JEMALLOC_LG_PAGE} \
        CFLAGS="-O2 -ffunction-sections -fdata-sections" \
    && make -j${NPROC:-$(nproc)} \
    && make -j${NPROC:-$(nproc)} install_lib_shared \
    && strip --strip-unneeded /usr/lib/libjemalloc.so.2

# git pull and validate ban list
# gpg --verify accepts a signature from any imported key, so each signature is
# also matched to its signer's pinned primary key fingerprint; a swapped key
# file (e.g. rucknium.me served over an intercepted connection) cannot vouch
# for the list
ARG BOOG900_FINGERPRINT=37AA6F0F4776A897EEA44E5CAD8B0A2CF7599219
ARG RUCKNIUM_FINGERPRINT=5D5E08A2389DF225ABD0781B291E0C229D631697
ARG JEFFRO256_FINGERPRINT=2EAAC930E6B90CB019C01E806F79797A6E392442
RUN set -ex && git clone https://github.com/Boog900/monero-ban-list \
    && cd monero-ban-list \
    && wget https://raw.githubusercontent.com/Cuprate/cuprate/7b8756fa80e386fb04173d8220c15c86bf9f9888/misc/gpg_keys/boog900.asc \
    && wget -O rucknium.asc https://rucknium.me/pgp.txt \
    || wget -O rucknium.asc https://gist.githubusercontent.com/Rucknium/262526e37732241bb0e676c670b8c60d/raw \
    && wget https://raw.githubusercontent.com/monero-project/monero/004ead1a14d60ff757880c5b16b894b526427829/utils/gpg_keys/jeffro256.asc \
    && gpg --import boog900.asc \
    && gpg --import rucknium.asc \
    && gpg --import jeffro256.asc \
    && gpg --status-file boog900.status --verify ./sigs/boog900.sig ban_list.txt 2>/dev/null \
    && grep -E "^\[GNUPG:\] VALIDSIG .* ${BOOG900_FINGERPRINT}\$" boog900.status \
    && gpg --status-file rucknium.status --verify ./sigs/Rucknium.sig ban_list.txt 2>/dev/null \
    && grep -E "^\[GNUPG:\] VALIDSIG .* ${RUCKNIUM_FINGERPRINT}\$" rucknium.status \
    && gpg --status-file jeffro256.status --verify ./sigs/jeffro256.sig ban_list.txt 2>/dev/null \
    && grep -E "^\[GNUPG:\] VALIDSIG .* ${JEFFRO256_FINGERPRINT}\$" jeffro256.status

# Begin final image build
# The runtime filesystem is assembled in its own stage and then flattened into a
# single layer. Docker layers cannot replace files from lower layers, so
# installing packages on top of a pinned base image and then upgrading them
# ships both the old and the new copy of every upgraded file (libcrypto and
# busybox alone duplicate ~3.5 MB compressed). Flattening drops the stale
# copies. The daemon binary keeps its own layer so a Monero version bump only
# re-downloads that layer.
# Select Alpine 3 for the base image
FROM alpine:3.25.0@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc AS rootfs

# Upgrade base image
RUN set -ex && apk --update --no-cache upgrade

# Install the runtime dependencies. The healthcheck uses the image's own
# busybox (nc + md5sum) instead of curl, which would drag in ~2.4 MB
# (compressed) of TLS/HTTP/Brotli/zstd/idn dependencies. Everything else is what
# the daemon and the entrypoint need.
RUN set -ex && apk add --update --no-cache \
    ca-certificates \
    libsodium \
    ncurses-libs \
    numactl-tools \
    readline \
    su-exec \
    tzdata

# Add user and setup directories for monerod
ARG MONERO_UID=1000
ARG MONERO_GID=1000
RUN set -ex && addgroup -g ${MONERO_GID} monero \
    && adduser -D -u ${MONERO_UID} -G monero -s /bin/ash monero \
    && mkdir -p /home/monero/.bitmonero \
    && chown -R ${MONERO_UID}:${MONERO_GID} /home/monero/.bitmonero

# Allocator for the daemon; see the build stage for why it is built from source.
COPY --from=build /usr/lib/libjemalloc.so.2 /usr/lib/libjemalloc.so.2

FROM scratch

# Same ids as the monero user created in the rootfs stage / entrypoint's PUID
# default. Declared here because the scratch stage needs them for --chown.
ARG MONERO_UID=1000
ARG MONERO_GID=1000

# Matches the PATH the Alpine base image sets; monerod is resolved by name.
ENV PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# Pin HOME so the daemon's default data dir remains /home/monero/.bitmonero;
# the entrypoint drops privileges to this user (or PUID/PGID) via su-exec.
ENV HOME="/home/monero"

# The flattened distribution filesystem (base image + upgraded packages).
COPY --from=rootfs / /

# Copy and enable entrypoint script
# PID 1 stays root by design: the entrypoint must be able to re-own the
# (possibly host-mounted) data directory for the requested PUID/PGID before
# dropping privileges to the daemon via su-exec. A USER directive would break
# that override without shipping a setuid helper (fixuid was deliberately
# removed), so root-as-PID-1 is retained and documented in the README instead.
COPY --chmod=0755 entrypoint.sh /entrypoint.sh
ENTRYPOINT [ "/entrypoint.sh" ]

# Copy healthcheck script
COPY --chmod=0755 healthcheck.sh /healthcheck.sh

# Switch to home directory and install newly built monerod binary.
# Numeric ownership is used because the scratch stage has no passwd database to
# resolve the user name from.
WORKDIR /home/monero
COPY --chown=${MONERO_UID}:${MONERO_GID} --from=build /monero/monero-ban-list/ban_list.txt ./ban_list.txt
COPY --chown=${MONERO_UID}:${MONERO_GID} --from=build /monero/build/release/bin/monerod /usr/local/bin/monerod

# Expose p2p port
EXPOSE 18080

# Expose restricted RPC port
EXPOSE 18089

# Add HEALTHCHECK against get_height endpoint, honoring --rpc-login credentials if set
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s CMD /healthcheck.sh || exit 1

# Start monerod with sane defaults that are overridden by user input (if applicable)
CMD ["--rpc-restricted-bind-ip=0.0.0.0", "--rpc-restricted-bind-port=18089", "--no-igd", "--no-zmq", "--enable-dns-blocklist", "--ban-list=/home/monero/ban_list.txt"]
