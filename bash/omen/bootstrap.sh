#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPOSITORY_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

readonly COLIMA_PROFILE_DEFAULT="rke2"
COLIMA_PROFILE="${COLIMA_PROFILE:-${COLIMA_PROFILE_DEFAULT}}"
readonly RKE2_KUBECONFIG="/etc/rancher/rke2/rke2.yaml"

readonly BLUE='\033[0;34m'
readonly GREEN='\033[0;32m'
readonly RED='\033[0;31m'
readonly RESET='\033[0m'

echo_header() { printf '%b▶%b %s\n' "${BLUE}" "${RESET}" "$1"; }
echo_ok() { printf '%b✓%b %s\n' "${GREEN}" "${RESET}" "$1"; }
echo_error() { printf '%b✗%b %s\n' "${RED}" "${RESET}" "$1" >&2; }

usage() {
  cat <<'USAGE'
Usage: bootstrap.sh

Builds the local RKE2 cluster and bootstraps Argo CD, cert-manager, and GitOps
Promoter on it. Promoter hydrates applications into the *-next branches and
promotes them through the active development, staging, and production branches
defined in kubernetes/promotion.

The cluster build is teardown-first: any previous k3s/RKE2 install is removed
and rebuilt, so the command is safe to re-run and always converges on the
configuration in bash/omen/rke2-config.yaml. On Linux, RKE2 is installed
directly; on macOS it is installed inside the Colima VM named by COLIMA_PROFILE
(default "rke2") because RKE2 is Linux-only.

Environment:
  COLIMA_PROFILE                      Colima profile to use on macOS (default: rke2).
  GITHUB_APP_ID_FILE                  Optional protected file with the GitHub App ID.
  GITHUB_APP_INSTALLATION_ID_FILE     Optional protected file with the GitHub App installation ID.
  GITHUB_APP_PRIVATE_KEY_FILE         Optional protected file with the GitHub App private key.
                                      When all three GitHub App files are readable, the
                                      Argo CD repository secrets and the Promoter GitHub App
                                      secret are created; otherwise they are skipped with a
                                      warning and write-back/promoter features may not work.
  -h, --help                          Show this help.
USAGE
}

while (($#)); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    *) echo_error "Unknown option: $1"; usage >&2; exit 2 ;;
  esac
  shift
done

require_command() {
  command -v "$1" >/dev/null 2>&1 || {
    echo_error "Required command not found: $1"
    exit 1
  }
}

require_command kubectl
require_command helm

# The GitHub App credential files are optional. The bootstrap still installs
# Argo CD and GitOps Promoter without them, but the repository write-back and
# promoter credentials are skipped, so those features may not work.
GITHUB_APP_CREDENTIALS_READY=true

require_optional_secret_file() {
  local name="$1"
  local path="${!name:-}"
  [[ -n "${path}" && -r "${path}" ]] || {
    echo_error "Optional protected secret file is not readable: ${name}"
    return 1
  }
}

require_optional_secret_file GITHUB_APP_ID_FILE || GITHUB_APP_CREDENTIALS_READY=false
require_optional_secret_file GITHUB_APP_INSTALLATION_ID_FILE || GITHUB_APP_CREDENTIALS_READY=false
require_optional_secret_file GITHUB_APP_PRIVATE_KEY_FILE || GITHUB_APP_CREDENTIALS_READY=false

if ${GITHUB_APP_CREDENTIALS_READY}; then
  GITHUB_APP_ID=$(<"${GITHUB_APP_ID_FILE}")
  GITHUB_APP_INSTALLATION_ID=$(<"${GITHUB_APP_INSTALLATION_ID_FILE}")
  GITHUB_APP_PRIVATE_KEY=$(<"${GITHUB_APP_PRIVATE_KEY_FILE}")
else
  echo_error "GitHub App secrets will be skipped; write-back and promoter features may not work without them."
fi

RKE2_CONFIG="${SCRIPT_DIR}/rke2-config.yaml"
CILIUM_MANIFEST="${REPOSITORY_ROOT}/kubernetes/bootstrap/rke2-cilium.yaml"

provision_rke2_linux() {
  echo_header "Building RKE2 cluster (teardown-first)..."
  sudo env \
    RKE2_CONFIG="${RKE2_CONFIG}" \
    CILIUM_MANIFEST="${CILIUM_MANIFEST}" \
    bash "${SCRIPT_DIR}/rke2-install.sh"
  export KUBECONFIG="${RKE2_KUBECONFIG}"
}

provision_rke2_macos() {
  require_command colima
  echo_header "Ensuring Colima VM '${COLIMA_PROFILE}' is running..."
  if colima status --profile "${COLIMA_PROFILE}" >/dev/null 2>&1; then
    echo_ok "Colima VM '${COLIMA_PROFILE}' already running"
  else
    colima start --profile "${COLIMA_PROFILE}" \
      --runtime docker --kubernetes=false --cpu 6 --memory 8 --disk 100
  fi

  # The host home directory is mounted into the Colima VM at the same path, so
  # the RKE2 build reads the repository's config and Cilium manifest directly.
  echo_header "Building RKE2 cluster inside Colima (teardown-first)..."
  colima ssh --profile "${COLIMA_PROFILE}" -- sudo env \
    "RKE2_CONFIG=${RKE2_CONFIG}" \
    "CILIUM_MANIFEST=${CILIUM_MANIFEST}" \
    bash "${SCRIPT_DIR}/rke2-install.sh"

  echo_header "Retrieving kubeconfig from Colima..."
  mkdir -p "${HOME}/.kube"
  if [[ -f "${HOME}/.kube/config" ]]; then
    cp "${HOME}/.kube/config" "${HOME}/.kube/config.bak.bootstrap"
  fi
  colima ssh --profile "${COLIMA_PROFILE}" -- sudo cat "${RKE2_KUBECONFIG}" >"${HOME}/.kube/config"
  chmod 600 "${HOME}/.kube/config"
  export KUBECONFIG="${HOME}/.kube/config"
}

apply_manifest() {
  local path="$1"
  echo_header "Applying ${path}..."
  kubectl apply --server-side --force-conflicts -f "${REPOSITORY_ROOT}/${path}"
}

wait_for_deployment() {
  local namespace="$1"
  local name="$2"
  kubectl wait --for=condition=available --timeout=300s \
    "deployment/${name}" -n "${namespace}"
}

echo
echo_header "GitOps Bootstrap"
echo

case "$(uname -s)" in
  Linux) provision_rke2_linux ;;
  Darwin) provision_rke2_macos ;;
  *)
    echo_error "Unsupported platform: $(uname -s). RKE2 runs on Linux; use Colima on macOS."
    exit 1
    ;;
