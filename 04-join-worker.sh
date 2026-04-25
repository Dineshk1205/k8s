#!/bin/bash
#===============================================================================
# Script 4/4: join-worker.sh — Run on worker nodes 
# K8s 1.35.3 HA | RHEL 10 | kubeadm join as worker
#===============================================================================
set -euo pipefail

[[ $EUID -ne 0 ]] && echo "Run as root" && exit 1

echo ""
echo "Paste the WORKER join command (add --cri-socket unix:///run/containerd/containerd.sock if missing):"
echo ""
read -p "> " JOIN_CMD

[[ -z "$JOIN_CMD" ]] && echo "No command provided" && exit 1
[[ ! "$JOIN_CMD" == *"cri-socket"* ]] && JOIN_CMD="${JOIN_CMD} --cri-socket unix:///run/containerd/containerd.sock"

eval ${JOIN_CMD}

echo ""
echo "Done. Run on control0:"
echo "  kubectl get nodes"
echo "  kubectl label node $(hostname -f) node-role.kubernetes.io/worker=worker"
