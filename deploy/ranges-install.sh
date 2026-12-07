#!/bin/sh
# ranges-install <service user> <directory>: puts the Cloudflare range files that
# coalition-connection-ranges wrote into <directory> in place, and reloads what reads them.
# Run as root by coalition-connection-ranges@.service, only after the download and the
# check succeeded. Installed as /usr/local/libexec/coalition-connection/ranges-install.
#
# Root trusts nothing the sandboxed step left: it first makes sure no process of that step
# (the owner of <directory>) is still running, then has coalition-connection-ranges --check
# read the four files without following links, require them to be exactly what their
# ranges generate, and copy them into a directory of root's own. Only those copies are
# installed.
#
# Root never opens a path in the service user's home: the nginx files are handed over in a
# directory of root's own under /run, and everything in the home (staging, moving, the
# nginx test and reload) runs as the service user, through this same script's user steps
# (`ranges-install --user <step> ...`, never run by hand). Each new file is first written
# beside the one it replaces, with that file's mode and SELinux label, so nginx's container
# can read it. Then the ipsets go in and firewalld checks its config, the nginx files go in
# and nginx checks its config, and both reload. If any of these fails, every old file is
# put back (and firewalld reloaded again if it had been), so nothing new stays installed.
# When the files are already the same, nothing is touched. Exits non-zero, with the reason
# on stderr, on any failure.
set -eu

nginx_files="real-ip.conf ranges.geo"
ipset_files="cloudflare-ipv4.xml cloudflare-ipv6.xml"
nginx_container=coalition-connection-nginx
generator=/usr/local/bin/coalition-connection-ranges

fail() {
	echo "ranges-install: $*" >&2
	exit 1
}

# The user steps, each on the nginx files in the user's cloudflare/ directory, which the
# installer set up once, so each new file takes an existing file's mode and label.
user_step() {
	dir=$HOME/.config/coalition-connection/nginx/cloudflare
	step=$1
	for name in ${nginx_files}; do
		target=${dir}/${name}
		if [ ! -f "${target}" ] || [ -L "${target}" ]; then
			fail "no file ${target} to replace"
		fi
		case ${step} in
		same) cmp -s "$2/${name}" "${target}" || return 1 ;;
		stage)
			cp -- "$2/${name}" "${dir}/.${name}.new" || fail "can't stage ${name}"
			chmod --reference="${target}" -- "${dir}/.${name}.new" || fail "can't set the mode of ${name}"
			if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
				chcon --reference="${target}" -- "${dir}/.${name}.new" || fail "can't label ${name}"
			fi
			;;
		swap)
			cp -p -- "${target}" "${dir}/.${name}.old" || fail "can't keep the old ${name}"
			mv -f -- "${dir}/.${name}.new" "${target}" || fail "can't move ${name} into place"
			;;
		restore) if [ -f "${dir}/.${name}.old" ]; then mv -f -- "${dir}/.${name}.old" "${target}"; fi ;;
		clean) rm -f -- "${dir}/.${name}.new" "${dir}/.${name}.old" ;;
		*) fail "unknown user step ${step}" ;;
		esac
	done
}

if [ "$#" -ge 2 ] && [ "$1" = --user ]; then
	shift
	case $1 in
	test) exec podman exec "${nginx_container}" /usr/sbin/nginx -t -q -c /etc/coalition-connection/nginx/nginx.conf ;;
	reload) exec systemctl --user reload nginx.service ;;
	*) user_step "$@" ;;
	esac
	exit 0
fi

