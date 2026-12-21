#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Argo CD Platform — One-Shot Idempotent Bootstrap Script
# ------------------------------------------------------------------------------
# Override any of the following via environment variables before running:
#   ARGOCD_NAMESPACE       Target namespace (default: argocd)
#   ARGOCD_HOST            Ingress hostname (default: argocd.local)
#   ARGOCD_VERSION         Upstream Argo CD manifest version (default: stable)
#   ARGOCD_ADMIN_PASSWORD  Admin password (default: read from initial secret)
#   DOTNET_USER_PASSWORD   Password for local user 'dotnet-user'
#                          (default: DotNet@12345 — change in production!)
#   JAVA_USER_PASSWORD     Password for local user 'java-user'
#                          (default: Java@12345 — change in production!)
#   APPLY_ROOT_APP         Apply root-app.yaml after platform setup (default: true)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_HOST="${ARGOCD_HOST:-argocd.local}"
ARGOCD_VERSION="${ARGOCD_VERSION:-stable}"
DOTNET_USER_PASSWORD="${DOTNET_USER_PASSWORD:-DotNet@12345}"
JAVA_USER_PASSWORD="${JAVA_USER_PASSWORD:-Java@12345}"
APPLY_ROOT_APP="${APPLY_ROOT_APP:-true}"
TLS_SECRET_NAME="argocd-tls"

log() {
  echo "==> $*"
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Error: required command '$1' not found in PATH." >&2
    exit 1
  fi
}

require_cmd kubectl
require_cmd openssl

# 1. Ensure argocd namespace exists
log "Ensuring namespace '${ARGOCD_NAMESPACE}' exists..."
kubectl create namespace "${ARGOCD_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# Install upstream Argo CD if not already present (for fresh VMs/clusters)
if ! kubectl get deployment argocd-server -n "${ARGOCD_NAMESPACE}" >/dev/null 2>&1; then
  log "Installing Argo CD (${ARGOCD_VERSION}) into '${ARGOCD_NAMESPACE}'..."
  kubectl apply -n "${ARGOCD_NAMESPACE}" \
    -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"
  kubectl rollout status deployment/argocd-server -n "${ARGOCD_NAMESPACE}" --timeout=180s
else
  log "Argo CD is already installed in '${ARGOCD_NAMESPACE}'."
fi

# 2. Generate self-signed TLS cert (with SAN) and create secret if missing
if kubectl get secret "${TLS_SECRET_NAME}" -n "${ARGOCD_NAMESPACE}" >/dev/null 2>&1; then
  log "TLS secret '${TLS_SECRET_NAME}' already exists — skipping creation."
else
  log "Generating self-signed TLS certificate for '${ARGOCD_HOST}'..."
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "${TMP_DIR}"' EXIT

  openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
    -keyout "${TMP_DIR}/tls.key" \
    -out "${TMP_DIR}/tls.crt" \
    -subj "/CN=${ARGOCD_HOST}/O=argocd" \
    -addext "subjectAltName=DNS:${ARGOCD_HOST}" >/dev/null 2>&1

  kubectl create secret tls "${TLS_SECRET_NAME}" \
    --cert="${TMP_DIR}/tls.crt" \
    --key="${TMP_DIR}/tls.key" \
    -n "${ARGOCD_NAMESPACE}"
fi

# 3. Apply declarative platform configuration via Kustomize
log "Applying platform manifests via 'kubectl apply -k platform/'..."
kubectl apply -k "${SCRIPT_DIR}/platform/"

# 4. Restart argocd-server so server.insecure: "true" is guaranteed active
#    (prevents HTTP/2 307 infinite redirect loops behind ingress-nginx)
log "Restarting argocd-server to apply config changes (insecure mode)..."
kubectl rollout restart deployment/argocd-server -n "${ARGOCD_NAMESPACE}"
kubectl rollout status deployment/argocd-server -n "${ARGOCD_NAMESPACE}" --timeout=180s

# Verify server.insecure is set in argocd-cmd-params-cm
INSECURE_VAL="$(kubectl get configmap argocd-cmd-params-cm -n "${ARGOCD_NAMESPACE}" -o jsonpath='{.data.server\.insecure}')"
if [[ "${INSECURE_VAL}" != "true" ]]; then
  echo "Error: expected argocd-cmd-params-cm data.server.insecure='true', got '${INSECURE_VAL}'." >&2
  exit 1
fi
log "Verified argocd-cmd-params-cm has server.insecure=\"true\"."

# 5. Set passwords for local accounts (dotnet-user, java-user)
if [[ -n "${ARGOCD_ADMIN_PASSWORD:-}" ]]; then
  ADMIN_PASS="${ARGOCD_ADMIN_PASSWORD}"
elif kubectl get secret argocd-initial-admin-secret -n "${ARGOCD_NAMESPACE}" >/dev/null 2>&1; then
  ADMIN_PASS="$(kubectl get secret argocd-initial-admin-secret -n "${ARGOCD_NAMESPACE}" -o jsonpath='{.data.password}' | base64 -d)"
else
  ADMIN_PASS=""
fi

if [[ -n "${ADMIN_PASS}" ]]; then
  log "Setting passwords for local users 'dotnet-user' and 'java-user'..."
  kubectl exec -n "${ARGOCD_NAMESPACE}" deployment/argocd-server -- \
    env ADMIN_PASS="${ADMIN_PASS}" \
        DOTNET_PASS="${DOTNET_USER_PASSWORD}" \
        JAVA_PASS="${JAVA_USER_PASSWORD}" \
    sh -c '
      set -e
      argocd login localhost:8080 --plaintext --username admin --password "$ADMIN_PASS" --grpc-web >/dev/null
      argocd account update-password --account dotnet-user --current-password "$ADMIN_PASS" --new-password "$DOTNET_PASS"
      argocd account update-password --account java-user --current-password "$ADMIN_PASS" --new-password "$JAVA_PASS"
    '
else
  log "Skipping local user password setup (set ARGOCD_ADMIN_PASSWORD or ensure argocd-initial-admin-secret exists)."
fi

# Optionally bootstrap root-app.yaml
if [[ "${APPLY_ROOT_APP}" == "true" && -f "${SCRIPT_DIR}/root-app.yaml" ]]; then
  log "Applying root-app.yaml..."
  kubectl apply -f "${SCRIPT_DIR}/root-app.yaml"
fi

# 6. Detect ingress IP and print /etc/hosts entry
CURRENT_CTX="$(kubectl config current-context 2>/dev/null || true)"
INGRESS_IP=""

if [[ "${CURRENT_CTX}" == kind-* ]]; then
  INGRESS_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)"
fi

if [[ -z "${INGRESS_IP}" ]]; then
  INGRESS_IP="$(kubectl get svc -n ingress-nginx ingress-nginx-controller -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
fi

if [[ -z "${INGRESS_IP}" ]]; then
  INGRESS_IP="<INGRESS_IP>"
fi

echo ""
log "Bootstrap complete!"
echo ""
echo "Add this line to /etc/hosts (if not already present):"
echo "  ${INGRESS_IP}  ${ARGOCD_HOST}"
echo ""
echo "Quick verification:"
echo "  curl -sSkI -L https://${ARGOCD_HOST} | head -n 5"
echo "  echo \"\$(kubectl get secret argocd-initial-admin-secret -n ${ARGOCD_NAMESPACE} -o jsonpath='{.data.password}' | base64 -d)\""
echo ""
echo "Local users configured:"
echo "  - dotnet-user  (full access on my-apps/dot-net-app, readonly elsewhere)"
echo "  - java-user    (full access on my-apps/java-app, readonly elsewhere)"

