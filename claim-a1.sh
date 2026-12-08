#!/usr/bin/env bash
# Claim the Oracle Always Free ARM server (VM.Standard.A1.Flex, 2 OCPU / 12 GB, or 1 / 6 as a fallback).
# Oracle Cloud Shell (already authenticated):
#   nohup bash claim-a1.sh > claim.log 2>&1 &   then: tail -f claim.log
# GitHub Actions: see .github/workflows/claim.yml (OCI API key in secrets, RUN_MINUTES per run).
# Safe to re-run: reuses the network, and stops if an ARM server already exists (never creates two).
# Exit codes: 0 = server exists/created, 3 = not yet (no capacity or Oracle unreachable): try again.
set -u

NAME="${NAME:-interviewgpt-web}"
OCPUS="${OCPUS:-2}"          # Always Free max (2026): 2 OCPU
MEM="${MEM:-12}"             # Always Free max (2026): 12 GB
# Sizes to alternate between ("OCPU:GB"). Smaller slots free up more often; a 1/6 server
# can be resized to 2/12 later for free.
SIZES="${SIZES:-$OCPUS:$MEM 1:6}"
BOOT_GB="${BOOT_GB:-100}"    # of the 200 GB free block storage
WAIT="${WAIT:-60}"           # seconds between attempts (lower = rate-limit errors)
RUN_MINUTES="${RUN_MINUTES:-0}"  # stop this run after N minutes (0 = keep trying forever)
SSH_KEY="${SSH_KEY:-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK929scCUYSXc6C/YKlrwRZh5ajwF4AB5RkGrAPRjTjs interviewgpt-oracle}"
SHAPE=VM.Standard.A1.Flex

C="${OCI_TENANCY:?OCI_TENANCY not set (run in Oracle Cloud Shell or set it)}"
START=$(date +%s)
ERR=$(mktemp)

# Hide account IDs in public GitHub Actions logs.
mask() { [ -n "${GITHUB_ACTIONS:-}" ] && [ -n "${1:-}" ] && echo "::add-mask::$1"; return 0; }
out() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "$1" >> "$GITHUB_OUTPUT"; return 0; }
done_ok() { out "created=true"; exit 0; }
later() { echo "$1 Will try again on the next run."; exit 3; }
attention() { echo "ATTENTION: $1"; out "attention=$1"; }
clean() { grep -v '^Warning' | sed -E 's/ocid1\.[A-Za-z0-9._-]+/ocid1.***/g'; }
time_up() { [ "$RUN_MINUTES" -gt 0 ] && [ $(( $(date +%s) - START )) -ge $(( RUN_MINUTES * 60 )) ]; }
empty() { [ -z "${1:-}" ] || [ "$1" = "null" ]; }
mask "$C"

# Read/setup call that must succeed: retries with backoff (~12 min) instead of giving up on a hiccup.
need() {
  local t v
  for t in 1 2 3 4 5 6 7 8; do
    if v=$(timeout 120 oci "$@" --raw-output 2>"$ERR"); then printf '%s' "$v"; return 0; fi
    echo "$(date '+%F %T') Oracle call failed (try $t/8): $(clean <"$ERR" | tail -2 | tr '\n' ' ' | cut -c1-200)" >&2
    sleep $(( t * 20 ))
  done
  return 1
}

# Any ARM server already there (any name), or one with our name? Never create a second.
existing() {
  need compute instance list -c "$C" --all --query \
    "data[?\"lifecycle-state\"!='TERMINATED' && \"lifecycle-state\"!='TERMINATING' && (shape=='$SHAPE' || \"display-name\"=='$NAME')] | [0].id"
}

if ! ADS=$(need iam availability-domain list -c "$C" --query 'join(`" "`, data[].name)'); then
  attention "Oracle login keeps failing. Check the API key in Oracle and the 4 repo secrets."
  later "Could not log in to Oracle."
fi
EXISTING=$(existing) || later "Could not check for an existing server."
if ! empty "$EXISTING"; then
  mask "$EXISTING"; echo "An ARM server already exists: $EXISTING"; done_ok
fi

# Network: reuse igpt-vcn if present, otherwise create VCN + internet gateway + public subnet.
VCN=$(need network vcn list -c "$C" --display-name igpt-vcn --query 'data[0].id') || later "Could not read networks."
if empty "$VCN"; then
  echo "Creating network..."
  VCN=$(need network vcn create -c "$C" --cidr-blocks '["10.0.0.0/16"]' --display-name igpt-vcn \
    --dns-label igptvcn --wait-for-state AVAILABLE --query data.id) || later "Could not create the network."
  IGW=$(need network internet-gateway create -c "$C" --vcn-id "$VCN" --is-enabled true \
    --display-name igpt-igw --wait-for-state AVAILABLE --query data.id) || later "Could not create the gateway."
  RT=$(need network vcn get --vcn-id "$VCN" --query 'data."default-route-table-id"') || later "Could not read the route table."
  need network route-table update --rt-id "$RT" --force --route-rules \
    "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW\"}]" >/dev/null || later "Could not set the route."
  SL=$(need network vcn get --vcn-id "$VCN" --query 'data."default-security-list-id"') || later "Could not read the security list."
  need network security-list update --security-list-id "$SL" --force --ingress-security-rules '[
    {"protocol":"6","source":"0.0.0.0/0","tcpOptions":{"destinationPortRange":{"min":22,"max":22}}},
    {"protocol":"6","source":"0.0.0.0/0","tcpOptions":{"destinationPortRange":{"min":80,"max":80}}},
    {"protocol":"6","source":"0.0.0.0/0","tcpOptions":{"destinationPortRange":{"min":443,"max":443}}},
    {"protocol":"1","source":"0.0.0.0/0","icmpOptions":{"type":3,"code":4}}]' >/dev/null || later "Could not open ports."
