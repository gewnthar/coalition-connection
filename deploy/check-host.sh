#!/bin/sh
# Checks that a host is ready for the units, before they are installed. It changes none of
# the host's setup, and never turns SELinux off or suggests doing so. To ask for the
# secrets it runs Podman as the service user, which, like any Podman command, may start
# that user's rootless pause process.
#
#   check-host.sh <service user> [units directory]
#
# Run it as root. The units directory (by default the one this script is in) holds the
# .container units; the Podman secrets their Secret= lines name, and their drop-ins' (the
# email drop-in, deploy/mail/mail.conf, once installed there), must exist for the service
# user, and the host's CA bundle, which the app's unit copies on every start, must exist,
# as must Postgres's init script in the user's config. Each failed check prints what is
# wrong and the command that fixes it. Every check
# runs, and the script exits 1 if any failed, 2 on a usage error, and 0 when all passed.
set -eu

# The units' floor: GroupAdd= in nginx.container needs Podman 5.1, and Podman 5 is the
# first release whose rootless network is pasta, which keeps the client's address.
podman_major_min=5
podman_minor_min=1
# The pod's highest id is the app's, 10001. Rootless Podman maps id 0 to the user and ids
# 1 to n to the first n subordinate ids, so the user needs at least 10001 of each.
subid_count_min=10001
# Where useradd starts subordinate ids by default; a suggested range starts no lower.
subid_start_min=100000
subid_range_size=65536
# Cloudflare reaches the site on the public web port, which firewalld forwards to the port
# the pod publishes, from Cloudflare's ranges alone.
web_port=443
pod_port=8443

failures=0

say() { echo "check-host: $*"; }

# $1 what is wrong, $2 the command or steps that fix it.
fail() {
    failures=$((failures + 1))
    echo "check-host: FAIL: $1"
    echo "  fix: $2"
}

usage() {
    echo "usage: check-host.sh <service user> [units directory]" >&2
    exit 2
}

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
user=$1
[ -n "$user" ] || usage
units=${2:-$(dirname "$0")}
[ -d "$units" ] || {
    echo "check-host: no units directory at $units" >&2
    exit 2
}
[ "$(id -u)" -eq 0 ] || {
    echo "check-host: run as root, to read the service user's Podman secrets" >&2
    exit 2
}

check_selinux() {
    if ! command -v getenforce > /dev/null 2>&1; then
        fail "SELinux's tools aren't installed" "dnf install policycoreutils"
        return 0
    fi
    mode=$(getenforce)
    case "$mode" in
        Enforcing) say "SELinux is enforcing" ;;
        Permissive) fail "SELinux is permissive, not enforcing" "setenforce 1" ;;
        *) fail "SELinux is $mode, not enforcing" \
            "grubby --update-kernel ALL --remove-args 'selinux enforcing', set SELINUX=enforcing in /etc/selinux/config, then touch /.autorelabel and reboot" ;;
    esac
    check_selinux_boot
}

# The mode the next boot starts in: the config file, and no kernel argument (selinux=0 or
# enforcing=0) that overrides it, which is how EL 9 and later turn SELinux off.
check_selinux_boot() {
    if grep -Eq '^[[:space:]]*SELINUX=enforcing[[:space:]]*$' /etc/selinux/config 2> /dev/null; then
        say "/etc/selinux/config boots enforcing"
    else
        fail "/etc/selinux/config doesn't set SELINUX=enforcing, so a reboot leaves enforcing mode" \
            "set SELINUX=enforcing in /etc/selinux/config"
    fi
    if ! command -v grubby > /dev/null 2>&1; then
        fail "grubby isn't installed, so the kernels' boot arguments can't be checked" "dnf install grubby"
        return 0
    fi
    if grubby --info=ALL 2> /dev/null | grep -Eq '^args=.*(^|[" ])(selinux|enforcing)=0([" ]|$)'; then
        fail "a kernel boots with selinux=0 or enforcing=0" \
            "grubby --update-kernel ALL --remove-args 'selinux enforcing'"
    else
        say "no kernel boots with SELinux off"
    fi
}

