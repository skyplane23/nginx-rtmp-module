#!/usr/bin/env bash
# Native, systemd-managed Nginx. Run "check" first. No apt changes here.
set -euo pipefail
export LC_ALL=C
[[ $EUID == 0 ]] || { echo "Run as root" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
prefix=/usr/local/nginx
bin=$prefix/sbin/nginx
conf=$prefix/conf/nginx.conf
state=/var/lib/awsconf
install -d -m 700 "$state"
exec 9>"$state/lock"
flock -n 9 || { echo "Another upgrade is running" >&2; exit 1; }
[[ -f $bin && -f $conf && ! -L $bin && ! -L $conf ]]
replace() {
    local temp
    temp=$(mktemp "$2.new.XXXXXXXX") || return 1
    cp -p "$1" "$temp" && mv -fT "$temp" "$2"
}
running() {
    local pid
    systemctl is-active --quiet nginx || return 1
    pid=$(systemctl show nginx -p MainPID --value) || return 1
    [[ $pid -gt 1 && /proc/$pid/exe -ef $bin ]] || return 1
    ss -H -ltn 'sport = :1935' | grep -q .
}
restart() {
    "$bin" -t && systemctl restart nginx || return 1
    for _ in {1..15}; do
        if running; then return 0; fi
        sleep 1
    done
    return 1
}
restore() {
    echo "Restoring $1"
    "$1/nginx" -t -c "$1/nginx.conf" || return 1
    replace "$1/nginx" "$bin" && replace "$1/nginx.conf" "$conf" && restart
}
mode=${1:-check}
case "$mode" in
    rollback)
        backup=$(readlink -f "$state/previous")
        [[ $backup == "$state"/backup.* && -x $backup/nginx && -f $backup/nginx.conf ]]
        restore "$backup"
        exit 0 ;;
    check|apply) ;;
    *) echo "Usage: $0 [check|apply|rollback]" >&2; exit 2 ;;
esac
running || { echo "Expected active Nginx from $bin on port 1935" >&2; exit 1; }
"$bin" -t
work=$(mktemp -d "$state/build.XXXXXXXX")
echo "Build directory: $work"
umask 022
bash "$here/awsconf.sh" build "$work"
candidate=$work/stage$bin
args() { "$1" -V 2>&1 | grep '^configure arguments:'; }
[[ $(args "$bin") == "$(args "$candidate")" ]] || { echo "Configure flags differ" >&2; exit 1; }
cp -p "$conf" "$work/current.conf"
cp -p "$conf" "$work/nginx.conf"
# Keep existing operator settings. Add directives once per application,
# immediately before the first hls_variant in each application block.
awk '
/^[[:space:]]*application[[:space:]]+[^[:space:]]+[[:space:]]*\{/ {
    app=1; dynamic=0; timeout=0; seen=0
}
app && /^[[:space:]]*hls_variant_dynamic[[:space:]]/ { dynamic=1 }
app && /^[[:space:]]*hls_variant_timeout[[:space:]]/ { timeout=1 }
app && !seen && /^[[:space:]]*hls_variant[[:space:]]/ {
    seen=1; count++
    match($0, /^[[:space:]]*/)
    indent=substr($0,1,RLENGTH)
    if (!dynamic) print indent "hls_variant_dynamic on;"
    if (!timeout) print indent "hls_variant_timeout 15s;"
}
/^[[:space:]]*\}/ { app=0 }
{ print }
END { if (!count) exit 1 }
' "$work/current.conf" >"$work/nginx.conf"
"$candidate" -t -c "$work/nginx.conf"
grep -E '^[[:space:]]*hls_variant_(dynamic|timeout)[[:space:]]' "$work/nginx.conf"
if [[ $mode == check ]]; then echo "Configuration validated. No restart."; exit 0; fi
cmp -s "$work/current.conf" "$conf" || { echo "Configuration changed during build" >&2; exit 1; }
if cmp -s "$candidate" "$bin" && cmp -s "$work/nginx.conf" "$conf"; then
    echo "Already installed"
    exit 0
fi
backup=$(mktemp -d "$state/backup.XXXXXXXX")
cp -p "$bin" "$backup/nginx"
cp -p "$conf" "$backup/nginx.conf"
ln -sfnT "$backup" "$state/previous"
echo "Backup: $backup"
on_failure() {
    trap - ERR HUP INT TERM
    echo "Upgrade failed. Reverting." >&2
    restore "$backup" || echo "Manual recovery required from $backup" >&2
    exit 1
}
trap on_failure ERR HUP INT TERM
replace "$candidate" "$bin"
replace "$work/nginx.conf" "$conf"
restart
trap - ERR HUP INT TERM
echo "Nginx is running with the new binary."
