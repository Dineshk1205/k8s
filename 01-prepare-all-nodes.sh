#!/bin/bash
#===============================================================================
# prepare-all-nodes.sh — Run on ALL  nodes
#===============================================================================
set -euo pipefail

[[ $EUID -ne 0 ]] && echo "Run as root" && exit 1

echo ">>> SELinux → permissive"
setenforce 0 2>/dev/null || true
sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config 2>/dev/null || true

echo ">>> Disabling firewalld"
systemctl disable --now firewalld 2>/dev/null || true

echo ">>> Disabling swap"
swapoff -a
sed -i '/ swap / s/^/#/' /etc/fstab
systemctl disable --now zram-generator.service 2>/dev/null || true

echo ">>> Loading kernel modules"
cat <<EOF > /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter

echo ">>> Setting sysctl"
cat <<EOF > /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system > /dev/null 2>&1

echo ">>> Installing containerd"
dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo 2>/dev/null || true
dnf install -y containerd.io

mkdir -p /etc/containerd
containerd config default > /etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sed -i 's|sandbox_image = "registry.k8s.io/pause:.*"|sandbox_image = "registry.k8s.io/pause:3.10"|' /etc/containerd/config.toml
systemctl enable --now containerd

echo ">>> Installing kubeadm, kubelet, kubectl v1.35"
cat <<EOF > /etc/yum.repos.d/kubernetes.repo
[kubernetes]
name=Kubernetes
baseurl=https://pkgs.k8s.io/core:/stable:/v1.35/rpm/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/v1.35/rpm/repodata/repomd.xml.key
exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
EOF
dnf install -y kubelet kubeadm kubectl --disableexcludes=kubernetes
dnf install -y python3-dnf-plugin-versionlock 2>/dev/null || true
dnf versionlock add kubelet kubeadm kubectl 2>/dev/null || true
systemctl enable kubelet

echo ">>> Installing utilities"
dnf install -y iproute-tc conntrack-tools socat curl jq openssl

echo ">>> Pulling kube-vip image (control plane nodes)"
HOSTNAME=$(hostname -f)
if [[ "$HOSTNAME" != *"worker"* ]]; then
    KVVERSION=$(curl -sL https://api.github.com/repos/kube-vip/kube-vip/releases | grep '"tag_name"' | head -1 | awk -F'"' '{print $4}')
    [[ -n "$KVVERSION" ]] && ctr image pull ghcr.io/kube-vip/kube-vip:${KVVERSION}
fi

echo ""
echo "Done. kubeadm=$(kubeadm version -o short 2>/dev/null) | containerd=$(systemctl is-active containerd) | swap=$(free -m | awk '/Swap/{if($2==0) print "off"; else print "ON"}')"
echo "Next: Run 02-init-control0.sh on the first control plane node"