check_podman() {
    if ! command -v podman > /dev/null 2>&1; then
        fail "Podman isn't installed" "dnf install podman"
        return 0
    fi
    # "podman version 5.4.0": the last word, the version.
    version=$(podman --version | awk '{ print $NF }')
    major=$(echo "$version" | cut -d. -f1)
    minor=$(echo "$version" | cut -d. -f2)
    case "$version" in
        *.*) ;;
        *) major=x ;;
    esac
    case "$major.$minor" in
        *[!0-9.]* | .* | *.) fail "can't read Podman's version from '$version'" "dnf reinstall podman" ;;
        *)
            if [ "$major" -gt "$podman_major_min" ] ||
                { [ "$major" -eq "$podman_major_min" ] && [ "$minor" -ge "$podman_minor_min" ]; }; then
                say "Podman $version"
            else
                fail "Podman $version is older than $podman_major_min.$podman_minor_min, which the units need" \
                    "dnf upgrade podman"
            fi
            ;;
    esac
}

check_pasta() {
    if ! command -v pasta > /dev/null 2>&1; then
        fail "pasta isn't installed, so the pod has no network that keeps the client's address" \
            "dnf install passt"
        return 0
    fi
    # No floor of its own: Podman's package requires the passt its release works with, so
    # Podman's floor above covers pasta's.
    say "pasta $(pasta --version 2> /dev/null | head -n 1 | awk '{ print $NF }')"
}

check_firewalld() {
    if systemctl is-active -q firewalld 2> /dev/null; then
        say "firewalld is running"
    else
        fail "firewalld isn't running" "dnf install firewalld && systemctl enable --now firewalld"
    fi
}

# The rich rule that forwards the web port to the pod's port from Cloudflare's IPv4 ipset.
# The origin is IPv4 only: nginx listens on IPv4, and the site has no AAAA record.
forward_rule="rule family=\"ipv4\" source ipset=\"cloudflare-ipv4\" forward-port port=\"$web_port\" protocol=\"tcp\" to-port=\"$pod_port\""

# $1 the zone, $2 empty for the running config or --permanent for the one a reload or
# reboot reads. Prints yes, no, or firewall-cmd's exit status when it fails otherwise.
forward_query() {
    status=0
    # shellcheck disable=SC2086 # $2 is one option or none
    firewall-cmd -q $2 --zone="$1" --query-rich-rule="$forward_rule" > /dev/null 2>&1 || status=$?
    case "$status" in
        0) echo yes ;;
        1) echo no ;;
        *) echo "$status" ;;
    esac
}

# $1 a firewalld port entry, such as 8443/tcp or 8000-9000/tcp. Succeeds when it holds the
# pod's port over TCP.
holds_pod_port() {
    case "$1" in
        */tcp) range=${1%/tcp} ;;
        *) return 1 ;;
    esac
    low=${range%-*}
    high=${range#*-}
    case "$low$high" in
        '' | *[!0-9]*) return 1 ;;
    esac
    [ "$low" -le "$pod_port" ] && [ "$pod_port" -le "$high" ]
}

# $1 the zone, $2 empty or --permanent, as for forward_query. Prints how the zone opens the
# pod's port to anyone, "port" or "service <name>"; "error" when firewall-cmd fails; or
# nothing when it doesn't. Only the forward from Cloudflare's ranges may reach it.
pod_port_opener() {
    # shellcheck disable=SC2086 # $2 is one option or none
    ports=$(firewall-cmd $2 --zone="$1" --list-ports 2> /dev/null) || {
        echo error
        return 0
    }
    for port in $ports; do
        if holds_pod_port "$port"; then
            echo port
            return 0
        fi
    done
    # shellcheck disable=SC2086
    services=$(firewall-cmd $2 --zone="$1" --list-services 2> /dev/null) || {
        echo error
        return 0
    }
    for service in $services; do
        # shellcheck disable=SC2086
        info=$(firewall-cmd $2 --info-service="$service" 2> /dev/null) || {
            echo error
            return 0
        }
        for port in $(echo "$info" | sed -n 's/^ *ports: //p'); do
            if holds_pod_port "$port"; then
                echo "service $service"
                return 0
            fi
        done
    done
}

