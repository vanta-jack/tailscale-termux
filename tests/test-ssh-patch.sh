#!/usr/bin/env bash
# Regression tests for the Tailscale SSH server patch.
#
# The SSH server was silently absent for two independent reasons: the
# ts_omit_ssh build tag in build.sh, and "(linux && !android)" build
# constraints in upstream's feature/ssh and ssh/tailssh. Either one coming
# back makes `tailscale set --ssh` fail on the node with no build error, so
# these tests pin both halves, plus the binary-level verification.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "FAIL: $1" >&2; exit 1; }

# 1. The omit tag must not be in the build tags.
grep -q '^TAGS=' build.sh || fail "TAGS line not found in build.sh"
if grep '^TAGS=' build.sh | grep -q 'ts_omit_ssh'; then
    fail "ts_omit_ssh is back in TAGS; the SSH server would be compiled out"
fi
echo "ok: ts_omit_ssh absent from TAGS"

# 2. build.sh must relax the android gate in the SSH packages, and fail
#    loudly if upstream moves it.
grep -q 'Enabling Tailscale SSH server on Android' build.sh \
    || fail "SSH enable step missing from build.sh"
grep -q "s/(linux && !android)/linux/g" build.sh \
    || fail "SSH gate sed missing from build.sh"
grep -q 'no .linux && !android. SSH gate found' build.sh \
    || fail "SSH gate step must fail loudly when the gate moves"
grep -q 'case "linux", "android":' build.sh \
    || fail "featureknob GOOS patch missing; set --ssh would refuse on android"
grep -q 'osuser_android_snippet' build.sh \
    || fail "osuser android patch missing; SSH logins would fail user lookup"
[ -f patches/osuser_android_snippet.txt ] \
    || fail "patches/osuser_android_snippet.txt missing"
echo "ok: SSH gate patch step present and fail-loud"

# 3. The sed transform itself, on representative upstream constraint lines.
check_transform() {
    local in="$1" want="$2" got
    got=$(printf '%s' "$in" | sed 's/(linux && !android)/linux/g; s/linux && !android/linux/g')
    [ "$got" = "$want" ] || fail "transform: '$in' -> '$got', want '$want'"
}
check_transform \
    '//go:build ((linux && !android) || (darwin && !ios) || freebsd || openbsd || plan9) && !ts_omit_ssh' \
    '//go:build (linux || (darwin && !ios) || freebsd || openbsd || plan9) && !ts_omit_ssh'
check_transform \
    '//go:build linux && !android' \
    '//go:build linux'
check_transform \
    '//go:build (linux && !android) || (darwin && !ios) || freebsd || openbsd' \
    '//go:build linux || (darwin && !ios) || freebsd || openbsd'
echo "ok: gate transform correct on upstream constraint shapes"

# 4. verify_patched must check the artifact for the SSH server, so a patch
#    that silently stops applying fails the build instead of shipping.
grep -q 'tailssh: rejecting' build.sh \
    || fail "verify_patched does not check for the SSH server in the binary"
echo "ok: binary verification covers the SSH server"

# 5. If a built binary is around, it must actually contain tailssh.
for bin in bin/aarch64/tailscaled bin/tailscaled-aarch64; do
    if [ -f "$bin" ]; then
        grep -aq 'tailssh: rejecting' "$bin" \
            || fail "$bin has no tailssh; SSH server compiled out"
        echo "ok: $bin contains tailssh"
    fi
done

echo "All SSH patch tests passed."
