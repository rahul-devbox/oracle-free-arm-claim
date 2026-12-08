#!/usr/bin/env bash
# Claim the Oracle Always Free ARM server (VM.Standard.A1.Flex, 2 OCPU / 12 GB).
# Oracle Cloud Shell (already authenticated):
#   nohup bash claim-a1.sh > claim.log 2>&1 &   then: tail -f claim.log
# GitHub Actions: see .github/workflows/claim.yml (OCI API key in secrets, MAX_ATTEMPTS per run).
# Safe to re-run: reuses the existing network and stops if the server already exists.
# Exit codes: 0 = server exists/created, 3 = no capacity yet (try again later), 1 = error.
set -u

NAME="${NAME:-interviewgpt-web}"
OCPUS="${OCPUS:-2}"          # Always Free max (2026): 2 OCPU
MEM="${MEM:-12}"             # Always Free max (2026): 12 GB
# Sizes to alternate between ("OCPU:GB"). Smaller slots free up more often; a 1/6 server
# can be resized to 2/12 later for free.
SIZES="${SIZES:-$OCPUS:$MEM 1:6}"
BOOT_GB="${BOOT_GB:-100}"    # of the 200 GB free block storage
WAIT="${WAIT:-60}"           # seconds between attempts (lower = rate-limit errors)
MAX_ATTEMPTS="${MAX_ATTEMPTS:-0}"  # 0 = keep trying forever
SSH_KEY="${SSH_KEY:-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK929scCUYSXc6C/YKlrwRZh5ajwF4AB5RkGrAPRjTjs interviewgpt-oracle}"

C="${OCI_TENANCY:?OCI_TENANCY not set (run in Oracle Cloud Shell or set it)}"
q() { oci "$@" --raw-output 2>/dev/null; }
# Hide account IDs in public GitHub Actions logs.
mask() { [ -n "${GITHUB_ACTIONS:-}" ] && [ -n "${1:-}" ] && echo "::add-mask::$1"; return 0; }
done_ok() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "created=true" >> "$GITHUB_OUTPUT"; exit 0; }
mask "$C"

# Fail fast (with the real error) if Oracle login does not work.
if ! AUTH=$(oci iam availability-domain list -c "$C" --query 'data[0].name' --raw-output 2>&1); then
  echo "Oracle login failed:"
  echo "$AUTH" | grep -v '^Warning' | sed -E 's/ocid1\.[A-Za-z0-9._-]+/ocid1.***/g' | tail -8
  exit 1
fi

# Stop if the server already exists (never create two).
EXISTING=$(q compute instance list -c "$C" --display-name "$NAME" \
  --query 'data[?"lifecycle-state"!=`TERMINATED`] | [0].id')
if [ -n "$EXISTING" ] && [ "$EXISTING" != "null" ]; then
  mask "$EXISTING"; echo "Server '$NAME' already exists: $EXISTING"; done_ok
fi

# Network: reuse igpt-vcn if present, otherwise create VCN + internet gateway + public subnet.
VCN=$(q network vcn list -c "$C" --display-name igpt-vcn --query 'data[0].id')
if [ -z "$VCN" ] || [ "$VCN" = "null" ]; then
  echo "Creating network..."
  VCN=$(q network vcn create -c "$C" --cidr-blocks '["10.0.0.0/16"]' --display-name igpt-vcn \
    --dns-label igptvcn --wait-for-state AVAILABLE --query data.id)
  IGW=$(q network internet-gateway create -c "$C" --vcn-id "$VCN" --is-enabled true \
    --display-name igpt-igw --wait-for-state AVAILABLE --query data.id)
  RT=$(q network vcn get --vcn-id "$VCN" --query 'data."default-route-table-id"')
  oci network route-table update --rt-id "$RT" --force --route-rules \
    "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW\"}]" >/dev/null
  SL=$(q network vcn get --vcn-id "$VCN" --query 'data."default-security-list-id"')
  oci network security-list update --security-list-id "$SL" --force --ingress-security-rules '[
    {"protocol":"6","source":"0.0.0.0/0","tcpOptions":{"destinationPortRange":{"min":22,"max":22}}},
    {"protocol":"6","source":"0.0.0.0/0","tcpOptions":{"destinationPortRange":{"min":80,"max":80}}},
    {"protocol":"6","source":"0.0.0.0/0","tcpOptions":{"destinationPortRange":{"min":443,"max":443}}},
    {"protocol":"1","source":"0.0.0.0/0","icmpOptions":{"type":3,"code":4}}]' >/dev/null
  q network subnet create -c "$C" --vcn-id "$VCN" --cidr-block 10.0.0.0/24 \
    --display-name igpt-public --dns-label pub --wait-for-state AVAILABLE --query data.id >/dev/null
