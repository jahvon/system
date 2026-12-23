#!/bin/sh
# Operates Pi-hole on the DNS server named in the registry, through its CLI, so no API password is needed.
#   usage: pihole.sh <status|summary|top-queries|top-blocked|clients|pause [seconds]|enable|flush|gravity|apply|records|client-names>
set -eu
DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
SERVERS_DIR="$DIR/../servers"
. "$SERVERS_DIR/lib/registry.sh"

server=$(yq -r '.network.dns.server' "$INVENTORY")
pihole() { ssh -o BatchMode=yes -o ConnectTimeout=8 "$server" docker exec pihole pihole "$@"; }
# The CLI prints a harmless shell warning to stderr on some versions.
api() { pihole api "'$1'" 2>/dev/null; }

summary() {
    api stats/summary | jq -r '
        "Queries today: \(.queries.total)",
        "Blocked today: \(.queries.blocked) (\(.queries.percent_blocked | floor)%)",
        "Domains on blocklists: \(.gravity.domains_being_blocked)",
        "Active clients: \(.clients.active)"'
}

apply() {
    tag=$(date +%Y%m%d-%H%M%S)
    dir='~/workspaces/pihole'
    pass_before=$(ssh "$server" 'docker exec pihole pihole-FTL --config webserver.api.pwhash | shasum | cut -c1-12')
    echo "Backing up Pi-hole settings to $dir/backups on $server"
    ssh "$server" "mkdir -p $dir/backups && chmod 700 $dir/backups \
        && docker exec -w /tmp pihole sh -c 'rm -f /tmp/pi-hole_*teleporter*; pihole-FTL --teleporter >/dev/null 2>&1; cat /tmp/pi-hole_*teleporter*.zip' > $dir/backups/teleporter-$tag.zip \
        && [ -s $dir/backups/teleporter-$tag.zip ] \
        && cp -p $dir/docker-compose.yml $dir/backups/docker-compose-$tag.yml"
    ssh "$server" "cat > $dir/docker-compose.yml.new && chmod 600 $dir/docker-compose.yml.new && mv $dir/docker-compose.yml.new $dir/docker-compose.yml" \
        < "$DIR/docker-compose.yml"
    echo "Restarting Pi-hole. DNS is briefly unavailable."
    ssh "$server" "cd $dir && docker compose pull -q && docker compose up -d"
    for _ in $(seq 1 30); do
        sleep 5
        health=$(ssh "$server" "docker inspect pihole --format '{{.State.Health.Status}}'" 2>/dev/null || echo unknown)
        [ "$health" = "healthy" ] && break
    done
    [ "$health" = "healthy" ] || { echo "[ERROR] Pi-hole is $health after 150 seconds. Previous compose file: $dir/backups/docker-compose-$tag.yml" >&2; exit 1; }
    pass_after=$(ssh "$server" 'docker exec pihole pihole-FTL --config webserver.api.pwhash | shasum | cut -c1-12')
    [ "$pass_before" = "$pass_after" ] || echo "[WARN] the admin password changed during the update"
    ssh "$server" 'docker exec pihole pihole -v' | cut -d'(' -f1
    echo "[DONE] Pi-hole applied on $server"
}

# Prints the records the registry wants: one per server, like devbox.<domain>, and one per alias.
wanted_records() {
    domain=$(yq -r '.network.domain // ""' "$INVENTORY")
    [ -n "$domain" ] || { echo "network.domain is unset: add it to $INVENTORY_LOCAL" >&2; return 2; }
    for name in $(yq -r '.servers | to_entries | .[] | select(.value.kind == "server") | .key' "$INVENTORY"); do
        echo "$(reg_get "$name" .address) $name.$domain"
    done
    yq -r '.network.aliases // {} | to_entries | .[] | .key + " " + .value' "$INVENTORY" | while read -r alias target; do
        if [ "$target" = ingress ]; then
            ip=$(yq -r '.network.ingress // ""' "$INVENTORY")
        else
            host=$(reg_resolve "$target") || return 2
            ip=$(reg_get "$host" .address)
        fi
        [ -n "$ip" ] || { echo "alias $alias: no address for '$target'" >&2; return 2; }
        echo "$ip $alias.$domain"
    done
}

# Adds each wanted record to Pi-hole. Leaves other records alone.
records() {
    wanted=$(wanted_records) || return $?
    current=$(ssh "$server" 'docker exec pihole pihole-FTL --config dns.hosts' | tr -d '[]' | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$')
    changed=false
    while IFS= read -r record; do
        if printf '%s\n' "$current" | grep -qxF "$record"; then
            echo "[OK] $record"
        else
            current=$(printf '%s\n%s' "$current" "$record")
            changed=true
            echo "[ADD] $record"
        fi
    done <<EOF
$wanted
EOF
    [ "$changed" = true ] || return 0
    json=$(printf '%s\n' "$current" | jq -R . | jq -sc .)
    ssh "$server" "docker exec pihole pihole-FTL --config dns.hosts '$json'" >/dev/null
}

# Names devices in Pi-hole after the names set in the Deco app. Pi-hole loads its own file for these,
# so records from `records` are left alone. Only devices online right now are listed.
client_names() {
    file=/etc/pihole/hosts/client-names.list
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    ssh "$server" "docker exec pihole pihole-FTL sqlite3 -readonly -separator '$(printf '\t')' /etc/pihole/pihole-FTL.db 'select hwaddr, macVendor from network'" > "$tmp/vendors"
    ssh "$server" 'docker exec pihole pihole-FTL --config dns.hosts' | tr -d '[]' | tr ',' '\n' | awk 'NF {print $1}' > "$tmp/reserved"
    python3 "$DIR/deco.py" "$(yq -r '.network.router' "$INVENTORY")" "$tmp/vendors" "$tmp/reserved" > "$tmp/hosts"
    [ -s "$tmp/hosts" ] || { echo "[ERROR] No names to apply. Pi-hole was not changed." >&2; exit 1; }
    cat "$tmp/hosts"
    ssh "$server" "docker exec -i pihole sh -c 'cat > $file && chown pihole:pihole $file && chmod 640 $file' && docker exec pihole pihole reloaddns" < "$tmp/hosts" >/dev/null
    echo "[DONE] Named $(wc -l < "$tmp/hosts" | tr -d ' ') devices in Pi-hole"
}

case "${1:-}" in
    records) records ;;
    client-names) client_names ;;
    status) pihole status 2>/dev/null; api dns/blocking | jq -r '"Blocking: \(.blocking)"' ;;
    summary) summary ;;
    top-queries) api 'stats/top_domains?count=15' | jq -r '.domains[] | "\(.count)\t\(.domain)"' ;;
    top-blocked) api 'stats/top_domains?blocked=true&count=15' | jq -r '.domains[] | "\(.count)\t\(.domain)"' ;;
    clients) api 'stats/top_clients?count=15' | jq -r '.clients[] | "\(.count)\t\(.name // "")\t\(.ip)"' ;;
    pause) pihole disable "${2:-300}s" ;;
    enable) pihole enable ;;
    flush) pihole -f ;;
    gravity) pihole -g ;;
    apply) apply ;;
    *) sed -n 3p "$0" >&2; exit 2 ;;
esac
