#!/bin/sh
# Real loopback-SSH acceptance test for `dshbar --remote`.
#
# Creates scratch keys/config/sshd files under a private temp dir only (never touches
# ~/.ssh, ~/.ssh/config, or system sshd config), starts a user-level /usr/sbin/sshd on
# 127.0.0.1 with a scratch port, and compares direct CLI output with remote output for
# both status and guard. Requires macOS sshd/ssh/ssh-keygen and a built CLI.
#
# Usage: sh scripts/test-remote-loopback.sh [PATH_TO_DSHBAR_CLI]
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
cli=${1:-"$repo_root/.build/DshBar.app/Contents/Helpers/dshbar"}

die() { printf 'test-remote-loopback: %s\n' "$*" >&2; exit 1; }

[ -x "$cli" ] || die "CLI not executable: $cli (run ./build-app.sh first)"
[ -x /usr/sbin/sshd ] || die "/usr/sbin/sshd not available"
[ -x /usr/bin/ssh ] || die "/usr/bin/ssh not available"
[ -x /usr/bin/ssh-keygen ] || die "/usr/bin/ssh-keygen not available"
clang=$(xcrun --find clang 2>/dev/null || command -v clang || true)
[ -n "$clang" ] || die "clang not available to build the identity probe"
sdk_root=$(xcrun --show-sdk-path 2>/dev/null || true)
[ -n "$sdk_root" ] || die "macOS SDK not available to build the identity probe"
[ -x /usr/bin/python3 ] || die "/usr/bin/python3 not available"

scratch=$(mktemp -d "${TMPDIR:-/tmp}/dshbar-loopback.XXXXXX")
chmod 700 "$scratch"
mkdir -p "$scratch/status" "$scratch/bin"
chmod 700 "$scratch/status"

sshd_pid=
sleep_pid=
cleanup() {
    [ -n "${sshd_pid:-}" ] && kill "$sshd_pid" 2>/dev/null || true
    [ -n "${sleep_pid:-}" ] && kill "$sleep_pid" 2>/dev/null || true
    [ -n "${scratch:-}" ] && rm -rf "$scratch"
}
trap cleanup EXIT HUP INT TERM

# Tiny process-identity probe so the fixture snapshot names a live process with its real
# birth time (same proc_pidinfo fields the v2 reader validates).
cat > "$scratch/ident.c" <<'CSRC'
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
  if (argc != 2) return 2;
  pid_t pid = (pid_t)atoi(argv[1]);
  struct proc_bsdinfo info;
  int sz = (int)sizeof(info);
  if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sz) != sz) return 1;
  printf("%d %llu %llu\n", info.pbi_pid,
         (unsigned long long)info.pbi_start_tvsec,
         (unsigned long long)info.pbi_start_tvusec);
  return 0;
}
CSRC
"$clang" -isysroot "$sdk_root" "$scratch/ident.c" -o "$scratch/ident"

ssh-keygen -q -t ed25519 -N '' -f "$scratch/host_key"
ssh-keygen -q -t ed25519 -N '' -f "$scratch/client_key"
cp "$scratch/client_key.pub" "$scratch/authorized_keys"
chmod 600 "$scratch/authorized_keys" "$scratch/host_key" "$scratch/client_key"

sleep 300 &
sleep_pid=$!
identity=$("$scratch/ident" "$sleep_pid") || die "could not read process identity"
set -- $identity
pid=$1 sec=$2 usec=$3
key=0123456789abcdef
instance="$pid-$sec-$usec-$key"
cat > "$scratch/status/$instance.json" <<JSON
{"version":2,"instance_id":"$instance","pid":$pid,"process_start_sec":$sec,"process_start_usec":$usec,"revision":1,"observed_uptime_ms":0,"state":"approval","project":"Loopback Project","model":"Loopback Model","source":"harness"}
JSON
chmod 600 "$scratch/status/$instance.json"

# Remote-side `dshbar` wrapper points the CLI at the fixture directory.
cat > "$scratch/bin/dshbar" <<WRAP
#!/bin/sh
export DSHBAR_STATUS_DIR="$scratch/status"
exec "$cli" "\$@"
WRAP
chmod 755 "$scratch/bin/dshbar"

