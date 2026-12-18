#!/bin/bash

set -ex
source /etc/ceph/nvmeof.env
source "$(dirname "$0")/nvmeof_helpers.sh"

# install yq
wget https://github.com/mikefarah/yq/releases/latest/download/yq_linux_amd64 -O /tmp/yq && chmod +x /tmp/yq

# MTLS_BUG repro: report plain reconfigs (instead of redeploy) since $1 and gateways that are down
check_mtls_bug() {
    local since=$1 where=$2 log d
    log=$(ceph log last 10000 info cephadm | awk -v since="$since" '$1 >= since')
    for d in $(echo "$log" | grep -F 'chose new action reconfig (was )' | grep -oE 'nvmeof\.[^ ]+' | sort -u); do
        echo "MTLS_BUG: $where: cephadm chose a plain reconfig (not redeploy) for $d"
        echo "$log" | grep -qF "Deploying daemon $d " ||
            echo "MTLS_BUG: $where: $d was not redeployed since $since, so /certs/mtls is not mounted"
    done
    ceph orch ps --service-name nvmeof.mypool.mygroup0 --refresh > /dev/null
    sleep 15
    ceph orch ps --service-name nvmeof.mypool.mygroup0 --format json |
        jq -r '.[] | select(.status_desc != "running") | "\(.daemon_name) is \(.status_desc)"' |
        sed "s/^/MTLS_BUG: $where: gateway /"
}

# CASE 1: certs in spec file (server/client + root CA)
echo "[nvmeof.mtls] Starting test with certs in spec file (server/client + root CA)"

# create mtls spec files
ceph orch ls nvmeof --export > /tmp/gw-conf-original.yaml
sudo /tmp/yq ".spec.enable_auth=true | \
    .spec.root_ca_cert=\"mountcert\" | \
    .spec.client_cert = load_str(\"/etc/ceph/client.crt\") | \
    .spec.client_key = load_str(\"/etc/ceph/client.key\") | \
    .spec.server_cert = load_str(\"/etc/ceph/server.crt\") | \
    .spec.server_key = load_str(\"/etc/ceph/server.key\")" /tmp/gw-conf-original.yaml > /tmp/gw-conf-with-mtls.yaml
cp /tmp/gw-conf-original.yaml /tmp/gw-conf-without-mtls.yaml 
sudo /tmp/yq '.spec.enable_auth=false' -i /tmp/gw-conf-without-mtls.yaml

# deploy mtls
cat /tmp/gw-conf-with-mtls.yaml
since=$(date -u +%Y-%m-%dT%H:%M:%S)
ceph orch apply -i /tmp/gw-conf-with-mtls.yaml
# MTLS_BUG repro (bug 1): let cephadm act on the spec alone. A plain reconfig crashes
# a gateway, which hits systemd's start limit after ~65s. The redeploy below recovers it.
sleep 90
check_mtls_bug "$since" "case1 apply only"
redeploy_and_wait nvmeof.mypool.mygroup0

# check certs/keys
ceph orch certmgr cert ls --include-cephadm-signed
ceph orch certmgr key ls --include-cephadm-generated-keys

# test
echo "[nvmeof.mtls] testing with mtls"
IFS=',' read -ra gateway_ips <<< "$NVMEOF_GATEWAY_IP_ADDRESSES"
for i in "${!gateway_ips[@]}"
do
    ip="${gateway_ips[i]}"
    sudo podman run -v /etc/ceph/server.crt:/server.crt:z -v /etc/ceph/client.crt:/client.crt:z \
        -v /etc/ceph/client.key:/client.key:z  \
        -it $NVMEOF_CLI_IMAGE --server-address $ip --server-port $NVMEOF_SRPORT \
        --client-key /client.key --client-cert /client.crt --server-cert /server.crt --format json subsystem list
done


# remove mtls
cat /tmp/gw-conf-without-mtls.yaml 
ceph orch apply -i /tmp/gw-conf-without-mtls.yaml
redeploy_and_wait nvmeof.mypool.mygroup0

# test
echo "[nvmeof.mtls] testing after removing mtls"
IFS=',' read -ra gateway_ips <<< "$NVMEOF_GATEWAY_IP_ADDRESSES"
for i in "${!gateway_ips[@]}"
do
    ip="${gateway_ips[i]}"
    retry ceph nvmeof subsystem list --server-address $ip
    sudo podman run -it $NVMEOF_CLI_IMAGE --server-address $ip --server-port $NVMEOF_SRPORT \
        --format json subsystem list
done

echo "[nvmeof.mtls] TEST PASSED with certs in spec file (server/client + root CA)"

