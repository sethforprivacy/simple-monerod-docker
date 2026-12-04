#!/bin/sh
# Healthcheck for monerod that supports --rpc-login.
# The RPC endpoint and credentials are read from the running daemon's command
# line (PID 1), so the check automatically follows the container's
# configuration without any compose-file overrides.
#
# Implemented with the image's own busybox (nc + md5sum) instead of curl, which
# saves shipping curl plus its ~2.4 MB (compressed) dependency chain. The digest
# exchange runs over a single connection because monerod's RPC server keeps its
# nonce/counter per connection (RFC 2069 allows one authenticated request per
# nonce).
set -eu

TIMEOUT="${HEALTHCHECK_TIMEOUT:-5}"
CR="$(printf '\r')"

md5() { printf '%s' "$1" | md5sum | cut -d' ' -f1; }

# Send "GET <path>" on the RPC socket (stdout), optionally with an extra header.
send_get() { # $1 = path, $2 = optional header line
    if [ -n "${2:-}" ]; then
        printf 'GET %s HTTP/1.1\r\nHost: %s\r\n%s\r\n\r\n' "$1" "${RPC_HOST}" "$2"
    else
        printf 'GET %s HTTP/1.1\r\nHost: %s\r\n\r\n' "$1" "${RPC_HOST}"
    fi
}

# Read one HTTP response from the RPC socket (stdin). Sets STATUS and HEADERS
# (raw header block) and consumes the body.
read_response() {
    STATUS=""
    HEADERS=""
    LENGTH=0
    line=""
    while IFS= read -r line || [ -n "${line}" ]; do
        line="${line%"${CR}"}"
        [ -n "${line}" ] || break
        case "${line}" in
            HTTP/*)
                code="${line#HTTP/}"
                code="${code#* }"
                STATUS="${code%% *}"
                ;;
            [Cc]ontent-[Ll]ength:*)
                LENGTH="$(printf '%s' "${line#*:}" | tr -d ' \t'"${CR}")"
                ;;
        esac
        HEADERS="${HEADERS}${line}
"
    done
    # Drain the body so the next response starts at a message boundary.
    case "${LENGTH}" in
        '' | *[!0-9]*) : ;;
        *) dd bs=1 count="${LENGTH}" >/dev/null 2>&1 || true ;;
    esac
}

# First value of a quoted parameter in a WWW-Authenticate header.
challenge_value() { # $1 = parameter name
    printf '%s' "${HEADERS}" \
        | sed -n "s/.*[Aa]uthenticate:.*[ ,]$1=\"\([^\"]*\)\".*/\1/p" \
        | head -n 1
}

# Authenticate with RFC 2069 digest and require a 200. Runs as the `nc -e`
# dialog: $1 = --digest, $2 = user, $3 = password, $4 = path, $5 = Host header.
if [ "${1:-}" = "--digest" ]; then
    user="$2"
    pass="$3"
    path="$4"
    RPC_HOST="$5"

    send_get "${path}"
    read_response
    if [ "${STATUS}" = "200" ]; then exit 0; fi
    if [ "${STATUS}" != "401" ]; then
        echo "healthcheck: unexpected HTTP status '${STATUS}'" >&2
        exit 1
    fi

    nonce="$(challenge_value nonce)"
    realm="$(challenge_value realm)"
    [ -n "${nonce}" ] || { echo "healthcheck: no digest nonce in RPC challenge" >&2; exit 1; }
    [ -n "${realm}" ] || realm="monero-rpc"

    ha1="$(md5 "${user}:${realm}:${pass}")"
    ha2="$(md5 "GET:${path}")"
    response="$(md5 "${ha1}:${nonce}:${ha2}")"

    send_get "${path}" "Authorization: Digest username=\"${user}\", realm=\"${realm}\", nonce=\"${nonce}\", uri=\"${path}\", response=\"${response}\", algorithm=MD5"
    read_response
    if [ "${STATUS}" != "200" ]; then
        echo "healthcheck: authenticated RPC request returned '${STATUS}'" >&2
        exit 1
    fi
    exit 0
fi

# Print the value of a daemon argument, handling both "--flag=value" and
# "--flag value" forms. Prints nothing if the flag is absent.
get_arg() {
    tr '\0' '\n' < /proc/1/cmdline | awk -v flag="$1" '
        prev == flag { print; exit }
        index($0, flag "=") == 1 { print substr($0, length(flag) + 2); exit }
        { prev = $0 }
    '
}

RPC_PATH="/get_height"
RPC_LOGIN="$(get_arg --rpc-login)"

# monerod serves two endpoints: the restricted RPC (only when a port is
# configured) and the full RPC. Pick one endpoint as a pair - address and port
# have to belong to the same server, otherwise the probe hits the wrong socket.
# Prefer the restricted endpoint, which is what users publish.
RESTRICTED_PORT="$(get_arg --rpc-restricted-bind-port)"
case "${RESTRICTED_PORT}" in
    '' | 0)
        RPC_PORT="$(get_arg --rpc-bind-port)"
        RPC_PORT="${RPC_PORT:-18081}"
        RPC_IP="$(get_arg --rpc-bind-ip)"
        ;;
    *)
        RPC_PORT="${RESTRICTED_PORT}"
        RPC_IP="$(get_arg --rpc-restricted-bind-ip)"
        ;;
esac

# Follow the configured bind address: a wildcard maps to the matching loopback,
# anything else (a specific interface address, ::1, ...) is used as given.
RPC_IP="${RPC_IP:-127.0.0.1}"
case "${RPC_IP}" in
    0.0.0.0 | \*) RPC_IP="127.0.0.1" ;;
    :: | ::0) RPC_IP="::1" ;;
esac
case "${RPC_IP}" in
    *:*) RPC_HOST="[${RPC_IP}]" ;;
    *) RPC_HOST="${RPC_IP}" ;;
esac

if [ -n "${RPC_LOGIN}" ]; then
    # Credentials are on the command line, so require a real authenticated 200:
    # an unauthenticated 401 only proves the HTTP layer is up, not that the RPC
    # dispatch behind it works.
    exec nc -w "${TIMEOUT}" "${RPC_IP}" "${RPC_PORT}" -e /healthcheck.sh \
        --digest "${RPC_LOGIN%%:*}" "${RPC_LOGIN#*:}" "${RPC_PATH}" "${RPC_HOST}"
fi

# Credentials may still be set via --config-file, which cannot be read here;
# a 401 response proves the RPC server is alive regardless.
status="$(send_get "${RPC_PATH}" | nc -w "${TIMEOUT}" "${RPC_IP}" "${RPC_PORT}" \
    | head -n 1 | awk '{ print $2 }')"
case "${status}" in
    200 | 401) exit 0 ;;
esac
exit 1
