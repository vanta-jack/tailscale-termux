#!/data/data/com.termux/files/usr/bin/env bash
# One-command bootstrap: fresh Termux -> Tailscale node with Tailscale SSH.
#
# Assumes NO prior Tailscale install. If one is detected, this stops and
# changes nothing unless TS_FORCE=1 is set.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/vanta-jack/tailscale-termux/feat/ssh-server/bootstrap.sh \
#     | TS_AUTHKEY=tskey-auth-... TS_HOSTNAME=my-node TS_TAGS=tag:compute bash
#
# Environment:
#   TS_AUTHKEY      Tailscale auth key (required to join; without it the
#                   package is installed and the script stops before `up`).
#                   For --advertise-tags the key must be authorized for
#                   those tags in the admin console.
#   TS_HOSTNAME     Node hostname            (default: termux-node)
#   TS_TAGS         Advertise tags           (default: tag:compute; set
#                   TS_TAGS=none to advertise none)
#   TS_REPO         GitHub repo for releases (default: vanta-jack/tailscale-termux)
#   TS_RELEASE_TAG  Pin a release tag        (default: latest release)
#   TS_FORCE=1      Proceed even if a prior install/state is detected.
#
# The auth key will land in shell history if typed inline; prefix the
# command with a space (if HISTCONTROL=ignorespace) or unset it after.
set -euo pipefail

REPO="${TS_REPO:-vanta-jack/tailscale-termux}"
HOSTNAME_WANT="${TS_HOSTNAME:-termux-node}"
TAGS="${TS_TAGS:-tag:compute}"
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
STATE_DIR="$HOME/.tailscale"
SOCKET="$STATE_DIR/tailscaled.sock"

say()  { printf '[bootstrap] %s\n' "$*"; }
die()  { printf '[bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }

# --- 0. Refuse to clobber an existing install -------------------------------
existing=""
[ -e "$STATE_DIR/tailscaled.state" ] && existing="$existing state:$STATE_DIR/tailscaled.state"
[ -S "$SOCKET" ] && existing="$existing socket:$SOCKET"
[ -d "$PREFIX/var/service/tailscaled" ] && existing="$existing service:$PREFIX/var/service/tailscaled"
command -v tailscale-cli >/dev/null 2>&1 && existing="$existing cli:$(command -v tailscale-cli)"
if [ -n "$existing" ] && [ "${TS_FORCE:-}" != "1" ]; then
    die "existing Tailscale install detected ($existing ).
       This bootstrap assumes a fresh Termux and will not clobber it.
       Re-run with TS_FORCE=1 only if you mean to reinstall over it;
       the existing node identity/state in $STATE_DIR is kept either way."
fi
[ -n "$existing" ] && say "WARNING: TS_FORCE=1, proceeding over existing install ($existing )"

# --- 1. Package format (same detection as remote-install.sh) ----------------
# Not `command -v dpkg`: a pacman-based Termux can have dpkg as an ordinary
# package, and answering "deb" there unpacks over a pacman-owned system.
detect_pkg_format() {
    local m="${TERMUX_APP_PACKAGE_MANAGER:-}"
    if [ -z "$m" ] && command -v termux-info >/dev/null 2>&1; then
        m=$(termux-info 2>/dev/null | sed -n 's/^TERMUX_APP_PACKAGE_MANAGER=//p' | head -n1)
    fi
    case "$m" in
        pacman) printf 'pacman'; return 0 ;;
        apt|dpkg|debian) printf 'deb'; return 0 ;;
    esac
    case "${TERMUX_MAIN_PACKAGE_FORMAT:-}" in
        pacman) printf 'pacman'; return 0 ;;
        debian) printf 'deb'; return 0 ;;
    esac
    if command -v pacman >/dev/null 2>&1 && pacman -Qq >/dev/null 2>&1; then
        printf 'pacman'; return 0
    fi
    if command -v dpkg >/dev/null 2>&1; then
        printf 'deb'; return 0
    fi
    return 1
}

PKG_FORMAT=$(detect_pkg_format || true)
[ -n "$PKG_FORMAT" ] || die "could not tell whether this Termux uses dpkg or pacman. Check: termux-info | grep TERMUX_APP_PACKAGE_MANAGER"
say "package manager: $PKG_FORMAT"

case "$(uname -m)" in
    aarch64|arm64)       ARCH="aarch64" ;;
    armv7l|armv8l|arm)   ARCH="arm" ;;
    i686|i386|386)       ARCH="i686" ;;
    x86_64|amd64)        ARCH="x86_64" ;;
    *) die "unsupported architecture: $(uname -m)" ;;
