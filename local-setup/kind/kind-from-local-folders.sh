#!/usr/bin/env bash
# kind-from-local-folders.sh — build odg-core + odg-ui from sibling checkouts, spin up
# a fresh kind cluster, and install everything from local sources (no OCM).
#
# Sibling layout expected (override with env vars):
#   ../odg-core   (ODG_CORE path)
#   ../odg-ui     (ODG_UI path)
#
# Usage:
#   ./kind-from-local-folders.sh --cluster-name odg-local --path-cluster-chart /path/to/cluster
#
# Optional env vars:
#   TAG              — image tag for both images (default: local-dev)
#   ODG_CORE         — path to odg-core checkout
#   ODG_UI           — path to odg-ui checkout

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
. "${SCRIPT_DIR}/helm-helpers.sh"
. "${SCRIPT_DIR}/delivery-db.sh"

CLUSTER_NAME=""
CHART=""

parse_flags() {
  while test $# -gt 0; do
    case "$1" in
    --cluster-name)
      shift; CLUSTER_NAME="$1"
      ;;
    --path-cluster-chart)
      shift; CHART="$1"
      ;;
    esac
    shift
  done
}

check_required_flags() {
  flags=("$@")
  flag_unset=""
  for flag in "${flags[@]}"; do
    [ -z "${!flag}" ] && echo "--$(echo "${flag}" | tr '[:upper:]' '[:lower:]' | tr '_' '-') must be set" && flag_unset=true
  done
  [ -n "${flag_unset}" ] && exit 1
  return 0
}

parse_flags "$@"
check_required_flags CLUSTER_NAME CHART

ODG_CORE="${ODG_CORE:-${SCRIPT_DIR}/../../../odg-core}"
ODG_UI="${ODG_UI:-${SCRIPT_DIR}/../../../odg-ui}"

ODG_CORE=$(realpath "${ODG_CORE}")
ODG_UI=$(realpath "${ODG_UI}")

if [ ! -d "${ODG_CORE}" ]; then
  echo "ERROR: odg-core checkout not found at ${ODG_CORE}" >&2
  echo "       set ODG_CORE=<path> or place it at ../odg-core relative to this repo" >&2
  exit 1
fi
if [ ! -d "${ODG_UI}" ]; then
  echo "ERROR: odg-ui checkout not found at ${ODG_UI}" >&2
  echo "       set ODG_UI=<path> or place it at ../odg-ui relative to this repo" >&2
  exit 1
fi

echo ">>> Using odg-core: ${ODG_CORE}"
echo ">>> Using odg-ui:   ${ODG_UI}"

# --- kubeconfig + kubectl/helm wrappers (see kind-up.sh for rationale) ---
dkubeconfig="${SCRIPT_DIR}/kubeconfig"
kc()   { kubectl --kubeconfig="${dkubeconfig}" "$@"; }
helm() { command helm --kubeconfig="${dkubeconfig}" "$@"; }

echo ">>> 🔍 Checking for local override files in ${SCRIPT_DIR}"
build_helm_override_args "${SCRIPT_DIR}"

# -------------------------------------------------------------------------
# 1. Build odg-core (clean dist, then clients + core + docker image)
#    TAG defaults to the version embedded in the built wheel filename.
# -------------------------------------------------------------------------
echo ""
echo ">>> 🔨 Building odg-core"
(
  cd "${ODG_CORE}"
  rm -rf dist/
  make build-clients
  # If TAG was provided, bake it into the wheel; otherwise let setup.py use its default
  if [ -n "${TAG:-}" ]; then
    ODG_CORE_LIBS_VERSION="${TAG}" make build-core
  else
    make build-core
  fi
)

# Read version from the wheel that was just produced, e.g.
# odg_core_libs-0.1.391.0-py3-none-any.whl → 0.1.391.0
_wheel=$(echo "${ODG_CORE}/dist/odg_core_libs"-*.whl)
TAG="${TAG:-$(basename "${_wheel}" | sed 's/odg_core_libs-\([^-]*\)-.*/\1/')}"
unset _wheel

echo ">>> Image tag: ${TAG}"

(
  cd "${ODG_CORE}"
  ODG_CORE_LIBS_VERSION="${TAG}" make build-docker-local
)
echo ">>> ✅ odg-core:${TAG} built"