fi
SUBNET=$(q network subnet list -c "$C" --vcn-id "$VCN" --query 'data[0].id')

# Latest Ubuntu 24.04 (full, ARM) image for A1.
IMG=$(q compute image list -c "$C" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
  --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC \
  --query "data[?!contains(\"display-name\", 'Minimal')] | [0].id")

ADS=$(q iam availability-domain list -c "$C" --query 'join(`" "`, data[].name)')
mask "$VCN"; mask "$SUBNET"; mask "$IMG"; for a in $ADS; do mask "$a"; done
echo "Network: $SUBNET"
echo "Image:   $IMG"
echo "ADs:     $ADS"
[ -n "$SUBNET" ] && [ "$SUBNET" != "null" ] && [ -n "$IMG" ] && [ "$IMG" != "null" ] || { echo "Setup failed"; exit 1; }

set -- $SIZES; NSIZES=$#
n=0
while true; do
  for AD in $ADS; do
    n=$((n+1))
    i=$(( (n-1) % NSIZES + 1 )); eval "SZ=\${$i}"
    OCPUS=${SZ%%:*}; MEM=${SZ##*:}
    OUT=$(oci --no-retry compute instance launch -c "$C" --availability-domain "$AD" \
      --shape VM.Standard.A1.Flex --shape-config "{\"ocpus\":$OCPUS,\"memoryInGBs\":$MEM}" \
      --image-id "$IMG" --subnet-id "$SUBNET" --assign-public-ip true \
      --display-name "$NAME" --boot-volume-size-in-gbs "$BOOT_GB" \
      --metadata "{\"ssh_authorized_keys\":\"$SSH_KEY\"}" 2>&1)
    if echo "$OUT" | grep -q '"lifecycle-state"'; then
      ID=$(echo "$OUT" | grep -m1 '"id": "ocid1.instance' | cut -d'"' -f4)
      mask "$ID"
      echo "$(date '+%F %T') SUCCESS after $n attempts ($OCPUS OCPU / $MEM GB): $ID"
      [ -n "${GITHUB_OUTPUT:-}" ] && echo "size=$OCPUS OCPU / $MEM GB" >> "$GITHUB_OUTPUT"
      echo "Waiting for public IP..."
      sleep 90
      IP=$(q compute instance list-vnics --instance-id "$ID" --query 'data[0]."public-ip"')
      mask "$IP"; echo "Public IP: $IP (also shown in the Oracle console)"
      done_ok
    fi
    MSG=$(echo "$OUT" | grep -oE 'Out of host capacity|TooManyRequests|LimitExceeded|"message": "[^"]*"' | head -1)
    [ -z "$MSG" ] && MSG=$(echo "$OUT" | tail -1 | sed -E 's/ocid1\.[A-Za-z0-9._-]+/ocid1.***/g' | cut -c1-160)
    echo "$(date '+%F %T') try $n [$OCPUS/$MEM]: $MSG"
    case "$MSG" in *LimitExceeded*) echo "Free limit reached (server may already exist). Stopping."; exit 1;; esac
    if [ "$MAX_ATTEMPTS" -gt 0 ] && [ "$n" -ge "$MAX_ATTEMPTS" ]; then
      echo "No capacity yet after $n attempts. Will try again on the next run."; exit 3
    fi
  done
  sleep "$WAIT"
done