# $1 the zone. Fails, naming the zone, when it opens the pod's port, now or permanently.
check_pod_port_closed() {
    for config in "" --permanent; do
        opener=$(pod_port_opener "$1" "$config")
        [ -n "$opener" ] || continue
        where=$([ -n "$config" ] && echo "the permanent config" || echo "the running config")
        case "$opener" in
            error)
                fail "firewall-cmd can't list what the $1 zone opens in $where" "systemctl status firewalld, and fix what it reports"
                continue ;;
            port) fix="firewall-cmd${config:+ $config} --zone=$1 --remove-port=$pod_port/tcp" ;;
            *) fix="firewall-cmd${config:+ $config} --zone=$1 --remove-service=${opener#service }" ;;
        esac
        fail "firewalld's $1 zone opens port $pod_port by $opener in $where, so clients can skip Cloudflare" "$fix"
    done
}

# The forward, in the zone of the interface the default route leaves by (where Cloudflare's
# traffic arrives), now and in the permanent config. Without firewalld running there is
# nothing to ask, and check_firewalld has already reported that.
check_forward() {
    systemctl is-active -q firewalld 2> /dev/null || return 0
    device=$(ip -4 -o route show default 2> /dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)
    if [ -z "$device" ]; then
        fail "the host has no IPv4 default route, so Cloudflare can't reach it" "set up the network, then run this again"
        return 0
    fi
    # An interface in no zone of its own is in the default zone.
    if ! zones=$(firewall-cmd --get-zone-of-interface="$device" 2> /dev/null) &&
        ! zones=$(firewall-cmd --get-default-zone 2> /dev/null); then
        fail "firewall-cmd can't name the zone of $device" "systemctl status firewalld, and fix what it reports"
        return 0
    fi
    for zone in $zones; do
        now=$(forward_query "$zone" "")
        kept=$(forward_query "$zone" --permanent)
        case "$now:$kept" in
            yes:yes) say "firewalld's $zone zone forwards port $web_port from the cloudflare-ipv4 ipset to port $pod_port" ;;
            yes:no | no:yes | no:no)
                fail "firewalld's $zone zone doesn't forward port $web_port from the cloudflare-ipv4 ipset to port $pod_port (now: $now, permanent: $kept)" \
                    "once the ranges refresh has loaded the ipset: firewall-cmd --permanent --zone=$zone --add-rich-rule='$forward_rule' && firewall-cmd --reload" ;;
            *) fail "firewall-cmd --query-rich-rule failed in the $zone zone (now: $now, permanent: $kept)" \
                "systemctl status firewalld, and fix what it reports" ;;
        esac
        check_pod_port_closed "$zone"
    done
}

# $1 the file, /etc/subuid or /etc/subgid; $2 the user's uid. Prints how many subordinate
# ids the user's lines give, by name or by uid.
subid_count() {
    [ -r "$1" ] || {
        echo 0
        return 0
    }
    awk -F: -v name="$user" -v uid="$2" \
        '($1 == name || $1 == uid) && $3 ~ /^[0-9]+$/ { total += $3 } END { print total + 0 }' "$1"
}

# $1 the file. Prints the first id past every range in it, and never below useradd's start,
# so a range from there overlaps none already given out.
subid_free_start() {
    [ -r "$1" ] || {
        echo "$subid_start_min"
        return 0
    }
    awk -F: -v low="$subid_start_min" \
        'BEGIN { end = low } $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $2 + $3 > end { end = $2 + $3 }
         END { print end }' "$1"
}

# $1 the file, $2 its usermod option (--add-subuids or --add-subgids), $3 the uid.
check_subids() {
    count=$(subid_count "$1" "$3")
    if [ "$count" -ge "$subid_count_min" ]; then
        say "$user has $count ids in $1"
        return 0
    fi
    start=$(subid_free_start "$1")
    fail "$user has $count ids in $1; the pod's users need at least $subid_count_min" \
        "usermod $2 $start-$((start + subid_range_size - 1)) $user"
}