[ "$#" -eq 2 ] || fail "usage: ranges-install <service user> <directory>"
user=$1
source_dir=$2
case ${user} in
'' | -* | */*) fail "bad service user name" ;;
*) ;;
esac
[ -d "${source_dir}" ] || fail "no directory ${source_dir}"
entry=$(getent passwd "${user}") || fail "no user ${user}"
uid=$(echo "${entry}" | cut -d: -f3)
gid=$(echo "${entry}" | cut -d: -f4)
case ${uid}${gid} in
'' | *[!0-9]*) fail "can't read ${user}'s user and group" ;;
*) ;;
esac
[ "${uid}" -ne 0 ] || fail "the service user can't be root"
ipset_dir=/etc/firewalld/ipsets
[ -d "${ipset_dir}" ] || fail "no firewalld ipset directory ${ipset_dir}"

# Whether a process runs as user ID $1, by its real or its effective ID.
still_running() {
	for flag in -U -u; do
		found=0
		pgrep "${flag}" "$1" >/dev/null || found=$?
		case ${found} in
		0) return 0 ;;
		1) ;;
		*) fail "can't list the running processes" ;;
		esac
	done
	return 1
}

as_user() {
	setpriv --reuid="${uid}" --regid="${gid}" --init-groups --reset-env -- \
		env XDG_RUNTIME_DIR="/run/user/${uid}" "$0" --user "$@"
}

# The nginx files, handed to the user in a directory only root writes; the checked files,
# in a directory inside it that only root reads.
handoff=$(mktemp -d /run/coalition-connection-ranges.XXXXXX) || fail "can't make a handoff directory"
ipsets_swapped=no
ipsets_kept=""
firewall_reloaded=no
nginx_swapped=no
finish() {
	status=$?
	if [ "${status}" -ne 0 ]; then
		if [ "${nginx_swapped}" = yes ]; then
			as_user restore "${handoff}" || echo "ranges-install: can't put the old nginx files back" >&2
			as_user reload || true
		fi
		if [ "${ipsets_swapped}" = yes ]; then
			for name in ${ipset_files}; do rm -f -- "${ipset_dir:?}/${name}"; done
			for name in ${ipsets_kept}; do mv -f -- "${ipset_dir}/.${name}.old" "${ipset_dir}/${name}"; done
			if [ "${firewall_reloaded}" = yes ]; then firewall-cmd --reload >/dev/null || true; fi
		fi
		echo "ranges-install: the old files are back in place" >&2
	fi
	as_user clean "${handoff}" || true
	for name in ${ipset_files}; do rm -f -- "${ipset_dir}/.${name}.new" "${ipset_dir}/.${name}.old"; done
	rm -rf -- "${handoff}"
	exit "${status}"
}
trap finish EXIT
chmod 0755 "${handoff}"
checked=${handoff}/checked
mkdir -m 0700 -- "${checked}" || fail "can't make a directory for the checked files"

# The sandboxed step's dynamic user owns the directory; once none of its processes is left,
# nothing but root can change the files there.
owner=$(stat -L -c %u -- "${source_dir}") || fail "can't read who owns ${source_dir}"
case ${owner} in
'' | *[!0-9]*) fail "can't read who owns ${source_dir}" ;;
*) ;;
esac
# A dynamic user's state directory lives under /var/lib/private, so its owner is that
# unit's user alone, never one other processes share.
real_source=$(readlink -e -- "${source_dir}") || fail "can't resolve ${source_dir}"
case ${real_source} in
/var/lib/private/?*) ;;
*) fail "${source_dir} isn't a dynamic user's state directory" ;;
esac
if [ "${owner}" -eq 0 ] || [ "${owner}" -eq "${uid}" ]; then
	fail "${source_dir} isn't the sandboxed step's"
fi
if still_running "${owner}"; then
	fail "a process of the sandboxed step is still running"
fi
"${generator}" --check "${real_source}" "${checked}" || fail "the generated files failed their check"

for name in ${nginx_files}; do
	cat <"${checked}/${name}" >"${handoff}/${name}" || fail "can't hand over ${name}"
	chmod 0644 "${handoff}/${name}"
done

changed=no
as_user same "${handoff}" || changed=yes
for name in ${ipset_files}; do
	cmp -s "${checked}/${name}" "${ipset_dir}/${name}" 2>/dev/null || changed=yes
done
if [ "${changed}" = no ]; then
	echo "ranges-install: Cloudflare's ranges are unchanged"
	exit 0
fi

as_user stage "${handoff}"
for name in ${ipset_files}; do
	cat <"${checked}/${name}" >"${ipset_dir}/.${name}.new" || fail "can't stage ${name}"
	chmod 0644 "${ipset_dir}/.${name}.new"
	if command -v restorecon >/dev/null 2>&1; then restorecon -- "${ipset_dir}/.${name}.new"; fi
done

ipsets_swapped=yes
for name in ${ipset_files}; do
	if [ -e "${ipset_dir}/${name}" ]; then
		cp -p -- "${ipset_dir}/${name}" "${ipset_dir}/.${name}.old" || fail "can't keep the old ${name}"
		ipsets_kept="${ipsets_kept} ${name}"
	fi
	mv -f -- "${ipset_dir}/.${name}.new" "${ipset_dir}/${name}" || fail "can't move ${name} into place"
done
firewall-cmd --check-config >/dev/null || fail "firewalld refused the new ipsets"

nginx_swapped=yes
as_user swap "${handoff}"
as_user test || fail "nginx refused its config with the new files"

firewall_reloaded=yes
firewall-cmd --reload >/dev/null || fail "firewall-cmd --reload failed"
as_user reload || fail "can't reload ${user}'s nginx"
echo "ranges-install: Cloudflare's ranges installed for firewalld and ${user}'s nginx"