esac
say "architecture: $ARCH"

# --- 2. Dependencies ---------------------------------------------------------
# curl/grep: download + parse. (Not wget: a partial pkg upgrade on a
# stale Termux can leave wget unlinkable against the old openssl.) termux-services: runit service for the
# daemon (also a package dependency; without it the .deb stays unconfigured).
# coreutils: sha256sum. zstd: .deb payload decompression on dpkg Termux.
REQUIREMENTS=("curl:curl" "grep:grep" "sv:termux-services" "sha256sum:coreutils")
[ "$PKG_FORMAT" = "deb" ] && REQUIREMENTS+=("zstd:zstd")

MISSING=""
for req in "${REQUIREMENTS[@]}"; do
    command -v "${req%%:*}" >/dev/null 2>&1 || MISSING="$MISSING ${req##*:}"
done
if [ -n "$MISSING" ]; then
    say "installing dependencies:$MISSING"
    pkg update -y || say "WARNING: pkg update failed; trying install from cached indexes"
    # shellcheck disable=SC2086
    pkg install -y $MISSING || die "dependency install failed:$MISSING"
else
    say "all dependencies present"
fi

# --- 3. Resolve release, download package + SHA256SUMS, verify --------------
TAG="${TS_RELEASE_TAG:-}"
if [ -z "$TAG" ]; then
    # `|| true`: GitHub rate-limits unauthenticated API calls per IP; a
    # failing grep under set -e would abort before the check below.
    TAG=$(curl -fsS "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null \
        | grep -Po '"tag_name": "\K.*?(?=")' | head -n1 || true)
    [ -n "$TAG" ] || die "could not fetch latest release of $REPO (rate limit or no network). Pin one with TS_RELEASE_TAG=vX.Y.Z, or check https://github.com/$REPO/releases"
fi
# Tag -> package version, same rule as build_deb.sh: v1.106.8-1 -> 1.106.8.1
DEB_VERSION=$(printf '%s' "$TAG" | sed 's/^v//' | tr '-' '.')
if [ "$PKG_FORMAT" = "deb" ]; then
    PKG_FILE="tailscale-termux_${DEB_VERSION}_${ARCH}.deb"
else
    PKG_FILE="tailscale-termux-${DEB_VERSION}-1-${ARCH}.pkg.tar.xz"
fi
BASE_URL="https://github.com/$REPO/releases/download/$TAG"
say "release: $TAG  package: $PKG_FILE"

DOWNLOAD_DIR="$HOME/.cache/tailscale-termux"
mkdir -p "$DOWNLOAD_DIR"
curl -fL --progress-bar -o "$DOWNLOAD_DIR/$PKG_FILE" "$BASE_URL/$PKG_FILE" \
    || { rm -f "$DOWNLOAD_DIR/$PKG_FILE"; die "download failed: $BASE_URL/$PKG_FILE (does release $TAG publish a $ARCH $PKG_FORMAT package?)"; }

say "verifying checksum against SHA256SUMS..."
EXPECTED_SHA=$(curl -fsSL "$BASE_URL/SHA256SUMS" 2>/dev/null \
    | awk -v f="$PKG_FILE" '{ n = $2; sub(/^\.\//, "", n); if (n == f) print $1 }' | head -n1 || true)
[ -n "$EXPECTED_SHA" ] || die "no SHA256SUMS entry for $PKG_FILE in release $TAG; refusing to install unverified package"
ACTUAL_SHA=$(sha256sum "$DOWNLOAD_DIR/$PKG_FILE" | cut -d' ' -f1)
[ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || die "checksum mismatch for $PKG_FILE
       expected: $EXPECTED_SHA
       actual:   $ACTUAL_SHA
       Refusing to install."
say "checksum OK ($ACTUAL_SHA)"

# --- 4. Install package ------------------------------------------------------
say "installing $PKG_FILE..."
if [ "$PKG_FORMAT" = "deb" ]; then
    # dpkg -i exits 1 on unmet deps after unpacking; apt install -f repairs.
    dpkg -i "$DOWNLOAD_DIR/$PKG_FILE" || true
    command -v apt >/dev/null 2>&1 && apt install -f -y
    dpkg-query -W -f='${Status}' tailscale-termux 2>/dev/null | grep -q "install ok installed" \
        || die "package unpacked but not configured. Kept at $DOWNLOAD_DIR/$PKG_FILE; try: apt install -f -y && dpkg -i '$DOWNLOAD_DIR/$PKG_FILE'"
else
    pacman -U --noconfirm "$DOWNLOAD_DIR/$PKG_FILE" || true
    pacman -Q tailscale-termux >/dev/null 2>&1 \
        || die "pacman did not install the package. Kept at $DOWNLOAD_DIR/$PKG_FILE; try: pacman -U '$DOWNLOAD_DIR/$PKG_FILE'"
fi
command -v tailscale-cli >/dev/null 2>&1 || die "tailscale-cli not on PATH after install; open a new Termux session and check $PREFIX/bin"
say "installed: $(tailscale-cli version 2>/dev/null | head -n1 || echo unknown)"

# --- 5. Enable + start the daemon, wait for its socket -----------------------
if command -v sv-enable >/dev/null 2>&1; then
    sv-enable tailscaled 2>/dev/null || true
    sv up tailscaled 2>/dev/null || true
fi
wait_for_socket() {
    local tries="$1"
    while [ "$tries" -gt 0 ]; do
        [ -S "$SOCKET" ] && return 0
        sleep 1; tries=$((tries - 1))
    done
    [ -S "$SOCKET" ]
}
if ! wait_for_socket 15; then
    # Fresh Termux: runsvdir may not be running yet (termux-services starts
    # with the app session). Start the daemon directly so this bootstrap can
    # finish; the enabled service takes over on next Termux restart.
    say "service socket not up after 15s; starting tailscaled directly (restart Termux later so runit owns it)"
    nohup tailscaled-start >/dev/null 2>&1 &
    wait_for_socket 15 || die "tailscaled socket never appeared at $SOCKET. Check: tailscaled-log ; sv status tailscaled"
fi
say "daemon socket up: $SOCKET"

# --- 6. Join the tailnet with SSH on -----------------------------------------
if [ -z "${TS_AUTHKEY:-}" ]; then
    cat <<EOF
[bootstrap] Package installed and daemon running, but TS_AUTHKEY was not
[bootstrap] set, so the node has NOT joined your tailnet. To finish:
[bootstrap]
[bootstrap]   1. Create an auth key: https://login.tailscale.com/admin/settings/keys
[bootstrap]      (for tags, the key must be authorized for: $TAGS)
[bootstrap]   2. Run:
[bootstrap]        TS_AUTHKEY=tskey-auth-... bash bootstrap.sh
[bootstrap]      or directly:
[bootstrap]        tailscale-cli up --authkey=tskey-auth-... --hostname=$HOSTNAME_WANT --advertise-tags=$TAGS --ssh
EOF
    exit 2
fi

UP_ARGS=(--authkey="$TS_AUTHKEY" --hostname="$HOSTNAME_WANT" --ssh)
[ "$TAGS" != "none" ] && [ -n "$TAGS" ] && UP_ARGS+=(--advertise-tags="$TAGS")
say "joining tailnet as '$HOSTNAME_WANT' (tags: $TAGS, ssh: on)..."
# Never echo the auth key: print the command shape only.
say "running: tailscale-cli up --authkey=<redacted> --hostname=$HOSTNAME_WANT --advertise-tags=$TAGS --ssh"
tailscale-cli up "${UP_ARGS[@]}" || die "tailscale-cli up failed. Common causes: auth key expired/used up, key not authorized for tags '$TAGS', or ACL rejects the tag. Daemon and package are installed; fix the key and re-run with TS_FORCE=1."
unset TS_AUTHKEY

# --- 7. Verify ----------------------------------------------------------------
say "verifying..."
tailscale-cli status || die "tailscale-cli status failed after up"
if tailscale-cli debug prefs 2>/dev/null | grep -qi '"RunSSH": *true'; then
    say "RunSSH: true (Tailscale SSH server enabled)"
else
    say "WARNING: RunSSH not confirmed true. Check: tailscale-cli debug prefs | grep -i ssh"
    say "         If false, run: tailscale-cli set --ssh"
fi

DNS_NAME=$(tailscale-cli status --json 2>/dev/null \
    | grep -Po '"DNSName": *"\K[^"]+' | head -n1 | sed 's/\.$//' || true)
cat <<EOF
[bootstrap] Done. From another device on your tailnet, test SSH with:
[bootstrap]
[bootstrap]     ssh root@${DNS_NAME:-$HOSTNAME_WANT}
[bootstrap]
[bootstrap] No pubkey should be needed if your ACL SSH rule allows your
[bootstrap] identity -> ${TAGS} as user root (check action). If it asks for
[bootstrap] a password/key, the ACL rule is the thing to fix, not this node.
EOF
