#!/bin/bash
#===============================================================================
# Script 2/4: init-control0.sh — Run on FIRST control plane only (control0)
# K8s 1.35.3 HA | RHEL 10 | containerd | kube-vip | Calico 3.30.7 | Headlamp
#===============================================================================
set -euo pipefail

[[ $EUID -ne 0 ]] && echo "Run as root/" && exit 1

# --- Configuration ---
VIP="172.16.16.190"
VIP_FQDN="kubevip.azurelocal.lab"
NODE_IP="172.16.16.191"
NODEFQDN="control0.azurelocal.lab"
NODE1_IP="172.16.16.192"
NODE1_FQDN="control1.azurelocal.lab"
NODE2_IP="172.16.16.193"
NODE2_FQDN="control2.azurelocal.lab"
INTERFACE="ens33"
K8S_VERSION="1.35.3"
CALICO_VERSION="v3.30.7"

KVVERSION=$(ctr image ls -q 2>/dev/null | grep kube-vip | head -1 | sed 's|.*/kube-vip:||')
if [[ -z "$KVVERSION" ]]; then
    KVVERSION=$(curl -sL https://api.github.com/repos/kube-vip/kube-vip/releases | grep '"tag_name"' | head -1 | awk -F'"' '{print $4}')
    ctr image pull ghcr.io/kube-vip/kube-vip:${KVVERSION}
fi

# --- 1. kube-vip manifest ---
echo ">>> Writing kube-vip manifest"
# Fixes: super-admin.conf (K8s 1.29+), mountPath /.kube/config (v1.1+), hostAliases (bootstrap)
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
      path: /etc/kubernetes/super-admin.conf
    name: kubeconfig
EOF

# --- 2. kubeadm init ---
echo ">>> Creating kubeadm config"
cat <<EOF > /root/kubeadm-config.yaml
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: ClusterConfiguration
kubernetesVersion: "${K8S_VERSION}"
controlPlaneEndpoint: "VIP_FQDN:6443"
networking:
  podSubnet: "10.244.0.0/16"
  serviceSubnet: "10.96.0.0/12"
apiServer:
  certSANs:
    - "${VIP_FQDN}"
    - "${NODE_FQDN}"
    - "${NODE1_FQDN}"
    - "${NODE2_FQDN}"
    - "${VIP}"
    - "${NODE_IP}"
    - "${NODE1_IP}"
    - "${NODE2-IP}"
---
apiVersion: kubeadm.k8s.io/v1beta4
kind: InitConfiguration
nodeRegistration:
  criSocket: unix:///run/containerd/containerd.sock
EOF

echo ">>> Running kubeadm init"
kubeadm init --config /root/kubeadm-config.yaml --upload-certs 2>&1 | tee /root/kubeadm-init-output.txt

# --- 3. kubectl ---
echo ">>> Configuring kubectl"
mkdir -p /root/.kube
cp -f /etc/kubernetes/admin.conf /root/.kube/config
chown root:root /root/.kube/config
grep -q "kubectl completion" /root/.bashrc 2>/dev/null || {
    echo 'source <(kubectl completion bash)' >> /root/.bashrc
    echo 'alias k=kubectl' >> /root/.bashrc
}

# --- 4. Wait for VIP ---
echo ">>> Waiting for VIP..."
for i in $(seq 1 12); do
    ip addr show ${INTERFACE} | grep -q "${VIP}" && break
    sleep 5
done

# --- 5. Calico ---
echo ">>> Installing Calico ${CALICO_VERSION}"
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/tigera-operator.yaml
kubectl wait --for=condition=Available deployment/tigera-operator -n tigera-operator --timeout=120s 2>/dev/null || sleep 30
# Wait for the operator to register its CRDs
echo ">>> Waiting for Tigera CRDs..."
for i in $(seq 1 30); do
    if kubectl get crd installations.operator.tigera.io >/dev/null 2>&1 && \
       kubectl get crd apiservers.operator.tigera.io >/dev/null 2>&1; then
        break
    fi
    sleep 5
done

cat <<EOF | kubectl apply -f -
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    ipPools:
    - name: default-ipv4-ippool
      blockSize: 26
      cidr: 10.244.0.0/16
      encapsulation: VXLANCrossSubnet
      natOutgoing: Enabled
      nodeSelector: all()
---
apiVersion: operator.tigera.io/v1
kind: APIServer
metadata:
  name: default
spec: {}
EOF

echo ">>> Waiting for Calico (up to 3 min)..."
sleep 30
kubectl wait --for=condition=Ready pod -l k8s-app=calico-node -n calico-system --timeout=180s 2>/dev/null || true

# --- 6. Metrics server ---
echo ">>> Installing metrics-server"
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system patch deployment metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'

# --- 7. Headlamp ---
echo ">>> Installing Helm"
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 2>/dev/null | bash

echo ">>> Installing Headlamp"
helm repo add headlamp https://kubernetes-sigs.github.io/headlamp/ --force-update
helm repo update
helm upgrade --install headlamp headlamp/headlamp \
    --namespace kube-system \
    --set service.type=NodePort \
    --set service.nodePort=30080 \
    --set config.enableHelm=true

# --- 8. Headlamp admin account ---
echo ">>> Creating Headlamp admin account"
cat <<EOF | kubectl apply -f -
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: headlamp-admin
  namespace: kube-system
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: headlamp-admin
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
- kind: ServiceAccount
  name: headlamp-admin
  namespace: kube-system
---
apiVersion: v1
kind: Secret
metadata:
  name: headlamp-admin-token
  namespace: kube-system
  annotations:
    kubernetes.io/service-account.name: headlamp-admin
type: kubernetes.io/service-account-token
EOF

sleep 5
HEADLAMP_TOKEN=$(kubectl get secret headlamp-admin-token -n kube-system -o jsonpath='{.data.token}' | base64 -d)

# --- Output ---
echo ""
echo "=============================================="
echo " CLUSTER INITIALIZED"
echo "=============================================="
echo ""
echo " API:       https://${VIP}:6443"
echo " Headlamp:  http://${VIP}:30080"
echo ""
echo " HEADLAMP TOKEN:"
echo " ${HEADLAMP_TOKEN}"
echo ""
echo " JOIN COMMANDS (also saved in /root/kubeadm-init-output.txt):"
echo ""
grep -A2 "control-plane --certificate-key" /root/kubeadm-init-output.txt || true
echo ""
grep -A1 "kubeadm join" /root/kubeadm-init-output.txt | tail -2 || true
echo ""
echo " Next: Run 03-join-control-plane.sh on control2 & control3"
echo "       Run 04-join-worker.sh on worker0"
