#!/bin/sh
# The ranges refresh in the SELinux smoke test's VM. deploy/ci/selinux-smoke.sh runs this
# as root once the pod serves, before it reads the audit log, so any denial the refresh
# causes fails that check too. It installs the refresh's two units, its generator and its
# install script where deploy/README.md puts them, then runs the refresh's service as its
# timer would, nine times:
#
#   1. as shipped, downloading Cloudflare's real lists: installed, and nginx reloaded (the
#      documentation address standing in for Cloudflare is outside the real ranges, so
#      nginx now closes its requests unanswered);
#   2. from list A (a drop-in swaps the two downloads for copies of local lists): installed,
#      firewalld's runtime ipsets hold A, and nginx, reloaded again, serves the address;
#   3. from list A again: reported unchanged, and no installed file touched;
#   4. from list B with nginx's config broken: refused, every file still A's;
#   5. from list B with firewalld's config broken: refused, every file still A's;
#   6. from list B: installed, firewalld's runtime ipsets hold B;
#   7. from list B, with real-ip.conf edited after generation (a catch-all nginx accepts):
#      refused by the root step's check, every file still B's;
#   8. from list B, with ranges.geo swapped for a link to a copy of itself: refused;
#   9. from list B, with a process of the sandboxed step still running: refused.
#
# After every run, no staged or kept copy is left behind and the nginx files keep their
# mode, owner and SELinux label. Then the timer is enabled and must name a next run.
#
# $1: the smoke test's files directory, whose ranges/ holds the generator, ranges-install.sh,
#     the two units, list B (deploy/ci/ips-v4 and ips-v6) and what B generates
#     (deploy/ci/real-ip.conf, ranges.geo and the two ipset files)
# $2: the service user        $3: the directory with the test's client certificates
# $4: the site's name         $5: the gateway address the pod is reached on
# $6: the client address inside list B's ranges
set -eu
[ "$#" -eq 6 ] || {
    echo "usage: ranges-smoke.sh <files> <user> <work> <host> <gateway> <inside>" >&2
    exit 2
}
ranges=$1/ranges
user=$2
work=$3
host=$4
gateway=$5
inside=$6
unit="coalition-connection-ranges@$user.service"
timer="coalition-connection-ranges@$user.timer"
home=$(getent passwd "$user" | cut -d: -f6)
cloudflare="$home/.config/coalition-connection/nginx/cloudflare"
nginx_conf="$home/.config/coalition-connection/nginx/nginx.conf"
ipset_dir=/etc/firewalld/ipsets
lists=/etc/coalition-connection-ranges-smoke
dropin=/etc/systemd/system/coalition-connection-ranges@.service.d
broken_ipset="$ipset_dir/ranges-smoke-broken.xml"
state="/var/lib/coalition-connection-ranges-$user"
nginx_files="real-ip.conf ranges.geo"
ipset_files="cloudflare-ipv4.xml cloudflare-ipv6.xml"
# Each poll below waits at most this many half seconds.
polls_max=20

say() { echo "ranges-smoke: $*"; }
fail() {
    echo "ranges-smoke: FAIL: $*" >&2
    exit 1
}

# Whatever a failed check leaves broken is put right, so the VM's other checks still run.
cp -p -- "$nginx_conf" "$work/nginx.conf.kept"
cleanup() {
    cat < "$work/nginx.conf.kept" > "$nginx_conf"
    rm -f -- "$broken_ipset"
    rm -rf -- "$dropin" "$lists"
    systemctl daemon-reload
}
trap cleanup EXIT

say "installing the refresh's units, generator and install script"
install -D -m 0755 "$ranges/coalition-connection-ranges" /usr/local/bin/coalition-connection-ranges
install -D -m 0755 "$ranges/ranges-install.sh" /usr/local/libexec/coalition-connection/ranges-install
install -m 0644 "$ranges/coalition-connection-ranges@.service" "$ranges/coalition-connection-ranges@.timer" \
    /etc/systemd/system/
restorecon -R /usr/local/bin /usr/local/libexec/coalition-connection /etc/systemd/system
systemctl daemon-reload
[ -d "$ipset_dir" ] || fail "firewalld has no $ipset_dir"

# The nginx files' mode, owner and label as the installer left them; every run keeps them.
attributes() {
    for name in $nginx_files; do
        stat -c "%n %a %U:%G %C" "$cloudflare/$name"
    done
}
attributes_before=$(attributes)

# Runs the refresh's service once, as its timer would, and returns its status; its journal
# lines from this run are left in $journal. Never two runs in one second, so --since can't
# take an earlier run's lines.
journal=""
refresh() {
    sleep 1
    since=$(date '+%Y-%m-%d %H:%M:%S')
    status=0
    systemctl start "$unit" || status=$?
    systemctl reset-failed "$unit" 2> /dev/null || true
    # The lines can land a moment after the run ends; its last line ends every run.
    polls=0
    while :; do
        journal=$(journalctl -q -o cat --no-pager -u "$unit" --since "$since")
        case "$journal" in
            *"ranges-install: Cloudflare's ranges"* | *"ranges-install: the old files are back in place"*) break ;;
            *) ;;
        esac
        polls=$((polls + 1))
        if [ "$polls" -ge "$polls_max" ]; then
            echo "$journal"
            fail "run $run left no last line in its journal (status $status)"
        fi
        sleep 0.5
    done
    echo "$journal"
    return "$status"
}

