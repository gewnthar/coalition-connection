#!/bin/sh
# CI check for deploy/nginx/: reads `nginx -T`'s output (the whole effective config, with
# its includes) on standard input and fails, naming the rule, unless the config keeps every
# rule the deployment relies on. nginx -t has already checked that it parses.
set -eu
config=$(mktemp)
trap 'rm -f "$config"' EXIT
# Comments are dropped, so a rule only mentioned in one never counts.
sed -e 's/#.*$//' > "$config"
status=0

require() {
    if ! grep -Eq -- "$1" "$config"; then
        echo "nginx config: missing: $2" >&2
        status=1
    fi
}

refuse() {
    if grep -Eq -- "$1" "$config"; then
        echo "nginx config: must not have: $2" >&2
        status=1
    fi
}

require '^[[:space:]]*real_ip_header[[:space:]]+CF-Connecting-IP;' "the client address from CF-Connecting-IP"
require '^[[:space:]]*set_real_ip_from[[:space:]]' "set_real_ip_from for the Cloudflare ranges"
require '^[[:space:]]*geo[[:space:]]+\$realip_remote_addr[[:space:]]+\$from_cloudflare' "the peer check on \$realip_remote_addr"
require 'if[[:space:]]*\(\$from_cloudflare[[:space:]]*=[[:space:]]*0\)[[:space:]]*\{[[:space:]]*$' "refusing peers outside the ranges"
require 'if[[:space:]]*\(\$site_host[[:space:]]*=[[:space:]]*0\)[[:space:]]*\{[[:space:]]*$' "refusing other hosts"
require '^[[:space:]]*map[[:space:]]+\$host[[:space:]]+\$site_host' "the site's names"
require '^[[:space:]]*ssl_verify_client[[:space:]]+on;' "Authenticated Origin Pulls"
require '^[[:space:]]*ssl_early_data[[:space:]]+off;' "0-RTT off"
require '^[[:space:]]*proxy_set_header[[:space:]]+X-Real-IP[[:space:]]+\$remote_addr;' "X-Real-IP set by nginx"
require '^[[:space:]]*proxy_set_header[[:space:]]+X-Forwarded-For[[:space:]]+"";' "X-Forwarded-For cleared"
require '^[[:space:]]*proxy_set_header[[:space:]]+CF-Connecting-IP[[:space:]]+"";' "CF-Connecting-IP cleared"
require '^[[:space:]]*proxy_buffering[[:space:]]+on;' "response buffering on"
require '^[[:space:]]*proxy_buffers[[:space:]]+130[[:space:]]+8k;' "room for a whole 1 MiB response"
require '^[[:space:]]*proxy_max_temp_file_size[[:space:]]+0;' "no temporary files"
require 'server[[:space:]]+unix:/run/coalition-connection/app\.sock;' "the app's local socket"
require '^[[:space:]]*limit_req_zone[[:space:]]+\$login_client[[:space:]]+zone=login:' "the login limit's zone, keyed by the client on login paths"
require '^[[:space:]]*/login[[:space:]]+\$binary_remote_addr;' "the login path in the limit"
require '^[[:space:]]*/sso/callback[[:space:]]+\$binary_remote_addr;' "the callback path in the limit"
require '^[[:space:]]*limit_req[[:space:]]+zone=login[[:space:]]' "the login limit"
require '^[[:space:]]*add_header[[:space:]]+Strict-Transport-Security[[:space:]]+"max-age=31536000"[[:space:]]+always;' "HTTPS only, on every answer"
require '^[[:space:]]*add_header[[:space:]]+X-Content-Type-Options[[:space:]]+"nosniff"[[:space:]]+always;' "nosniff, on every answer"
require "^[[:space:]]*add_header[[:space:]]+Content-Security-Policy[[:space:]]+\"default-src 'none'; style-src 'self'; form-action 'self' https://login\.eveonline\.com; frame-ancestors 'none'; base-uri 'none'\"[[:space:]]+always;" "the content security policy, on every answer"
# allow and deny run after the real-IP module, so they would check the client's address,
# not Cloudflare's.
refuse '^[[:space:]]*(allow|deny)[[:space:]]' "allow or deny"
# The opposites of the rules above, anywhere in the config.
refuse '^[[:space:]]*ssl_early_data[[:space:]]+on;' "0-RTT on"
refuse '^[[:space:]]*ssl_verify_client[[:space:]]+(off|optional|optional_no_ca);' "client certificates off or optional"
refuse '^[[:space:]]*proxy_buffering[[:space:]]+off;' "response buffering off"
refuse '^[[:space:]]*real_ip_recursive[[:space:]]+on;' "a recursive real-IP search"
refuse '^[[:space:]]*set_real_ip_from[[:space:]]+(0\.0\.0\.0/0|::/0|all|unix:)' "trusting every peer's CF-Connecting-IP"
refuse '^[[:space:]]*proxy_pass_request_headers[[:space:]]+off;' "headers not passed"

# One server and one location, so every rule above applies to every request: a second
# server could be picked by name without client certificates, and a second location
# would not inherit the location's proxy_set_header lines, passing a client's own
# X-Real-IP through.
count_is() {
    found=$(grep -Ec -- "$1" "$config" || true)
    if [ "$found" -ne "$2" ]; then
        echo "nginx config: expected $2 of $3, found $found" >&2
        status=1
    fi
}
count_is '^[[:space:]]*server[[:space:]]*\{' 1 "server blocks"
count_is '^[[:space:]]*location[[:space:]]' 1 "location blocks"
count_is '^[[:space:]]*proxy_pass[[:space:]]' 1 "proxy_pass lines"
count_is '^[[:space:]]*listen[[:space:]]' 1 "listen lines"
count_is '^[[:space:]]*return[[:space:]]+444;' 2 "refusals (return 444)"
# The geo map's default is "not Cloudflare", and the host map's "not the site".
count_is '^[[:space:]]*default[[:space:]]+0;' 2 "maps defaulting to 0"
count_is '^[[:space:]]*default[[:space:]]+1;' 0 "maps defaulting to 1"
refuse '^[[:space:]]*(http2|http3)[[:space:]]+on;' "HTTP/2 or HTTP/3 at the origin"
refuse '^[[:space:]]*listen[[:space:]].*[[:space:]](http2|quic)' "HTTP/2 or QUIC on a listen line"
# Each refusal's if holds nothing but its return 444, so it can't be emptied or changed.
for variable in from_cloudflare site_host; do
    if ! awk -v v="$variable" '
        $0 ~ "if[[:space:]]*\\(\\$" v "[[:space:]]*=[[:space:]]*0\\)" { want = 1; next }
        want && NF > 0 { if ($0 ~ /^[[:space:]]*return[[:space:]]+444;[[:space:]]*$/) ok = 1; want = 0 }
        END { exit ok ? 0 : 1 }
    ' "$config"; then
        echo "nginx config: the \$$variable check doesn't return 444 at once" >&2
        status=1
    fi
done
exit "$status"