# The secrets the units' Secret= lines name, one per line, each once: the units' own and
# their drop-ins', such as the email drop-in when it is installed beside them.
secret_names() {
    for unit in "$units"/*.container "$units"/*.container.d/*.conf; do
        [ -f "$unit" ] || continue
        sed -n 's/^[[:space:]]*Secret=\([^,[:space:]]*\).*/\1/p' "$unit"
    done | sort -u
}

# $1 the uid, $2 the home directory.
check_secrets() {
    names=$(secret_names)
    if [ -z "$names" ]; then
        fail "no unit in $units names a Podman secret, so these aren't the units" \
            "pass the folder holding coalition-connection.container and nginx.container"
        return 0
    fi
    if [ ! -d "/run/user/$1" ]; then
        fail "$user has no runtime directory, so its Podman secrets can't be read" \
            "loginctl enable-linger $user, then run this again"
        return 0
    fi
    # Podman makes its storage on first use, so with none there are no secrets yet, and
    # running Podman to ask would change the user's home. This is the default place; a
    # storage.conf that moves it isn't followed.
    if [ ! -d "$2/.local/share/containers/storage" ]; then
        set -f
        for name in $names; do
            fail "$user has no Podman storage, so no secret named $name" \
                "as $user: podman secret create $name <file>"
        done
        set +f
        return 0
    fi
    set -f
    for name in $names; do
        status=0
        (cd "$2" && runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$1" \
            podman secret exists "$name") > /dev/null 2>&1 || status=$?
        case "$status" in
            0) say "the Podman secret $name exists" ;;
            1) fail "$user has no Podman secret named $name" \
                "as $user: podman secret create $name <file>" ;;
            *) fail "podman secret exists $name failed as $user (exit $status)" \
                "as $user, run podman secret ls and fix what it reports" ;;
        esac
    done
    set +f
}

check_user() {
    if ! entry=$(getent passwd "$user"); then
        fail "there is no user named $user" "useradd --create-home $user"
        return 0
    fi
    uid=$(echo "$entry" | cut -d: -f3)
    home=$(echo "$entry" | cut -d: -f6)
    [ "$uid" -ne 0 ] || {
        fail "$user is root; the units run rootless" "useradd --create-home <another name>"
        return 0
    }
    say "$user is uid $uid"
    if [ -e "/var/lib/systemd/linger/$user" ]; then
        say "$user lingers"
    else
        fail "$user doesn't linger, so its units stop when it logs out" "loginctl enable-linger $user"
    fi
    check_subids /etc/subuid --add-subuids "$uid"
    check_subids /etc/subgid --add-subgids "$uid"
    check_secrets "$uid" "$home"
    check_postgres_init "$home"
}

# $1 the service user's home. Postgres runs the script that makes the app's role only on
# the first start, from a fresh data volume; without it that start makes no role, and
# nothing makes it later.
check_postgres_init() {
    script="$1/.config/coalition-connection/postgres/app-role.sh"
    if [ -f "$script" ] && [ -s "$script" ]; then
        say "Postgres's init script $script exists"
    else
        fail "no Postgres init script at $script, which makes the app's role on the first start" \
            "as $user: mkdir -p ~/.config/coalition-connection/postgres && cp deploy/postgres/app-role.sh ~/.config/coalition-connection/postgres/"
    fi
}

# The host's CA bundle, which the app's unit copies beside its config on every start.
ca_bundle=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem

check_ca_bundle() {
    if [ -f "$ca_bundle" ] && [ -s "$ca_bundle" ]; then
        say "the host's CA bundle $ca_bundle exists"
    else
        fail "no CA bundle at $ca_bundle, which the app's unit copies for the app" \
            "dnf install ca-certificates && update-ca-trust"
    fi
}

check_selinux
check_podman
check_pasta
check_firewalld
check_forward
check_ca_bundle
check_user

if [ "$failures" -ne 0 ]; then
    say "$failures check(s) failed; nothing was changed"
    exit 1
fi
say "the host is ready"