# Pick a free loopback port for the scratch sshd.
port=$(/usr/bin/python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
[ -n "$port" ] || die "could not choose a loopback port"
[ "$port" -ge 1024 ] || die "unsafe loopback port: $port"

cat > "$scratch/ssh_config" <<CFG
Host 127.0.0.1
  Port $port
  User $(id -un)
  IdentityFile $scratch/client_key
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile $scratch/known_hosts
  BatchMode yes
CFG
chmod 600 "$scratch/ssh_config"

# The CLI invokes `ssh` from PATH; this wrapper supplies the scratch -F config without
# touching the user's ~/.ssh/config.
cat > "$scratch/bin/ssh" <<WRAP
#!/bin/sh
exec /usr/bin/ssh -F "$scratch/ssh_config" "\$@"
WRAP
chmod 755 "$scratch/bin/ssh"

cat > "$scratch/sshd_config" <<CFG
Port $port
ListenAddress 127.0.0.1
HostKey $scratch/host_key
PidFile $scratch/sshd.pid
AuthorizedKeysFile $scratch/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin no
AllowUsers $(id -un)
SetEnv PATH=$scratch/bin:/usr/bin:/bin:/usr/sbin:/sbin
LogLevel ERROR
CFG

/usr/sbin/sshd -t -f "$scratch/sshd_config" || die "scratch sshd config rejected"
/usr/sbin/sshd -D -f "$scratch/sshd_config" -e > "$scratch/sshd.log" 2>&1 &
sshd_pid=$!
ready=0
for _ in $(seq 1 50); do
    if /usr/bin/ssh -F "$scratch/ssh_config" 127.0.0.1 true >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 0.2
done
if [ "$ready" != 1 ]; then
    sed "s#$scratch#SCRATCH#g" "$scratch/sshd.log" >&2 || true
    die "scratch sshd did not accept loopback SSH"
fi

envpath="$scratch/bin:/usr/bin:/bin:/usr/sbin:/sbin"
direct_status=$(DSHBAR_STATUS_DIR="$scratch/status" "$cli" status --json)
direct_text=$(DSHBAR_STATUS_DIR="$scratch/status" "$cli" status)
direct_guard_code=0
DSHBAR_STATUS_DIR="$scratch/status" "$cli" guard --fail-if approval --json > "$scratch/direct-guard.json" || direct_guard_code=$?
remote_status=$(PATH="$envpath" DSHBAR_STATUS_DIR="$scratch/status" "$cli" status --json --remote 127.0.0.1)
remote_text=$(PATH="$envpath" DSHBAR_STATUS_DIR="$scratch/status" "$cli" status --remote 127.0.0.1)
remote_guard_code=0
PATH="$envpath" DSHBAR_STATUS_DIR="$scratch/status" "$cli" guard --fail-if approval --json --remote 127.0.0.1 > "$scratch/remote-guard.json" || remote_guard_code=$?

/usr/bin/python3 - "$direct_status" "$remote_status" "$scratch/direct-guard.json" \
    "$scratch/remote-guard.json" "$direct_guard_code" "$remote_guard_code" \
    "$direct_text" "$remote_text" <<'PY'
import json, sys
direct_status, remote_status = json.loads(sys.argv[1]), json.loads(sys.argv[2])
direct_guard, remote_guard = json.load(open(sys.argv[3])), json.load(open(sys.argv[4]))
assert direct_status["session"] == remote_status["hosts"][0]["session"], "remote session != direct session"
assert remote_status["hosts"][0]["ok"] is True, "remote host not ok"
assert direct_guard["tripped"] is True and remote_guard["tripped"] is True, "guard not tripped"
assert direct_guard["session"] == remote_guard["hosts"][0]["session"], "remote guard session != direct guard"
assert int(sys.argv[5]) == 3 and int(sys.argv[6]) == 3, "guard exits were not both 3"
assert "Needs approval" in sys.argv[7] and "Loopback Project" in sys.argv[7], "direct text mismatch"
assert "Needs approval" in sys.argv[8] and "Loopback Project" in sys.argv[8], "remote text mismatch"
print("LOOPBACK_OK")
print("status_match=true guard_session_match=true direct_guard_exit=%s remote_guard_exit=%s" % (sys.argv[5], sys.argv[6]))
print("remote_host=127.0.0.1 remote_ok=true label=Needs approval text_match=true")
PY
printf 'test-remote-loopback: passed (real sshd loopback, scratch /tmp only)\n'
