#!/usr/bin/env bash

set -euo pipefail

# --- Source the shared helper file ---
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
. "${SCRIPT_DIR}/helm-helpers.sh"

CHART=""

parse_flags() {
  while test $# -gt 0; do
    case "$1" in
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
    [ -z "${!flag}" ] && echo "--$(echo ${flag} | tr '[:upper:]' '[:lower:]' | tr '_' '-') must be set" && flag_unset=true
  done

  [ -n "${flag_unset}" ] && exit 1

  return 0
}

parse_flags "$@"
check_required_flags CHART

echo ">>> Checking for local override files in ${CHART}"
build_helm_override_args "${SCRIPT_DIR}"

# pin kubeconfig (see kind-up.sh): merged-KUBECONFIG callers would otherwise
# corrupt the file's contexts/current-context. No `kind create cluster` here,
# so a local var + wrappers suffice (no export needed).
dkubeconfig="${SCRIPT_DIR}/kubeconfig"
kc()   { kubectl --kubeconfig="$dkubeconfig" "$@"; }
helm() { command helm --kubeconfig="$dkubeconfig" "$@"; }

NAMESPACE="${NAMESPACE:-odg}"

ODG_COMPONENT_REF="ghcr.io/open-component-model//ocm.software/open-delivery-gear"
ODG_VERSION="${ODG_VERSION:-$(ocm get cv ${ODG_COMPONENT_REF} --constraint ">= 0.0.0" --latest -o yaml | yq .[].component.version)}"
COMPONENT_DESCRIPTORS=$(ocm get cv ${ODG_COMPONENT_REF}:${ODG_VERSION} -o yaml --recursive)
echo "Installing Open Delivery Gear with version $ODG_VERSION"

BOOTSTRAPPING_CHART=$(echo "${COMPONENT_DESCRIPTORS}" | yq eval '.[].component.resources.[] | select(.name == "bootstrapping" and .type | test("helmChart")) | .access.imageReference')
DELIVERY_SERVICE_CHART=$(echo "${COMPONENT_DESCRIPTORS}" | yq eval '.[].component.resources.[] | select(.name == "delivery-service" and .type | test("helmChart")) | .access.imageReference')
DELIVERY_DASHBOARD_CHART=$(echo "${COMPONENT_DESCRIPTORS}" | yq eval '.[].component.resources.[] | select(.name == "delivery-dashboard" and .type | test("helmChart")) | .access.imageReference')
EXTENSIONS_CHART=$(echo "${COMPONENT_DESCRIPTORS}" | yq eval '.[].component.resources.[] | select(.name == "extensions" and .type | test("helmChart")) | .access.imageReference')
DELIVERY_DATABASE_CHART=$(echo "${COMPONENT_DESCRIPTORS}" | yq eval '.[].component.resources.[] | select(.name == "postgresql" and .type | test("helmChart")) | .access.imageReference')

kc config set-context --current --namespace=$NAMESPACE
kc replace -f "${CHART}/crd.yaml"

echo ">>> Installing bootstrapping chart from ${BOOTSTRAPPING_CHART}"
helm upgrade -i bootstrapping oci://${BOOTSTRAPPING_CHART} \
  --namespace ${NAMESPACE} \
  --values ${CHART}/../values.yaml \
  "${HELM_OVERRIDE_ARGS[@]}" \
  --wait

EXTERNAL_DB_HOSTNAME=$(yq '.secrets["delivery-db"][].hostname // ""' "${SCRIPT_DIR}/secrets-local.yaml" 2>/dev/null | grep -v '^$' | head -1 || true)

if [ -n "${EXTERNAL_DB_HOSTNAME}" ]; then
  echo ">>> External DB hostname '${EXTERNAL_DB_HOSTNAME}' found in secrets-local.yaml, skipping in-cluster delivery-database"
else
  echo ">>> Installing delivery-database from ${DELIVERY_DATABASE_CHART}"
  # First, install custom pv and pvc to allow re-usage of host's filesystem mount
  kc apply -f <(helm template delivery-db-pv "${CHART}/delivery-db-pv" --values "${SCRIPT_DIR}/cluster/values-delivery-db.yaml" "${HELM_OVERRIDE_ARGS[@]}") --namespace $NAMESPACE
  helm upgrade -i delivery-db oci://${DELIVERY_DATABASE_CHART} \
      --namespace $NAMESPACE \
      --values ${CHART}/values-delivery-db.yaml \
      "${HELM_OVERRIDE_ARGS[@]}" \
      --wait
fi

echo ">>> Installing delivery-service from ${DELIVERY_SERVICE_CHART}"
helm upgrade -i delivery-service oci://${DELIVERY_SERVICE_CHART} \
    --namespace $NAMESPACE \
    --values ${CHART}/values-delivery-service.yaml \
    "${HELM_OVERRIDE_ARGS[@]}" \
    --wait
kc rollout restart deployment delivery-service # required to use updated configuration
echo "Waiting for delivery-service to become ready, this can take up to 3 minutes..."
kc rollout status deployment delivery-service \
    --namespace $NAMESPACE \
    --timeout=180s

echo ">>> Installing delivery-dashboard from ${DELIVERY_DASHBOARD_CHART}"
helm upgrade -i delivery-dashboard oci://${DELIVERY_DASHBOARD_CHART} \
    --namespace $NAMESPACE \
    --values ${CHART}/values-delivery-dashboard.yaml \
    "${HELM_OVERRIDE_ARGS[@]}" \
    --wait

echo ">>> Installing extensions from ${EXTENSIONS_CHART}"
helm upgrade -i extensions oci://${EXTENSIONS_CHART} \
    --namespace $NAMESPACE \
    --values ${CHART}/values-extensions.yaml \
    "${HELM_OVERRIDE_ARGS[@]}" \
    --wait

# port-forward to the new delivery-service pods
lsof -i tcp:3000 | grep kubectl | awk 'NR!=1 {print $2}' | xargs kill || true
lsof -i tcp:5000 | grep kubectl | awk 'NR!=1 {print $2}' | xargs kill || true
kc port-forward service/delivery-dashboard 3000:8080 > /dev/null &
kc port-forward service/delivery-service 5000:8080 > /dev/null &
