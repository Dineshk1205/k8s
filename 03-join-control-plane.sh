#!/bin/bash
#===============================================================================
# Script 3/4: join-control-plane.sh — Run on control2  and control3 (
# K8s 1.35.3 HA | RHEL 10 | kube-vip manifest + kubeadm join
#===============================================================================
set -euo pipefail

[[ $EUID -ne 0 ]] && echo "Run as root" && exit 1

VIP="172.16.16.190"
VIP_FQDN="kubevip.azurelocal.lab"
INTERFACE="ens33"
NODE_IP=$(ip -4 addr show ${INTERFACE} | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -1)

[[ -z "$NODE_IP" ]] && echo "Cannot detect IP on ${INTERFACE}" && exit 1

case "$NODE_IP" in
    172.16.16.192|172.16.16.193) ;;                                        # Update with contol plane Ip's
    172.16.16.191) echo "This is control0 — use 02-init-control0.sh" && exit 1 ;;
    *) echo "IP ${NODE_IP} is not a control plane node" && exit 1 ;;
esac

KVVERSION=$(ctr image ls -q 2>/dev/null | grep kube-vip | head -1 | sed 's|.*/kube-vip:||')
if [[ -z "$KVVERSION" ]]; then
    KVVERSION=$(curl -sL https://api.github.com/repos/kube-vip/kube-vip/releases | grep '"tag_name"' | head -1 | awk -F'"' '{print $4}')
    ctr image pull ghcr.io/kube-vip/kube-vip:${KVVERSION}
fi

# --- 1. kube-vip manifest ---
# Uses admin.conf (not super-admin.conf — only exists on init node)
# hostAliases points to THIS node's IP
echo ">>> Writing kube-vip manifest (node=${NODE_IP})"
mkdir -p /etc/kubernetes/manifests/
cat <<EOF > /etc/kubernetes/manifests/kube-vip.yaml
apiVersion: v1
kind: Pod
metadata:
  name: kube-vip
  namespace: kube-system
spec:
  containers:
  - args:
    - manager
    env:
    - name: vip_arp
      value: "true"
    - name: port
      value: "6443"
    - name: vip_interface
      value: "${INTERFACE}"
    - name: vip_cidr
      value: "32"
    - name: cp_enable
      value: "true"
    - name: cp_namespace
      value: "kube-system"
    - name: vip_ddns
      value: "false"
    - name: svc_enable
      value: "true"
    - name: vip_leaderelection
      value: "true"
    - name: vip_leaseduration
      value: "5"
    - name: vip_renewdeadline
      value: "3"
    - name: vip_retryperiod
      value: "1"
    - name: address
      value: "${VIP}"
    - name: prometheus_server
      value: ":2112"
    image: ghcr.io/kube-vip/kube-vip:${KVVERSION}
    imagePullPolicy: IfNotPresent
    name: kube-vip
    resources: {}
    securityContext:
      capabilities:
        add:
        - NET_ADMIN
        - NET_RAW
    volumeMounts:
    - mountPath: /.kube/config
      name: kubeconfig
  hostAliases:
  - ip: "${NODE_IP}"
    hostnames:
    - "${VIP_FQDN}"
  hostNetwork: true
  volumes:
  - hostPath:
      path: /etc/kubernetes/admin.conf
    name: kubeconfig
EOF

# --- 2. Join ---
echo ""
echo "Paste the CONTROL PLANE join command (add --cri-socket unix:///run/containerd/containerd.sock if missing):"
echo ""
read -p "> " JOIN_CMD

[[ -z "$JOIN_CMD" ]] && echo "No command provided" && exit 1
[[ ! "$JOIN_CMD" == *"cri-socket"* ]] && JOIN_CMD="${JOIN_CMD} --cri-socket unix:///run/containerd/containerd.sock"

eval ${JOIN_CMD}

# --- 3. kubectl ---
mkdir -p /root/.kube
cp -f /etc/kubernetes/admin.conf /root/.kube/config

echo ""
echo "Done. Verify from control0: kubectl get nodes && kubectl get pods -n kube-system | grep kube-vip"