fi
SUBNET=$(need network subnet list -c "$C" --vcn-id "$VCN" --query 'data[0].id') || later "Could not read subnets."
if empty "$SUBNET"; then
  SUBNET=$(need network subnet create -c "$C" --vcn-id "$VCN" --cidr-block 10.0.0.0/24 \
    --display-name igpt-public --dns-label pub --wait-for-state AVAILABLE --query data.id) || later "Could not create the subnet."
fi

# Latest Ubuntu 24.04 (full, ARM) image for A1.
IMG=$(need compute image list -c "$C" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
  --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC \
  --query "data[?!contains(\"display-name\", 'Minimal')] | [0].id") || later "Could not find the Ubuntu image."

mask "$VCN"; mask "$SUBNET"; mask "$IMG"; for a in $ADS; do mask "$a"; done
echo "Network: $SUBNET"
echo "Image:   $IMG"
echo "ADs:     $ADS"
if empty "$SUBNET" || empty "$IMG" || empty "$ADS"; then later "Setup incomplete."; fi

set -- $SIZES; NSIZES=$#
n=0; k=0; odd=0
while true; do
  for AD in $ADS; do
    time_up && later "No capacity yet after $n attempts."
    n=$((n+1))
    i=$(( k % NSIZES + 1 )); eval "SZ=\${$i}"
    OCPUS=${SZ%%:*}; MEM=${SZ##*:}
    OUT=$(timeout 120 oci --no-retry compute instance launch -c "$C" --availability-domain "$AD" \
      --shape "$SHAPE" --shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEM}" \
      --image-id "$IMG" --subnet-id "$SUBNET" --assign-public-ip true \
      --display-name "$NAME" --boot-volume-size-in-gbs "$BOOT_GB" \
      --metadata "{\"ssh_authorized_keys\":\"$SSH_KEY\"}" 2>&1)
    if echo "$OUT" | grep -q '"lifecycle-state"'; then
      ID=$(echo "$OUT" | grep -m1 '"id": "ocid1.instance' | cut -d'"' -f4)
      mask "$ID"
      echo "$(date '+%F %T') Oracle accepted try $n ($OCPUS OCPU / $MEM GB): $ID. Checking it starts..."
      STATE=""
      for t in $(seq 1 20); do
        sleep 30
        STATE=$(timeout 60 oci compute instance get --instance-id "$ID" --query 'data."lifecycle-state"' --raw-output 2>/dev/null)
        echo "  state: ${STATE:-unknown}"
        case "$STATE" in RUNNING|TERMINATED|TERMINATING) break;; esac
      done
      if [ "$STATE" = TERMINATED ] || [ "$STATE" = TERMINATING ]; then
        echo "Oracle cancelled the new server (capacity lost). Continuing."
        k=$((k+1)); continue
      fi
      echo "$(date '+%F %T') SUCCESS after $n attempts ($OCPUS OCPU / $MEM GB), state ${STATE:-unknown}"
      out "size=$OCPUS OCPU / $MEM GB"
      IP=$(timeout 60 oci compute instance list-vnics --instance-id "$ID" --query 'data[0]."public-ip"' --raw-output 2>/dev/null)
      mask "$IP"; echo "Public IP: $IP (also shown in the Oracle console)"
      done_ok
    fi
    MSG=$(echo "$OUT" | grep -oE 'Out of host capacity|TooManyRequests|LimitExceeded|"message": "[^"]*"' | head -1)
    [ -z "$MSG" ] && MSG=$(echo "$OUT" | clean | tail -1 | cut -c1-160)
    echo "$(date '+%F %T') try $n [$OCPUS/$MEM]: $MSG"
    case "$OUT" in
      *TooManyRequests*)
        sleep 30 ;;                 # rate limited: same size again, a bit later
      *"Out of host capacity"*|*InternalError*|*"Service Unavailable"*|*"Bad Gateway"*|*"timed out"*)
        k=$((k+1)); odd=0 ;;
      *LimitExceeded*)
        EXISTING=$(existing) || EXISTING=""
        if ! empty "$EXISTING"; then mask "$EXISTING"; echo "An ARM server exists now: $EXISTING"; done_ok; fi
        echo "LimitExceeded but no ARM server found. Continuing."
        k=$((k+1)) ;;
      *)
        k=$((k+1)); odd=$((odd+1))
        [ "$odd" -eq 10 ] && attention "Oracle keeps returning an unexpected error: $MSG" ;;
    esac
  done
  sleep "$WAIT"
done