# Fails unless the journal of the last run holds the line $1.
logged() {
    printf '%s\n' "$journal" | grep -qF -- "$1" || fail "run $run didn't log: $1"
}

# Fails unless the installed files are exactly those in directory $1.
installed_are() {
    for name in $nginx_files; do
        cmp -s -- "$1/$name" "$cloudflare/$name" || fail "after run $run, $cloudflare/$name isn't $1/$name"
    done
    for name in $ipset_files; do
        cmp -s -- "$1/$name" "$ipset_dir/$name" || fail "after run $run, $ipset_dir/$name isn't $1/$name"
        # Labeled as the policy wants it, so firewalld reads it.
        [ -z "$(restorecon -n -v -- "$ipset_dir/$name")" ] || fail "after run $run, $ipset_dir/$name is mislabeled"
    done
}

# Fails unless firewalld's running ipsets hold exactly the entries of the ipset files in $1.
running_are() {
    for name in $ipset_files; do
        set_name=${name%.xml}
        want=$(sed -n 's|.*<entry>\(.*\)</entry>.*|\1|p' "$1/$name" | sort)
        have=$(firewall-cmd --ipset="$set_name" --get-entries | sort)
        [ -n "$want" ] || fail "$1/$name holds no entries"
        [ "$want" = "$have" ] || fail "after run $run, firewalld's running $set_name isn't $1/$name's"
    done
}

# Fails if a run left a staged or kept copy, or its handoff directory, behind, or changed
# the nginx files' mode, owner or label.
nothing_left() {
    for path in "$cloudflare"/.*.new "$cloudflare"/.*.old "$ipset_dir"/.*.new "$ipset_dir"/.*.old \
        /run/coalition-connection-ranges.*; do
        if [ -e "$path" ]; then fail "run $run left $path behind"; fi
    done
    [ "$(attributes)" = "$attributes_before" ] || {
        attributes >&2
        fail "run $run changed the nginx files' mode, owner or label"
    }
}

# Fails unless a request from the address inside list B gets HTTP status $1 (000: closed
# unanswered) within 10 s; nginx reloads a moment after the signal.
answers() {
    # Put the test interface in the trusted zone, whatever a reload did, so nginx's own
    # check is the one that answers or refuses. The smoke test left it in the public zone,
    # where firewalld refuses 8443; the forward's own checks ran before this test.
    firewall-cmd -q --zone=trusted --change-interface=smoke0
    polls=0
    while :; do
        code=$(ip netns exec smoke curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
            --interface "$inside" --resolve "$host:8443:$gateway" --cacert "$work/origin.crt" \
            --cert "$work/client.crt" --key "$work/client.key" "https://$host:8443/" 2> /dev/null) || true
        [ "$code" != "$1" ] || return 0
        polls=$((polls + 1))
        [ "$polls" -lt "$polls_max" ] || fail "after run $run, a request from $inside got $code, not $1"
        sleep 0.5
    done
}

# The lists the drop-in copies in place of the downloads.
use_lists() {
    install -m 0644 "$1" "$lists/ips-v4"
    install -m 0644 "$2" "$lists/ips-v6"
}

run=1
say "run $run: as shipped, from Cloudflare's own lists"
refresh || fail "run $run failed"
logged "ranges-install: Cloudflare's ranges installed for firewalld and $user's nginx"
installed_are "$state"
running_are "$state"
if grep -q '^set_real_ip_from 192\.0\.2\.0/24;$' "$cloudflare/real-ip.conf"; then
    fail "Cloudflare's real ranges hold the documentation range"
fi
answers 000
nothing_left

# List A: list B without 198.51.100.0/24, so both hold $inside's range but generate
# different files.
mkdir -p "$lists" "$dropin" "$work/list-a" "$work/expect-a"
grep -qx '192.0.2.0/24' "$ranges/ips-v4" || fail "$inside's range isn't in list B"
grep -vx '198.51.100.0/24' "$ranges/ips-v4" > "$work/list-a/ips-v4"
cp "$ranges/ips-v6" "$work/list-a/ips-v6"
chmod 0755 "$lists"
use_lists "$work/list-a/ips-v4" "$work/list-a/ips-v6"
/usr/local/bin/coalition-connection-ranges "$work/list-a/ips-v4" "$work/list-a/ips-v6" "$work/expect-a" ||
    fail "the generator refused list A"