esac

echo_ok "RKE2 cluster ready"

echo_header "Waiting for the Kubernetes API and node to become ready..."
for _ in $(seq 1 120); do
  if kubectl get --raw /readyz >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
kubectl wait --for=condition=Ready node --all --timeout=300s

# The bootstrap boundary is deliberately explicit: these are the only
# resources installed before Argo CD starts reconciling the repository.
apply_manifest kubernetes/bootstrap/namespace.yaml

echo_header "Installing cert-manager..."
helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo update jetstack >/dev/null
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager \
  --create-namespace \
  --version 1.15.0 \
  --set crds.enabled=true \
  --set webhook.securePort=10260 \
  --set controller.securityContext.capabilities.add[0]=NET_RAW \
  --set controller.securityContext.capabilities.add[1]=NET_BIND_SERVICE
wait_for_deployment cert-manager cert-manager

echo_header "Installing Argo CD..."
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm repo update argo >/dev/null
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --create-namespace \
  --version 9.1.0 \
  --set 'configs.params.server\.insecure=true' \
  --set 'configs.params.hydrator\.enabled=true' \
  --set 'configs.params.commit\.server=argocd-commit-server:8086' \
  --set commitServer.enabled=true
wait_for_deployment argocd argocd-server

# Install the platform controllers and initial ApplicationSet explicitly.
# The ApplicationSet then owns application reconciliation; it is not needed
# to install Argo CD itself.
PROMOTER_MANIFEST_URL="https://github.com/argoproj-labs/gitops-promoter/releases/download/v0.40.1/install-with-dashboard-cert-manager.yaml"

# The release manifest contains CRDs and a ControllerConfiguration custom
# resource in one stream. kubectl cannot resolve the custom resource until the
# just-created CRDs are discoverable, so the first pass is allowed to fail on
# that expected error; the CRDs are created before it is reached. The second
# pass below runs strictly once every CRD is Established, so any real failure
# still aborts the bootstrap.
echo_header "Installing GitOps Promoter..."
if ! kubectl apply --server-side --force-conflicts -f "${PROMOTER_MANIFEST_URL}"; then
  echo_error "Initial Promoter apply returned an error (expected while new CRDs become discoverable); waiting for CRDs before retrying."
fi

