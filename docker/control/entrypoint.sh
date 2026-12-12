#!/bin/bash
# =============================================================================
# entrypoint.sh — control sidecar supervisor for plexkubedev.
#
# Provides an SSH-able Debian container next to Plex:
#   1. Seeds /root/.ssh/authorized_keys from the configured Launchpad and
#      GitHub accounts (plus AUTHORIZED_KEYS_EXTRA)
#   2. Writes an rclone config covering the Mega S4 media bucket (s3 backend,
#      plus an alias remote) and the teldrive API (native teldrive backend)
#   3. Starts sshd (root login via pubkey only) and tailscaled
#   4. Runs `tailscale up --ssh` so operators can connect with
#      `tailscale ssh root@<hostname>` over the tailnet
#   5. Supervises sshd + tailscaled and retries tailscale up until connected
#
# Deliberately NOT `set -e`: every step is retried by the supervise loop and
# transient failures (registry, Tailscale API, key URLs) must not kill the
# container. Only config-level problems log loudly and are retried.
# =============================================================================

set -u

SUPERVISOR_INTERVAL="${SUPERVISOR_INTERVAL:-30}"

# Tailscale
TS_HOSTNAME="${TS_HOSTNAME:-plex-control}"
TS_AUTHKEY="${TS_AUTHKEY:-}"
TS_OAUTH_CLIENT_ID="${TS_OAUTH_CLIENT_ID:-}"
TS_OAUTH_CLIENT_SECRET="${TS_OAUTH_CLIENT_SECRET:-}"
TS_EXTRA_ARGS="${TS_EXTRA_ARGS:-}"

# authorized_keys sources
LAUNCHPAD_SSHKEYS_URL="${LAUNCHPAD_SSHKEYS_URL:-https://launchpad.net/~sharmasecureusa/+sshkeys}"
GITHUB_SSHKEYS_URL="${GITHUB_SSHKEYS_URL:-https://github.com/adminsharmasecureservicescausa.keys}"
AUTHORIZED_KEYS_EXTRA="${AUTHORIZED_KEYS_EXTRA:-}"

# rclone / remote configuration (S4_* arrive via envFrom Secret)
RCLONE_REMOTE_NAME="${RCLONE_REMOTE_NAME:-s4}"
S4_REMOTE_PATH="${S4_REMOTE_PATH:-}"
S4_ENDPOINT_URL="${S4_ENDPOINT_URL:-}"
S4_ACCESS_KEY="${S4_ACCESS_KEY:-}"
S4_SECRET_KEY="${S4_SECRET_KEY:-}"
S4_MEDIA_BUCKET="${S4_MEDIA_BUCKET:-}"
TELEDRIVE_API_HOST="${TELEDRIVE_API_HOST:-}"
TELEDRIVE_API_KEY="${TELEDRIVE_API_KEY:-}"

SSHD_PID=""
TSD_PID=""
TS_ANNOUNCED=0
MINT_FROM_CACHE=0