# MTLS_BUG repro (bug 2): apply the inline-cert spec again and send the redeploy while
# cephadm is reconfiguring a gateway, so the scheduled redeploy gets cleared.
since=$(date -u +%Y-%m-%dT%H:%M:%S)
ceph orch apply -i /tmp/gw-conf-with-mtls.yaml
sleep 3
lost=0
redeploy_and_wait nvmeof.mypool.mygroup0 60 || lost=1
check_mtls_bug "$since" "case1 apply+redeploy"
if [ "$lost" -eq 1 ]; then
    echo "MTLS_BUG: case1 apply+redeploy: redeploy did not finish in 10 min (lost redeploy)"
    redeploy_and_wait nvmeof.mypool.mygroup0
fi
ceph orch apply -i /tmp/gw-conf-without-mtls.yaml
redeploy_and_wait nvmeof.mypool.mygroup0


# CASE 2: cephadm-signed cert (enable_auth=true, no certs)
echo "[nvmeof.mtls] Starting test with cephadm-signed cert (ssl=true + enable_auth=true, no certs)"

# deploy mtls with cephadm-signed certs
sudo /tmp/yq '.spec.enable_auth=true' /tmp/gw-conf-original.yaml > /tmp/gw-conf-cephadm-certs.yaml
cat /tmp/gw-conf-cephadm-certs.yaml
ceph orch apply -i /tmp/gw-conf-cephadm-certs.yaml
redeploy_and_wait nvmeof.mypool.mygroup0

# retrieve cephadm-generated client certs
ceph orch certmgr cert ls --include-cephadm-signed
ceph orch certmgr key ls --include-cephadm-generated-keys

SERVICE_NAME=$(ceph orch ps --daemon-type nvmeof --format json | jq -r '.[0].service_name')
NVMEOF_SERVER_CERT_NAME="cephadm-signed_${SERVICE_NAME}_cert"
NVMEOF_CLIENT_CERT_NAME="cephadm-signed_${SERVICE_NAME}__lbl__client_cert"
NVMEOF_CLIENT_KEY_NAME="cephadm-signed_${SERVICE_NAME}__lbl__client_key"
echo "Found nvmeof cert names: server_cert=$NVMEOF_SERVER_CERT_NAME, client_cert=$NVMEOF_CLIENT_CERT_NAME, client_key=$NVMEOF_CLIENT_KEY_NAME"

# test
echo "[nvmeof.mtls] testing with cephadm-signed mtls"
IFS=',' read -ra gateway_ips <<< "$NVMEOF_GATEWAY_IP_ADDRESSES"
for i in "${!gateway_ips[@]}"
do
    ip="${gateway_ips[i]}"
    HOST=$(ceph orch host ls --format json | jq -r --arg ip "$ip" '.[] | select(.addr == $ip) | .hostname')

    ceph orch certmgr cert get $NVMEOF_SERVER_CERT_NAME --hostname $HOST > /tmp/cephadm_server.crt
    ceph orch certmgr cert get $NVMEOF_CLIENT_CERT_NAME --hostname $HOST > /tmp/cephadm_client.crt
    ceph orch certmgr key get $NVMEOF_CLIENT_KEY_NAME --service-name $SERVICE_NAME --hostname $HOST > /tmp/cephadm_client.key

    retry ceph nvmeof subsystem list --server-address $ip
    sudo podman run -v /tmp/cephadm_server.crt:/server.crt:z -v /tmp/cephadm_client.crt:/client.crt:z \
        -v /tmp/cephadm_client.key:/client.key:z  \
        -it $NVMEOF_CLI_IMAGE --server-address $ip --server-port $NVMEOF_SRPORT \
        --client-key /client.key --client-cert /client.crt --server-cert /server.crt --format json subsystem list

    set +e
    sudo podman run -it $NVMEOF_CLI_IMAGE --server-address $ip --server-port $NVMEOF_SRPORT --format json subsystem list
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
        echo "[nvmeof.mtls] ERROR: container CLI unexpectedly succeeded (exit code 0) without certs"
        exit 1
    fi
    echo "[nvmeof.mtls] container CLI correctly failed (exit code $rc) without certs, as expected"
done

# remove mtls
ceph orch apply -i /tmp/gw-conf-without-mtls.yaml
redeploy_and_wait nvmeof.mypool.mygroup0

# test
echo "[nvmeof.mtls] testing after removing cephadm-signed mtls"
IFS=',' read -ra gateway_ips <<< "$NVMEOF_GATEWAY_IP_ADDRESSES"
for i in "${!gateway_ips[@]}"
do
    ip="${gateway_ips[i]}"
    retry ceph nvmeof subsystem list --server-address $ip
    sudo podman run -it $NVMEOF_CLI_IMAGE --server-address $ip --server-port $NVMEOF_SRPORT \
        --format json subsystem list
done

echo "[nvmeof.mtls] TEST PASSED with cephadm-signed cert (enable_auth=true, no certs)"