echo_header "Waiting for GitOps Promoter CRDs to be established..."
for crd in \
  argocdcommitstatuses.promoter.argoproj.io \
  changetransferpolicies.promoter.argoproj.io \
  clusterscmproviders.promoter.argoproj.io \
  commitstatuses.promoter.argoproj.io \
  controllerconfigurations.promoter.argoproj.io \
  dependentssuccessfulcommitstatuses.promoter.argoproj.io \
  gitcommitstatuses.promoter.argoproj.io \
  gitrepositories.promoter.argoproj.io \
  promotionstrategies.promoter.argoproj.io \
  pullrequests.promoter.argoproj.io \
  revertcommits.promoter.argoproj.io \
  scheduledcommitstatuses.promoter.argoproj.io \
  scmproviders.promoter.argoproj.io \
  timedcommitstatuses.promoter.argoproj.io \
  webrequestcommitstatuses.promoter.argoproj.io; do
  crd_found=false
  for _ in $(seq 1 90); do
    if kubectl get "crd/${crd}" >/dev/null 2>&1; then
      crd_found=true
      break
    fi
    sleep 2
  done
  if ! ${crd_found}; then
    echo_error "Timed out waiting for Promoter CRD to be created: ${crd}"
    exit 1
  fi
  kubectl wait --for=condition=Established --timeout=180s "crd/${crd}"
done

echo_header "Applying GitOps Promoter resources..."
kubectl apply --server-side --force-conflicts -f "${PROMOTER_MANIFEST_URL}"

# Credentials are intentionally supplied through protected files and never
# stored in Git. Secret values are sent over kubectl stdin, not argv. When the
# GitHub App files are unavailable, skip all three credentials Secrets.
if ${GITHUB_APP_CREDENTIALS_READY}; then
cat <<EOF | kubectl apply --server-side --force-conflicts -f -
apiVersion: v1
kind: Secret
metadata:
  name: mcconnellj-kubernetes-write
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository-write
type: Opaque
stringData:
  type: git
  url: https://github.com/mcconnellj/Kubernetes
  githubAppID: ${GITHUB_APP_ID}
  githubAppInstallationID: ${GITHUB_APP_INSTALLATION_ID}
  githubAppPrivateKey: |
$(printf '%s\n' "${GITHUB_APP_PRIVATE_KEY}" | sed 's/^/    /')
EOF
cat <<EOF | kubectl apply --server-side --force-conflicts -f -
apiVersion: v1
kind: Secret
metadata:
  name: mcconnellj-kubernetes
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: https://github.com/mcconnellj/Kubernetes
  githubAppID: ${GITHUB_APP_ID}
  githubAppInstallationID: ${GITHUB_APP_INSTALLATION_ID}
  githubAppPrivateKey: |
$(printf '%s\n' "${GITHUB_APP_PRIVATE_KEY}" | sed 's/^/    /')
EOF
cat <<EOF | kubectl apply --server-side --force-conflicts -f -
apiVersion: v1
kind: Secret
metadata:
  name: github-app
  namespace: promoter-system
type: Opaque
stringData:
  githubAppID: ${GITHUB_APP_ID}
  githubAppInstallationID: ${GITHUB_APP_INSTALLATION_ID}
  githubAppPrivateKey: |
$(printf '%s\n' "${GITHUB_APP_PRIVATE_KEY}" | sed 's/^/    /')
EOF
fi

for manifest in \
  kubernetes/argocd/app-project.yaml \
  kubernetes/argocd/argocd-commit-status.yaml \
  kubernetes/argocd/application-set.yaml \
  kubernetes/gateway/gateway-class.yaml \
  kubernetes/gateway/gateway-certificate.yaml \
  kubernetes/gateway/gateway.yaml \
  kubernetes/gateway/ingress.yaml \
  kubernetes/repository/git-repository.yaml \
  kubernetes/repository/scm-provider.yaml \
  kubernetes/promotion/dependents-successful-commit-status.yaml \
  kubernetes/promotion/promotion-strategy.yaml; do
  apply_manifest "${manifest}"
done

if ${GITHUB_APP_CREDENTIALS_READY}; then
  if [[ "${GITHUB_APP_ID}" =~ ^[0-9]+$ && "${GITHUB_APP_INSTALLATION_ID}" =~ ^[0-9]+$ ]]; then
    kubectl -n promoter-system patch scmprovider github --type=merge \
      -p "{\"spec\":{\"github\":{\"appID\":${GITHUB_APP_ID},\"installationID\":${GITHUB_APP_INSTALLATION_ID}}}}"
  else
    echo_error "GitHub App ID/installation ID files must contain integers; leaving ScmProvider appID placeholder."
  fi
else
  echo_error "Skipping Promoter ScmProvider credential binding; appID remains placeholder 0."
fi

echo
echo_ok "Bootstrap complete"
echo "  ArgoCD UI: http://argocd.local/"
echo