log()  { echo "[control] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }
warn() { log "WARN: $*" >&2; }
fatal() { log "FATAL: $*" >&2; exit 1; }

# -----------------------------------------------------------------------------
# /dev/net/tun: the container runs privileged, but the k3s host may not have
# the node itself, so create it if the bind-in did not provide it.
# -----------------------------------------------------------------------------
ensure_tun_device() {
    if [ -e /dev/net/tun ]; then
        return 0
    fi
    mkdir -p /dev/net
    if mknod /dev/net/tun c 10 200 2>/dev/null; then
        chmod 0666 /dev/net/tun
        log "created /dev/net/tun"
        return 0
    fi
    warn "cannot create /dev/net/tun (container not privileged?)"
    return 1
}

# -----------------------------------------------------------------------------
# authorized_keys from Launchpad + GitHub + extra. Launchpad serves an HTML
# page; strip tags and keep only key-shaped lines. GitHub serves plaintext.
# Warn (not fail) when nothing usable comes back; the supervise loop retries.
# -----------------------------------------------------------------------------
fetch_authorized_keys() {
    local tmp="/root/.ssh/authorized_keys.tmp"
    local found=0 line body
    : > "$tmp"
    for url in "$LAUNCHPAD_SSHKEYS_URL" "$GITHUB_SSHKEYS_URL"; do
        [ -n "$url" ] || continue
        log "Fetching SSH keys from ${url}"
        if ! body="$(curl -fsSL --max-time 20 "$url" 2>/dev/null)"; then
            warn "failed to fetch keys from ${url}"
            continue
        fi
        while IFS= read -r line; do
            line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
            [ -n "$line" ] || continue
            printf '%s\n' "$line" >> "$tmp"
            found=1
        done < <(printf '%s\n' "$body" \
            | sed -e 's/<[^>]*>/\n/g' \
            | grep -E '^(no-pty[[:space:]]+)?(ssh-(rsa|dss|ed25519)|ecdsa-sha2-nistp[0-9]+) [A-Za-z0-9+/=]+' \
            || true)
    done
    if [ -n "$AUTHORIZED_KEYS_EXTRA" ]; then
        printf '%s\n' "$AUTHORIZED_KEYS_EXTRA" >> "$tmp"
        found=1
    fi
    if [ "$found" -eq 0 ]; then
        warn "no SSH keys collected; authorized_keys left empty (will retry)"
        rm -f "$tmp"
        return 1
    fi
    awk '!seen[$0]++' "$tmp" > "${tmp}.dedup"
    mv "${tmp}.dedup" /root/.ssh/authorized_keys
    chmod 0600 /root/.ssh/authorized_keys
    chmod 0700 /root/.ssh
    log "authorized_keys installed ($(grep -c '^' /root/.ssh/authorized_keys) keys)"
    return 0
}

# -----------------------------------------------------------------------------
# sshd: pubkey-only root login. Debian includes sshd_config.d/*.conf at the
# top of sshd_config, so first-match wins for these directives.
# -----------------------------------------------------------------------------
write_sshd_hardening() {
    mkdir -p /etc/ssh/sshd_config.d /run/sshd
    cat > /etc/ssh/sshd_config.d/99-hardening.conf <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
X11Forwarding no
EOF
    chmod 0644 /etc/ssh/sshd_config.d/99-hardening.conf
}

start_sshd() {
    ssh-keygen -A
    /usr/sbin/sshd -e -D &
    SSHD_PID=$!
    log "sshd started (pid ${SSHD_PID})"
}

# -----------------------------------------------------------------------------
# rclone config: S4 (s3 backend) + alias + optional teldrive, plus a cheat
# sheet at /root/HELP.txt for the interactive operator.
# -----------------------------------------------------------------------------
write_rclone_conf() {
    local conf="/root/.config/rclone/rclone.conf"
    local alias_name="${RCLONE_REMOTE_NAME}media"
    local s4_target="${RCLONE_REMOTE_NAME}:${S4_MEDIA_BUCKET}"
    if [ -n "$S4_REMOTE_PATH" ]; then
        s4_target="${RCLONE_REMOTE_NAME}:${S4_MEDIA_BUCKET}/${S4_REMOTE_PATH}"
    fi

    {
        if [ -n "$S4_ENDPOINT_URL" ] && [ -n "$S4_ACCESS_KEY" ]; then
            echo "[${RCLONE_REMOTE_NAME}]"
            echo "type = s3"
            echo "provider = Other"
            echo "endpoint = ${S4_ENDPOINT_URL}"
            echo "access_key_id = ${S4_ACCESS_KEY}"
            echo "secret_access_key = ${S4_SECRET_KEY}"
            echo ""
            echo "[${alias_name}]"
            echo "type = alias"
            echo "remote = ${s4_target}"
            echo ""
        else
            warn "S4 credentials missing; ${RCLONE_REMOTE_NAME} section not written"
        fi
        if [ -n "$TELEDRIVE_API_HOST" ]; then
            echo "[teldrive]"
            echo "type = teldrive"
            echo "api_host = ${TELEDRIVE_API_HOST}"
            if [ -n "$TELEDRIVE_API_KEY" ]; then
                echo "api_key = ${TELEDRIVE_API_KEY}"
            fi
            echo ""
        fi
    } > "$conf"
    chmod 0600 "$conf"
    log "rclone config written to ${conf} ($(rclone listremotes 2>/dev/null | tr '\n' ' '))"
}

write_help() {
    local alias_name="${RCLONE_REMOTE_NAME}media"
    cat > /root/HELP.txt <<EOF
Control sidecar for plexkubedev
===============================

This container runs inside the Plex pod. Use it to move files manually
between the teldrive remote (Telegram-backed cloud drive) and the Mega S4
media bucket. The Plex media layer is mounted at /media (the merged
MergerFS view the Plex server itself sees).

Remotes (see /root/.config/rclone/rclone.conf):
  ${RCLONE_REMOTE_NAME}      Mega S4 object storage (s3 backend)
  ${alias_name}   alias -> ${RCLONE_REMOTE_NAME}:${S4_MEDIA_BUCKET}${S4_REMOTE_PATH:+/${S4_REMOTE_PATH}} (the media bucket)
  teldrive   teldrive API (present when the teldrive sidecar is enabled)

Useful commands:
  rclone listremotes
  rclone lsd ${alias_name}:
  rclone ls ${alias_name}: --max-depth 1
  rclone lsd teldrive:
  # copy a whole folder from teldrive into the S4 media bucket
  rclone copy teldrive:Movies ${alias_name}:Movies --progress
  # move (copy + delete after verification) from S4 into teldrive
  rclone move ${alias_name}:Archive teldrive:Archive --progress
  # inspect the merged Plex media layer
  ls -la /media

Tailscale:
  this container registers as '${TS_HOSTNAME}' with Tailscale SSH enabled.
  From any tailnet device:   tailscale ssh root@${TS_HOSTNAME}
  (reaching it from outside the tailnet: expose via ACLs or use 'tailscale cert'.)
EOF
    chmod 0644 /root/HELP.txt
}

# -----------------------------------------------------------------------------
# Tailscale: prefer an authkey minted from the OAuth client pair (scoped,
# per-container); fall back to the static TS_AUTHKEY.
# -----------------------------------------------------------------------------
mint_authkey() {
    local cache="/var/lib/tailscale/minted-authkey"
    local resp key
    if [ -z "$TS_OAUTH_CLIENT_ID" ] || [ -z "$TS_OAUTH_CLIENT_SECRET" ]; then
        return 1
    fi
    if [ -s "$cache" ]; then
        MINT_FROM_CACHE=1
        cat "$cache"
        return 0
    fi
    MINT_FROM_CACHE=0
    if ! resp="$(curl -fsS --max-time 20 \
            -u "${TS_OAUTH_CLIENT_ID}:${TS_OAUTH_CLIENT_SECRET}" \
            -H "Content-Type: application/json" \
            -X POST https://api.tailscale.com/api/v2/tailnet/-/keys \
            -d '{"capabilities":{"devices":{"create":{"reusable":true,"preauthorized":true,"ephemeral":false}}}}' 2>&1)"; then
        warn "Tailscale OAuth key minting failed: ${resp}"
        return 1
    fi
    key="$(printf '%s' "$resp" | grep -o '"key":"[^"]*"' | cut -d'"' -f4)"
    if [ -z "$key" ]; then
        warn "Tailscale key-minting response had no key: ${resp}"
        return 1
    fi
    printf '%s' "$key" > "$cache"
    chmod 0600 "$cache"
    echo "$key"
    return 0
}

tailscale_connected() {
    local out
    if ! out="$(tailscale status 2>&1)"; then
        return 1
    fi
    if printf '%s' "$out" | grep -qiE 'Logged out|LoginRequired'; then
        return 1
    fi
    return 0
}

tailscale_up() {
    local authkey
    if authkey="$(mint_authkey)"; then
        log "tailscale up with OAuth-minted authkey (from cache: ${MINT_FROM_CACHE})"
    elif [ -n "$TS_AUTHKEY" ]; then
        authkey="$TS_AUTHKEY"
        log "tailscale up with static authkey"
    else
        warn "no Tailscale authkey available (no OAuth pair, no TS_AUTHKEY)"
        return 1
    fi
    # TS_EXTRA_ARGS is intentionally word-split into separate CLI args.
    if ! err="$(tailscale up --ssh --hostname="$TS_HOSTNAME" --authkey="$authkey" $TS_EXTRA_ARGS 2>&1)"; then
        warn "tailscale up failed: ${err}"
        # Only drop the cached key when Tailscale itself said the key is bad,
        # so transient control-plane/network errors do not churn minted keys.
        if printf '%s' "$err" | grep -qiE 'authkey|key.*(invalid|expired|not valid|rejected)'; then
            warn "authkey rejected; clearing cache to re-mint on next attempt"
            rm -f /var/lib/tailscale/minted-authkey
        fi
        return 1
    fi
    return 0
}

start_tailscaled() {
    ensure_tun_device || true
    tailscaled --state=/var/lib/tailscale/tailscaled.state \
        --statedir=/var/lib/tailscale &
    TSD_PID=$!
    log "tailscaled started (pid ${TSD_PID})"
}

announce_connected() {
    [ "$TS_ANNOUNCED" -eq 1 ] && return 0
    log "Tailscale connected: $(tailscale ip -4 2>/dev/null | head -n 1)"
    log "connect with: tailscale ssh root@${TS_HOSTNAME}"
    TS_ANNOUNCED=1
}

# One supervision pass; called every SUPERVISOR_INTERVAL seconds.
reconcile() {
    if [ -z "$SSHD_PID" ] || ! kill -0 "$SSHD_PID" 2>/dev/null; then
        log "sshd is not running; restarting"
        start_sshd
    fi
    if [ -z "$TSD_PID" ] || ! kill -0 "$TSD_PID" 2>/dev/null; then
        log "tailscaled is not running; restarting"
        start_tailscaled
    fi
    if ! tailscale_connected; then
        tailscale_up || warn "tailscale not connected yet; retrying in ${SUPERVISOR_INTERVAL}s"
    else
        announce_connected
    fi
    if [ ! -s /root/.ssh/authorized_keys ]; then
        fetch_authorized_keys || true
    fi
}

shutdown() {
    log "shutting down"
    [ -n "$SSHD_PID" ] && kill "$SSHD_PID" 2>/dev/null
    [ -n "$TSD_PID" ] && kill "$TSD_PID" 2>/dev/null
    tailscale down 2>/dev/null || true
    exit 0
}
trap shutdown TERM INT

main() {
    log "control sidecar starting (hostname=${TS_HOSTNAME}, interval=${SUPERVISOR_INTERVAL})"
    ensure_tun_device || warn "continuing without /dev/net/tun; tailscale may fail"

    fetch_authorized_keys || warn "authorized_keys not seeded yet; will retry"
    write_sshd_hardening
    write_rclone_conf
    write_help

    start_sshd
    start_tailscaled

    log "entering supervise loop"
    while :; do
        reconcile
        ( sleep "$SUPERVISOR_INTERVAL" ) &
        wait "$!"
    done
}

main "$@"
