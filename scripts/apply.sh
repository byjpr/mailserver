#!/usr/bin/env bash
# Create or update the infrastructure, in order:
#   1. the server (infra/servers/<provider>)
#   2. the DNS records (infra/dns/<dns>), using the server's addresses
#   3. reverse DNS, for providers that only accept it once the forward
#      records resolve (OVHcloud)
#
#   apply.sh [plan]
source "$(dirname "$0")/lib.sh"
cd "$ROOT"

mode="${1:-apply}"
vars="$(tfvars)"
info "Provider: $(provider), DNS: $(jq -r .dns <<< "$vars")"

use_state_encryption
server="$(server_dir)"
jq '{mail: .}' <<< "$vars" > "$server/settings.auto.tfvars.json"
tofu -chdir="$server" init -input=false > /dev/null
require_server_state

if [[ "$mode" == plan ]]; then
  tofu -chdir="$server" plan
  echo "(DNS changes are planned once the server exists: run 'just apply'.)"
  exit 0
fi

info "1/3 Server"
tofu -chdir="$server" apply
ipv4="$(tofu -chdir="$server" output -raw ipv4)"
ipv6="$(tofu -chdir="$server" output -raw ipv6)"
info "Server addresses: $ipv4 ${ipv6:-(no IPv6)}"

info "2/3 DNS records"
case "$(jq -r .dns <<< "$vars")" in
  cloudflare)
    dns="$ROOT/infra/dns/cloudflare"
    jq '{mail: .}' <<< "$vars" > "$dns/settings.auto.tfvars.json"
    jq -n --arg v4 "$ipv4" --arg v6 "$ipv6" '{server: {ipv4: $v4, ipv6: $v6}}' \
      > "$dns/server.auto.tfvars.json"
    tofu -chdir="$dns" init -input=false > /dev/null
    if [[ "${DNS_PREFLIGHT:-}" != skip ]]; then
      # Records we want (host A/AAAA + generated), and the IDs of those
      # already managed by Terraform, which are therefore not conflicts.
      jq --arg host "$(jq -r .hostname <<< "$vars")" --arg zone "$(jq -r .primaryDomain <<< "$vars")" \
         --arg v4 "$ipv4" --arg v6 "$ipv6" \
         '.dnsRecords + [{domain: $zone, type: "A", name: $host, value: $v4}]
                      + (if $v6 == "" then [] else [{domain: $zone, type: "AAAA", name: $host, value: $v6}] end)' \
         <<< "$vars" > "$dns/.preflight-desired.json"
      tofu -chdir="$dns" show -json \
        | jq '[.values.root_module.resources[]? | select(.type == "cloudflare_dns_record") | .values.id]' \
        > "$dns/.preflight-managed.json"
      python3 "$ROOT/scripts/dns-preflight.py" "$dns/.preflight-desired.json" "$dns/.preflight-managed.json"
    fi
    tofu -chdir="$dns" apply
    ;;
  manual)
    echo "Create these records with your DNS provider (also: just dns):"
    "$ROOT/scripts/dns.sh"
    read -rp "Press enter once they are published... "
    ;;
  *) die "unknown dns setting" ;;
esac

if jq -e .providerInfo.reverseDnsNeedsForwardDns <<< "$vars" > /dev/null; then
  info "3/3 Reverse DNS (waiting for $(fqdn) to resolve to $ipv4)"
  for _ in $(seq 60); do
    [[ "$(dig +short A "$(fqdn)" @1.1.1.1 | tail -n1)" == "$ipv4" ]] && break
    sleep 10
  done
  tofu -chdir="$server" apply -var dns_ready=true
else
  info "3/3 Reverse DNS was handled in step 1"
fi

# The (encrypted) state belongs in git: without it, the next apply from
# another machine would create a second server.
git add infra/servers/*/terraform.tfstate infra/dns/*/terraform.tfstate 2> /dev/null || true
info "Terraform state staged in git (encrypted); commit it."

note="$(jq -r .providerInfo.afterApply <<< "$vars")"
if [[ -n "$note" ]]; then
  echo
  echo "ACTION NEEDED: $note" | sed -e "s/{ipv4}/$ipv4/g" -e "s/{fqdn}/$(fqdn)/g"
fi
echo
echo "Next: just install"
