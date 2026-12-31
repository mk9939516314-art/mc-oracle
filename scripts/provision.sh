#!/usr/bin/env bash
set -uo pipefail
T="$OCI_TENANCY"
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
export SUPPRESS_LABEL_WARNING=True

echo "== auth check =="
if ! AD_JSON=$(oci iam availability-domain list --compartment-id "$T" 2>&1); then
  echo "$AD_JSON" | head -30
  echo "::error title=OCI::$(echo "$AD_JSON" | tr -d '\n' | cut -c1-600)"
  echo "!! Oracle login/account problem (account setup abhi pending ho sakta hai, ya key/ID galat)"
  exit 1
fi
AD=$(echo "$AD_JSON" | sed -n '/^{/,$p' | jq -r '.data[0].name')
[ -z "$AD" ] || [ "$AD" = "null" ] && { echo "::error title=AD::availability domain nahi mila"; exit 1; }
echo "AD: $AD"

print_ip() {
  IID="$1"
  IP=$(oci compute instance list-vnics --instance-id "$IID" 2>/dev/null | jq -r '.data[0]."public-ip"')
  echo "SERVER IP: $IP:25565"
  echo "created=1" >> "${GITHUB_OUTPUT:-/dev/null}"
  echo "::notice title=SERVER_IP::$IP:25565"
  { echo "## Minecraft server"; echo "IP: \`$IP:25565\`"; } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

LIST=$(oci compute instance list --compartment-id "$T" --display-name mc-server --all 2>/dev/null)
[ -z "$LIST" ] && LIST='{"data":[]}'
EXIST_ID=$(echo "$LIST" | jq -r '[.data[]? | select(."lifecycle-state" != "TERMINATED" and ."lifecycle-state" != "TERMINATING")][0].id // empty')
if [ -n "$EXIST_ID" ]; then
  echo "VM pehle se hai: $EXIST_ID"; print_ip "$EXIST_ID"; exit 0
fi

echo "== network =="
VCN_ID=$(oci network vcn list --compartment-id "$T" --display-name mc-vcn --all 2>/dev/null | jq -r '.data[0].id // empty')
if [ -z "$VCN_ID" ]; then
  VCN_ID=$(oci network vcn create --compartment-id "$T" --cidr-block 10.0.0.0/16 --display-name mc-vcn --wait-for-state AVAILABLE | jq -r '.data.id')
fi
echo "VCN: $VCN_ID"
VCN=$(oci network vcn get --vcn-id "$VCN_ID")
RT=$(echo "$VCN" | jq -r '.data."default-route-table-id"')
SL=$(echo "$VCN" | jq -r '.data."default-security-list-id"')

IGW=$(oci network internet-gateway list --compartment-id "$T" --vcn-id "$VCN_ID" 2>/dev/null | jq -r '.data[0].id // empty')
if [ -z "$IGW" ]; then
  IGW=$(oci network internet-gateway create --compartment-id "$T" --vcn-id "$VCN_ID" --is-enabled true --display-name mc-igw --wait-for-state AVAILABLE | jq -r '.data.id')
fi
oci network route-table update --rt-id "$RT" --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW\"}]" --force >/dev/null

cat > rules.json <<EOF
[
{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":22,"max":22}}},
{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":80,"max":80}}},
{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":443,"max":443}}},
{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":2022,"max":2022}}},
{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":8080,"max":8080}}},
{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":25565,"max":25600}}},
{"source":"0.0.0.0/0","protocol":"17","isStateless":false,"udpOptions":{"destinationPortRange":{"min":25565,"max":25600}}},
{"source":"0.0.0.0/0","protocol":"17","isStateless":false,"udpOptions":{"destinationPortRange":{"min":19132,"max":19132}}},
{"source":"0.0.0.0/0","protocol":"1","isStateless":false,"icmpOptions":{"type":3,"code":4}}
]
EOF
oci network security-list update --security-list-id "$SL" --ingress-security-rules file://rules.json --force >/dev/null

SUBNET=$(oci network subnet list --compartment-id "$T" --vcn-id "$VCN_ID" --display-name mc-subnet 2>/dev/null | jq -r '.data[0].id // empty')
if [ -z "$SUBNET" ]; then
  SUBNET=$(oci network subnet create --compartment-id "$T" --vcn-id "$VCN_ID" --cidr-block 10.0.1.0/24 --display-name mc-subnet --route-table-id "$RT" --security-list-ids "[\"$SL\"]" --wait-for-state AVAILABLE | jq -r '.data.id')
fi
echo "Subnet: $SUBNET"

IMG=$(oci compute image list --compartment-id "$T" --operating-system "Canonical Ubuntu" --operating-system-version "22.04" --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC --all 2>/dev/null | jq -r '.data[0].id // empty')
[ -z "$IMG" ] && { echo "Ubuntu image nahi mili"; exit 1; }
echo "Image: $IMG"
IMG_X86=$(oci compute image list --compartment-id "$T" --operating-system "Canonical Ubuntu" --operating-system-version "22.04" --shape VM.Standard.E2.1.Micro --sort-by TIMECREATED --sort-order DESC --all 2>/dev/null | jq -r '.data[0].id // empty')
echo "Image x86: $IMG_X86"
[ -z "$IMG_X86" ] && echo "::notice title=MICRO::x86 Ubuntu image nahi mili"

sed -e "s|__CONTROL_URL__|$CONTROL_URL|g" -e "s|__PANEL_PUBKEY__|$PANEL_PUBKEY|g" -e "s|__DUCKDNS_TOKEN__|$DUCKDNS_TOKEN|g" -e "s|__ADMIN_PASS__|$PTERO_ADMIN_PASS|g" scripts/cloud-init.sh > /tmp/cloud-init.sh
echo "$ADMIN_SSH_PUBKEY" > /tmp/admin.pub

echo "== VM launch (capacity na ho to chhota size + retry) =="
END=$((SECONDS+${RETRY_SECONDS:-19500}))
while [ $SECONDS -lt $END ]; do
  for CFG in "2 12" "1 6"; do
    set -- $CFG; OC=$1; MEM=$2
    OUT=$(oci --no-retry compute instance launch --compartment-id "$T" --availability-domain "$AD" --shape VM.Standard.A1.Flex \
      --shape-config "{\"ocpus\":$OC,\"memoryInGBs\":$MEM}" --image-id "$IMG" --subnet-id "$SUBNET" --assign-public-ip true \
      --display-name mc-server --boot-volume-size-in-gbs 100 --user-data-file /tmp/cloud-init.sh --ssh-authorized-keys-file /tmp/admin.pub --wait-for-state RUNNING 2>&1)
    RC=$?
    if [ $RC -eq 0 ]; then
      IID=$(echo "$OUT" | sed -n '/^{/,$p' | jq -r '.data.id' 2>/dev/null)
      if [ -z "$IID" ] || [ "$IID" = "null" ]; then IID=$(echo "$OUT" | grep -o 'ocid1.instance[^"]*' | head -1); fi
      echo "VM ban gayi ($OC CPU, $MEM GB): $IID"
      echo "::notice title=VM::VM ban gayi ($OC CPU / $MEM GB)"
      sleep 20; print_ip "$IID"; exit 0
    fi
    if echo "$OUT" | grep -qiE "out of (host )?capacity|TooManyRequests|InternalError"; then
      echo "$(date +%T) $OC CPU/$MEM GB: capacity nahi"; if echo "$OUT" | grep -qi TooManyRequests; then sleep 30; fi; continue
    fi
    echo "$OUT" | head -30
    echo "::error title=LAUNCH::$(echo "$OUT" | tr -d '\n' | cut -c1-700)"
    exit 1
  done
  if [ -n "${IMG_X86:-}" ] && [ "${NO_MICRO:-0}" != "1" ]; then
    OUT=$(oci --no-retry compute instance launch --compartment-id "$T" --availability-domain "$AD" --shape VM.Standard.E2.1.Micro \
      --image-id "$IMG_X86" --subnet-id "$SUBNET" --assign-public-ip true --display-name mc-server \
      --boot-volume-size-in-gbs 50 --user-data-file /tmp/cloud-init.sh --ssh-authorized-keys-file /tmp/admin.pub --wait-for-state RUNNING 2>&1)
    RC=$?
    if [ $RC -eq 0 ]; then
      IID=$(echo "$OUT" | sed -n '/^{/,$p' | jq -r '.data.id' 2>/dev/null)
      if [ -z "$IID" ] || [ "$IID" = "null" ]; then IID=$(echo "$OUT" | grep -o 'ocid1.instance[^"]*' | head -1); fi
      echo "::notice title=VM::Chhoti x86 VM (1 GB) ban gayi"
      sleep 20; print_ip "$IID"; exit 0
    fi
    if echo "$OUT" | grep -qiE "out of (host )?capacity|TooManyRequests|InternalError"; then
      echo "::notice title=MICRO::x86 micro VM bhi out of capacity"
    else
      echo "::error title=MICRO::$(echo "$OUT" | tr -d '\n' | cut -c1-700)"; exit 1
    fi
  fi
  sleep 8
done
echo "::notice title=STATUS::Out of capacity (2/12 aur 1/6 dono try kiye), scheduled run dobara try karegi"
exit 0