# -------------------------------------------------------------------------
# 2. Build odg-ui docker image
# -------------------------------------------------------------------------
echo ""
echo ">>> 🔨 Building odg-ui (tag: ${TAG})"
docker buildx build \
  --load \
  -t "delivery-dashboard:${TAG}" \
  -f "${ODG_UI}/Dockerfile" \
  "${ODG_UI}"
echo ">>> ✅ delivery-dashboard:${TAG} built"

# -------------------------------------------------------------------------
# 3. Create kind cluster
# -------------------------------------------------------------------------
echo ""
echo ">>> 🏗️  Creating kind cluster '${CLUSTER_NAME}'"
KUBECONFIG="${dkubeconfig}" kind create cluster \
  --name "${CLUSTER_NAME}" \
  --config <(helm template "${CHART}" --values "${SCRIPT_DIR}/values.yaml" "${HELM_OVERRIDE_ARGS[@]}")

NAMESPACE="${NAMESPACE:-odg}"
kc create ns "${NAMESPACE}"
kc config set-context --current --namespace="${NAMESPACE}"
kc create -f "${CHART}/crd.yaml"
echo ">>> ✅ Cluster ready"

# -------------------------------------------------------------------------
# 4. Load images into kind
# -------------------------------------------------------------------------
echo ""
echo ">>> 📦 Loading images into kind"
kind load docker-image "odg-core:${TAG}" --name "${CLUSTER_NAME}"
kind load docker-image "delivery-dashboard:${TAG}" --name "${CLUSTER_NAME}"
echo ">>> ✅ Images loaded"

# -------------------------------------------------------------------------
# 5. Bootstrap (secrets, config maps, CRDs from odg-core chart)
# -------------------------------------------------------------------------
echo ""
echo ">>> Installing bootstrapping chart from ${ODG_CORE}/charts/bootstrapping"
helm upgrade -i bootstrapping "${ODG_CORE}/charts/bootstrapping" \
  --namespace "${NAMESPACE}" \
  --values "${CHART}/../values.yaml" \
  "${HELM_OVERRIDE_ARGS[@]}" \
  --wait

# -------------------------------------------------------------------------
# 6. Database — plain postgres:18 (no OCM, no PV: data is lost on pod restart)
# -------------------------------------------------------------------------
echo ""
install_delivery_db "${NAMESPACE}"

# -------------------------------------------------------------------------
# 7. delivery-service (from odg-core chart, local image)
# -------------------------------------------------------------------------
echo ""
echo ">>> Installing delivery-service from ${ODG_CORE}/charts/delivery-service"
helm upgrade -i delivery-service "${ODG_CORE}/charts/delivery-service" \
  --namespace "${NAMESPACE}" \
  --values "${CHART}/values-delivery-service.yaml" \
  "${HELM_OVERRIDE_ARGS[@]}" \
  --set image.repository=odg-core \
  --set image.tag="${TAG}" \
  --wait

# -------------------------------------------------------------------------
# 8. delivery-dashboard (from odg-ui chart, local image)
# -------------------------------------------------------------------------
echo ""
echo ">>> Installing delivery-dashboard from ${ODG_UI}/charts/delivery-dashboard"
helm upgrade -i delivery-dashboard "${ODG_UI}/charts/delivery-dashboard" \
  --namespace "${NAMESPACE}" \
  --values "${CHART}/values-delivery-dashboard.yaml" \
  "${HELM_OVERRIDE_ARGS[@]}" \
  --set image.repository=delivery-dashboard \
  --set image.tag="${TAG}" \
  --wait

# -------------------------------------------------------------------------
# 9. Extensions (from odg-core chart, local image)
# -------------------------------------------------------------------------
echo ""
echo ">>> Installing extensions from ${ODG_CORE}/charts/extensions"
helm upgrade -i extensions "${ODG_CORE}/charts/extensions" \
  --namespace "${NAMESPACE}" \
  --values "${CHART}/values-extensions.yaml" \
  "${HELM_OVERRIDE_ARGS[@]}" \
  --set global.image.repository=odg-core \
  --set global.image.tag="${TAG}" \
  --wait

# -------------------------------------------------------------------------
# 10. Port-forwards
# -------------------------------------------------------------------------
. "${SCRIPT_DIR}/port-forwards.sh"
odg_port_forwards "${dkubeconfig}" "${NAMESPACE}"

echo ""
echo "✅ Local core cluster ready (tag: ${TAG})"
echo "   delivery-dashboard → http://localhost:3000"
echo "   delivery-service   → http://localhost:5000"
