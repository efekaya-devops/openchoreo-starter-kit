#!/usr/bin/env bash
# CI only: installs the pinned k3d, kubectl, helm and shellcheck for Linux (amd64 or arm64)
# into ~/.local/bin and puts that first on PATH for the next steps. Checksums are checked.
set -euo pipefail

K3D=v5.9.0
KUBECTL=v1.35.0
HELM=v4.0.4
SHELLCHECK=v0.12.0

case "$(uname -m)" in
  x86_64) arch=amd64; sc_arch=x86_64; sc_sha=28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754 ;;
  aarch64|arm64) arch=arm64; sc_arch=aarch64; sc_sha=ce1d8583a588c1065afc6808ee2d80746d463228323281e625300b3c5df35491 ;;
  *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
bin="$HOME/.local/bin"
tmp=$(mktemp -d)
mkdir -p "$bin"
dl() { curl -fsSL --retry 5 --retry-delay 3 -o "$2" "$1"; }

dl "https://github.com/k3d-io/k3d/releases/download/$K3D/k3d-linux-$arch" "$tmp/k3d"
dl "https://github.com/k3d-io/k3d/releases/download/$K3D/checksums.txt" "$tmp/k3d.sums"
(cd "$tmp" && grep " _dist/k3d-linux-$arch\$" k3d.sums | awk '{print $1 "  k3d"}' | sha256sum -c -)

dl "https://dl.k8s.io/release/$KUBECTL/bin/linux/$arch/kubectl" "$tmp/kubectl"
dl "https://dl.k8s.io/release/$KUBECTL/bin/linux/$arch/kubectl.sha256" "$tmp/kubectl.sha256"
(cd "$tmp" && echo "$(cat kubectl.sha256)  kubectl" | sha256sum -c -)

dl "https://get.helm.sh/helm-$HELM-linux-$arch.tar.gz" "$tmp/helm.tgz"
dl "https://get.helm.sh/helm-$HELM-linux-$arch.tar.gz.sha256sum" "$tmp/helm.sum"
(cd "$tmp" && echo "$(cut -d' ' -f1 helm.sum)  helm.tgz" | sha256sum -c - && tar -xzf helm.tgz "linux-$arch/helm" && mv "linux-$arch/helm" helm)

dl "https://github.com/koalaman/shellcheck/releases/download/$SHELLCHECK/shellcheck-$SHELLCHECK.linux.$sc_arch.tar.xz" "$tmp/sc.txz"
(cd "$tmp" && echo "$sc_sha  sc.txz" | sha256sum -c - && tar -xJf sc.txz && mv "shellcheck-$SHELLCHECK/shellcheck" shellcheck)

install -m 0755 "$tmp/k3d" "$tmp/kubectl" "$tmp/helm" "$tmp/shellcheck" "$bin/"
rm -rf "$tmp"
[ -z "${GITHUB_PATH:-}" ] || echo "$bin" >> "$GITHUB_PATH"
export PATH="$bin:$PATH"
# no `| head`: under pipefail it can end the step with SIGPIPE (exit 141)
k3d version; kubectl version --client; helm version --short; shellcheck --version