# A as the generator writes it is what run 2 must install, and B's is deploy/ci's.
if cmp -s "$work/expect-a/real-ip.conf" "$ranges/real-ip.conf"; then fail "lists A and B generate the same files"; fi
cat > "$dropin/smoke.conf" << UNIT
[Service]
ExecStart=
ExecStart=/usr/bin/cp $lists/ips-v4 \${RUNTIME_DIRECTORY}/ips-v4
ExecStart=/usr/bin/cp $lists/ips-v6 \${RUNTIME_DIRECTORY}/ips-v6
ExecStart=/usr/local/bin/coalition-connection-ranges \${RUNTIME_DIRECTORY}/ips-v4 \${RUNTIME_DIRECTORY}/ips-v6 \${STATE_DIRECTORY}
UNIT
restorecon -R "$lists" "$dropin"
systemctl daemon-reload

run=2
say "run $run: list A"
refresh || fail "run $run failed"
logged "ranges-install: Cloudflare's ranges installed for firewalld and $user's nginx"
installed_are "$work/expect-a"
running_are "$work/expect-a"
# Refused after run 1, served now: nginx was reloaded with A.
answers 200
nothing_left

run=3
say "run $run: list A again"
stamps() {
    for name in $nginx_files; do stat -c '%n %i %Y' "$cloudflare/$name"; done
    for name in $ipset_files; do stat -c '%n %i %Y' "$ipset_dir/$name"; done
}
stamps_before=$(stamps)
refresh || fail "run $run failed"
logged "ranges-install: Cloudflare's ranges are unchanged"
[ "$(stamps)" = "$stamps_before" ] || fail "run $run touched files though the ranges were unchanged"
installed_are "$work/expect-a"
nothing_left

use_lists "$ranges/ips-v4" "$ranges/ips-v6"

run=4
say "run $run: list B, with nginx's config broken"
printf 'ranges_smoke_not_a_directive on;\n' >> "$nginx_conf"
if refresh; then fail "run $run installed with nginx's config broken"; fi
logged "ranges-install: nginx refused its config with the new files"
logged "ranges-install: the old files are back in place"
cat < "$work/nginx.conf.kept" > "$nginx_conf"
installed_are "$work/expect-a"
running_are "$work/expect-a"
nothing_left

run=5
say "run $run: list B, with firewalld's config broken"
printf '<?xml version="1.0" encoding="utf-8"?>\n<ipset type="hash:ranges-smoke">\n  <entry>not-an-address</entry>\n</ipset>\n' > "$broken_ipset"
restorecon -- "$broken_ipset"
if refresh; then fail "run $run installed with firewalld's config broken"; fi
logged "ranges-install: firewalld refused the new ipsets"
logged "ranges-install: the old files are back in place"
rm -f -- "$broken_ipset"
installed_are "$work/expect-a"
running_are "$work/expect-a"
nothing_left

run=6
say "run $run: list B"
refresh || fail "run $run failed"
logged "ranges-install: Cloudflare's ranges installed for firewalld and $user's nginx"
installed_are "$ranges"
running_are "$ranges"
answers 200
nothing_left

# Each of runs 7 to 9 adds a step after the generator's, inside the sandbox, as its user.
tamper() {
    printf '[Service]\nExecStart=/bin/sh -c %s\n' "$1" > "$dropin/tamper.conf"
    restorecon -R "$dropin"
    systemctl daemon-reload
}

# Fails unless the last run was refused with the line $1 and every file is still B's.
refused_with() {
    logged "$1"
    logged "ranges-install: the old files are back in place"
    installed_are "$ranges"
    running_are "$ranges"
    nothing_left
}

run=7
say "run $run: list B, with real-ip.conf edited after generation"
tamper "'echo \"set_real_ip_from 0.0.0.0/0;\" >> \${STATE_DIRECTORY}/real-ip.conf'"
if refresh; then fail "run $run installed an edited file"; fi
refused_with "ranges-install: the generated files failed their check"

run=8
say "run $run: list B, with ranges.geo swapped for a link"
tamper "'cd \${STATE_DIRECTORY} && cp ranges.geo linked.geo && ln -sf linked.geo ranges.geo'"
if refresh; then fail "run $run went on through a link"; fi
refused_with "ranges-install: the generated files failed their check"
rm -f -- "$state/linked.geo"

run=9
say "run $run: list B, with a process of the sandboxed step left running"
tamper "'sleep 60 > /dev/null 2>&1 &'"
if refresh; then fail "run $run went on while the sandboxed step still ran"; fi
refused_with "ranges-install: a process of the sandboxed step is still running"
rm -f -- "$dropin/tamper.conf"
systemctl daemon-reload

say "the timer"
systemctl enable -q --now "$timer"
systemctl is-active -q "$timer" || fail "$timer isn't active"
next=$(systemctl show -p NextElapseUSecRealtime --value "$timer")
[ -n "$next" ] || fail "$timer names no next run"
[ "$(systemctl show -p Unit --value "$timer")" = "$unit" ] || fail "$timer doesn't start $unit"
say "$timer next runs $next"
systemctl disable -q --now "$timer"

say "PASS"
