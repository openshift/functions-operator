#!/usr/bin/env bash
#
# Install Serverless Functions on an OpenShift cluster the way a user gets it:
# through OLM, with the operator deploying the console plugin. This is
# the environment verify-release.sh expects; the two are kept separate so the
# verification script can run against clusters prepared by anyone (manual,
# Jenkins, Prow).
#
# The release's images are named registry.redhat.io/openshift-serverless-tech-preview/*
# but are not there before the release. An ImageDigestMirrorSet makes the cluster
# pull them from where they are, depending on the mode:
#
#   dev     the Konflux builds (.tekton/images-mirror-set.yaml); the operator
#           comes from the Konflux FBC catalog (pinned to a digest)
#   staged  registry.stage.redhat.io (same repository names); the staged release
#           has no catalog, so the operator bundle is installed with
#           `operator-sdk run bundle` (pinned to a digest). The stage credentials
#           are added to the cluster's global pull secret.
#
# Installs, on the cluster the current oc context points at:
#   1. (staged) stage credentials in the global pull secret
#   2. the mode's ImageDigestMirrorSet; refuses a cluster that has the other
#      mode's mirror set (it would mix the two sources)
#   3. (dev) CatalogSource with the Serverless Functions catalog
#   4. OpenShift Serverless operator (redhat-operators) + KnativeServing
#   5. Serverless Functions operator (dev: subscription to the catalog, channel
#      candidate-v2; staged: operator-sdk run bundle) into openshift-operators
#   6. Enables the console plugin the operator deploys
#
# Every step is idempotent: re-running on a prepared cluster changes nothing,
# and completes an install that stopped halfway. With --fail-if-installed the
# script instead refuses any existing install (for CI, which expects a clean
# cluster; an existing install may be any build). A cluster with the other
# mode's mirror set is always refused.
#
# Usage:
#   install-release.sh [--mode dev|staged] [options]
#     --mode <mode>                dev (default) or staged
#     --fail-if-installed          stop, changing nothing, if any part of a
#                                  Serverless Functions install is found (mirror
#                                  set, catalog, subscription or CSV)
#   dev:
#     --catalog-image <ref>        default: the latest Konflux FBC catalog for OCP 4.22,
#                                  pinned to its digest at the first install; later
#                                  runs keep that pin unless this option is given
#     --channel <name>             Functions operator channel (default: candidate-v2)
#   staged:
#     --registry-authfile <file>   plain auth.json with registry.stage.redhat.io
#                                  credentials (required; credential helpers are not read)
#     --bundle-image <ref>         default: the staged functions-operator-bundle:2.0,
#                                  pinned to its digest at install. An installed
#                                  operator is kept; to install another bundle, first
#                                  `operator-sdk cleanup serverless-functions -n openshift-operators`
#
# Requirements: oc logged in as cluster-admin, jq, yq, skopeo; staged: operator-sdk
# (OPERATOR_SDK, bin/operator-sdk, or fetched with `make operator-sdk`).

set -o errexit
set -o nounset
set -o pipefail

BASEDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${BASEDIR}/../.." && pwd)"
MIRROR_SET="${REPO_ROOT}/.tekton/images-mirror-set.yaml"
RELEASE_REPO="registry.redhat.io/openshift-serverless-tech-preview"
KONFLUX_REPO="quay.io/redhat-user-workloads/ocp-serverless-tenant"
STAGE_REGISTRY="registry.stage.redhat.io"
STAGE_REPO="${STAGE_REGISTRY}/openshift-serverless-tech-preview"
STAGE_MIRROR_SET_NAME="serverless-functions-stage-mirror"
DEFAULT_BUNDLE_IMAGE="${STAGE_REPO}/functions-operator-bundle:2.0"
FUNCTIONS_PACKAGE="serverless-functions"

DEFAULT_CATALOG_IMAGE="quay.io/redhat-user-workloads/ocp-serverless-tenant/serverless-functions-fbc-422:latest"
CATALOG_NAME="serverless-functions-operator-catalogsource"
FUNCTIONS_NS="openshift-operators"
FUNCTIONS_SUB="serverless-functions"
SERVERLESS_NS="openshift-serverless"
SERVERLESS_SUB="serverless-operator"
SERVING_NS="knative-serving"
CONSOLE_PLUGIN="console-functions-plugin"

WORKDIR=""
function cleanup() { [ -z "$WORKDIR" ] || rm -rf "$WORKDIR"; }
trap cleanup EXIT

if [ -t 1 ]; then C_HEAD=$'\e[1m' C_OFF=$'\e[0m'; else C_HEAD="" C_OFF=""; fi
function header_text() { echo "${C_HEAD}== $*${C_OFF}"; }
function die() { echo "error: $*" >&2; exit 2; }

# Retry a command until it succeeds or the attempts run out (same helper as
# prepare-ocp-cluster.sh). A freshly installed operator may not have its CRs
# or webhooks serving yet.
# args: <attempts> <delay-seconds> <what is waited for> <command...>
function retry() {
  local attempts="$1" delay="$2" what="$3"; shift 3
  echo "Waiting for ${what}"
  for _ in $(seq 1 "$attempts"); do
    if "$@" >/dev/null 2>&1; then
      return 0
    fi
    sleep "$delay"
  done
  echo "Timed out waiting for ${what}" >&2
  return 1
}

# Name of the subscription for the Functions package in FUNCTIONS_NS (dev: ours;
# staged: the one operator-sdk created), empty if there is none.
function functions_sub() {
  oc get subscriptions -n "$FUNCTIONS_NS" -o json \
    | jq -r --arg p "$FUNCTIONS_PACKAGE" '[.items[] | select(.spec.name == $p) | .metadata.name][0] // empty'
}

# True once an OLM subscription's installed CSV has reached Succeeded.
# args: <subscription-name> <namespace>
function csv_succeeded() {
  local csv
  csv="$(oc get subscription "$1" -n "$2" -o jsonpath='{.status.installedCSV}' 2>/dev/null)" || return 1
  [ -n "$csv" ] \
    && [ "$(oc get csv "$csv" -n "$2" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Succeeded" ]
}

# args: <manifest-yaml>
function apply_manifest() { oc apply -f - <<<"$1"; }

function mcp_updated() {
  [ "True" = "$(oc get machineconfigpool --no-headers \
    -o custom-columns='U:.status.conditions[?(@.type=="Updated")].status' | sort -u)" ]
}

function mcp_updating() {
  oc get machineconfigpool --no-headers \
    -o custom-columns='U:.status.conditions[?(@.type=="Updating")].status' | grep -q True
}

function catalog_ready() {
  [ "READY" = "$(oc get catalogsource "$CATALOG_NAME" -n openshift-marketplace \
    -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null)" ]
}

# Wait for a node configuration change (mirror set, pull secret) to reach all
# nodes through the MCO, or image pulls fail until the nodes are updated.
# args: <changed: true|false>
function wait_for_nodes() {
  if [ "$1" = true ]; then
    # The pools only report Updating after the MCO picks the change up.
    retry 24 5 "node rollout to start" mcp_updating \
      || echo "no rollout observed; continuing (the change may not need one)"
  fi
  retry 180 10 "all machine config pools to be updated" mcp_updated
}

# Names of ImageDigestMirrorSets that redirect the release repository to the
# given mirror prefix. Used to refuse mixing dev (Konflux) and staged mirrors:
# with both, a pull may come from either, and verify-release.sh B1 fails.
# args: <mirror-prefix>
function mirror_sets_to() {
  oc get imagedigestmirrorsets -o json | jq -r --arg src "$RELEASE_REPO/" --arg m "$1" '
    .items[] | select(any(.spec.imageDigestMirrors[]?;
      (.source | startswith($src)) and any(.mirrors[]?; startswith($m)))) | .metadata.name'
}

# --fail-if-installed: list every part of an existing install, of either mode,
# and stop if there is any. Runs before anything is changed.
function refuse_existing_install() {
  local found=() name csv
  while read -r name; do
    [ -z "$name" ] || found+=("ImageDigestMirrorSet ${name} (release images from Konflux: dev install)")
  done < <(mirror_sets_to "$KONFLUX_REPO")
  while read -r name; do
    [ -z "$name" ] || found+=("ImageDigestMirrorSet ${name} (release images from stage: staged install)")
  done < <(mirror_sets_to "$STAGE_REPO")
  name="$(oc get catalogsource "$CATALOG_NAME" -n openshift-marketplace -o jsonpath='{.spec.image}' 2>/dev/null || true)"
  [ -z "$name" ] || found+=("CatalogSource ${CATALOG_NAME} (${name})")
  name="$(functions_sub)"
  [ -z "$name" ] || found+=("Subscription ${name} in ${FUNCTIONS_NS}")
  csv="$(oc get csv -n "$FUNCTIONS_NS" -o json 2>/dev/null \
    | jq -r --arg p "${FUNCTIONS_PACKAGE}." '[.items[] | select(.metadata.name | startswith($p)) | .metadata.name] | join(", ")')"
  [ -z "$csv" ] || found+=("CSV ${csv} in ${FUNCTIONS_NS}")
  [ "${#found[@]}" -gt 0 ] || return 0
  echo "error: --fail-if-installed: the cluster already has a Serverless Functions install:" >&2
  printf '  - %s\n' "${found[@]}" >&2
  echo "Use a clean cluster, or run without --fail-if-installed to complete it. To test the existing install as it is, run verify-release.sh (stage b checks it)." >&2
  exit 2
}

# args: <mirror-prefix> <what it is> <how to undo>
function refuse_mirror_sets_to() {
  local found
  found="$(mirror_sets_to "$1" | paste -sd, -)"
  [ -z "$found" ] || die "the cluster already pulls the release images from $2 (ImageDigestMirrorSet: ${found}); $3"
}

# 2. Mirror set. The dev one is the Konflux mapping kept in .tekton; the staged
# one is derived from it: same release repositories, same names on stage.
# args: <mode>
function install_mirror_set() {
  local mode="$1" out manifest
  if [ "$mode" = dev ]; then
    header_text "Image mirror set (registry.redhat.io -> Konflux)"
    refuse_mirror_sets_to "$STAGE_REPO" "the stage registry" "this cluster was installed with --mode staged"
    [ -f "$MIRROR_SET" ] || die "mirror set not found: $MIRROR_SET"
    out="$(oc apply -f "$MIRROR_SET")"
  else
    header_text "Image mirror set (registry.redhat.io -> registry.stage.redhat.io)"
    refuse_mirror_sets_to "$KONFLUX_REPO" "Konflux" "this cluster was installed with --mode dev; staged needs a cluster without it"
    [ -f "$MIRROR_SET" ] || die "mirror set not found: $MIRROR_SET"
    manifest="$(NAME="$STAGE_MIRROR_SET_NAME" SRC="$RELEASE_REPO/" DST="$STAGE_REPO/" yq '
      .metadata = {"name": strenv(NAME)} |
      .spec.imageDigestMirrors |= map(.mirrors = [.source | sub("^" + strenv(SRC); strenv(DST))])
    ' "$MIRROR_SET")"
    out="$(oc apply -f - <<<"$manifest")"
  fi
  echo "$out"
  wait_for_nodes "$(grep -q unchanged <<<"$out" && echo false || echo true)"
}

# 1. (staged) Stage credentials in the cluster's global pull secret, so nodes
# can pull the redirected images and the bundle. Only the stage entry is
# added or replaced; the file never leaves WORKDIR and nothing is printed.
# args: <authfile>
function install_stage_pull_secret() {
  header_text "Global pull secret (+ ${STAGE_REGISTRY})"
  local authfile="$1" current merged
  jq -e --arg r "$STAGE_REGISTRY" '.auths[$r].auth // empty' "$authfile" >/dev/null 2>&1 \
    || die "no ${STAGE_REGISTRY} credentials in ${authfile} (a plain auth.json with .auths[\"${STAGE_REGISTRY}\"].auth)"
  current="${WORKDIR}/pull-secret.json" merged="${WORKDIR}/pull-secret-merged.json"
  oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d >"$current"
  jq --arg r "$STAGE_REGISTRY" --slurpfile a "$authfile" '.auths[$r] = $a[0].auths[$r]' "$current" >"$merged"
  if jq -e --arg r "$STAGE_REGISTRY" --slurpfile m "$merged" '.auths[$r] == $m[0].auths[$r]' "$current" >/dev/null; then
    echo "${STAGE_REGISTRY} credentials already present"
    return 0
  fi
  oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson="$merged" >/dev/null
  echo "${STAGE_REGISTRY} credentials added"
  wait_for_nodes true
}

# 3. (dev) Catalog, pinned to the digest the tag points at now, so the install is
# reproducible and the installed catalog is visible on the cluster. An existing
# pin is kept unless --catalog-image is given: re-running must not move the
# cluster to a newer build behind the user's back.
# args: <image> <explicit: true|false>
function install_catalog() {
  header_text "Catalog"
  local image="$1" explicit="$2" digest pinned current
  current="$(oc get catalogsource "$CATALOG_NAME" -n openshift-marketplace -o jsonpath='{.spec.image}' 2>/dev/null || true)"
  if [ -n "$current" ] && [ "$explicit" = false ]; then
    echo "catalog image: ${current} (already installed; pass --catalog-image to change it)"
    retry 60 5 "catalog to be READY" catalog_ready
    return 0
  fi
  if [[ "$image" == *@sha256:* ]]; then
    pinned="$image"
  else
    digest="$(skopeo --command-timeout 60s inspect --no-creds "docker://${image}" | jq -r .Digest)" \
      || die "cannot inspect catalog image ${image}"
    pinned="${image%:*}@${digest}"
  fi
  echo "catalog image: ${pinned} (from ${image})"
  oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${CATALOG_NAME}
  namespace: openshift-marketplace
  annotations:
    functions.dev/catalog-image-requested: "${image}"
spec:
  sourceType: grpc
  image: ${pinned}
  displayName: Serverless Functions Operator
EOF
  retry 60 5 "catalog to be READY" catalog_ready
}

# 4. OpenShift Serverless (Knative), the runtime functions are deployed onto.
function install_serverless() {
  header_text "OpenShift Serverless operator + KnativeServing"
  oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${SERVERLESS_NS}
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${SERVING_NS}
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: serverless-operator
  namespace: ${SERVERLESS_NS}
spec: {}
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${SERVERLESS_SUB}
  namespace: ${SERVERLESS_NS}
spec:
  channel: stable
  name: serverless-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
  retry 90 10 "Serverless operator CSV to succeed" csv_succeeded "$SERVERLESS_SUB" "$SERVERLESS_NS"
  # The KnativeServing CRD and its webhook come up with the operator; retry the
  # apply. (The manifest lives in a variable: a here-doc could be read only once.)
  local serving
  serving="$(cat <<EOF
apiVersion: operator.knative.dev/v1beta1
kind: KnativeServing
metadata:
  name: knative-serving
  namespace: ${SERVING_NS}
spec: {}
EOF
)"
  retry 30 10 "KnativeServing to be accepted" apply_manifest "$serving"
  retry 60 10 "KnativeServing to be ready" \
    oc wait knativeserving/knative-serving -n "$SERVING_NS" --for=condition=Ready --timeout=10s
}

# 5. Serverless Functions operator; it deploys the console plugin itself.
function install_functions() {
  header_text "Serverless Functions operator"
  local channel="$1" csv
  oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${FUNCTIONS_SUB}
  namespace: ${FUNCTIONS_NS}
spec:
  channel: ${channel}
  name: serverless-functions
  source: ${CATALOG_NAME}
  sourceNamespace: openshift-marketplace
EOF
  retry 90 10 "Functions operator CSV to succeed" csv_succeeded "$FUNCTIONS_SUB" "$FUNCTIONS_NS"
  csv="$(oc get subscription "$FUNCTIONS_SUB" -n "$FUNCTIONS_NS" -o jsonpath='{.status.installedCSV}')"
  echo "installed: ${csv}"
  wait_for_plugin
}

function wait_for_plugin() {
  retry 60 10 "console plugin deployment to be available" \
    oc wait deployment/"$CONSOLE_PLUGIN" -n "$FUNCTIONS_NS" --for=condition=Available --timeout=10s
}

function find_operator_sdk() {
  local sdk="${OPERATOR_SDK:-${REPO_ROOT}/bin/operator-sdk}"
  if [ ! -x "$sdk" ] && [ -z "${OPERATOR_SDK:-}" ]; then
    make -s -C "$REPO_ROOT" operator-sdk >&2 || die "cannot fetch operator-sdk (make operator-sdk)"
  fi
  [ -x "$sdk" ] || die "operator-sdk not found: $sdk"
  echo "$sdk"
}

# 5. (staged) The staged release has no catalog: install the bundle the way
# `operator-sdk run bundle` does (a one-bundle catalog + subscription). The
# bundle is pinned to its digest; its Subscription records what was requested.
# operator-sdk reads the bundle locally first, through DOCKER_CONFIG; nodes pull
# with the global pull secret.
# operator-sdk creates its subscription with Manual approval and approves only
# its own install plan. OLM resolves all subscriptions of a namespace together,
# so any operator subscribed later in openshift-operators (e.g. OpenShift
# Pipelines for verify-release.sh stage c) would get a Manual plan nobody
# approves. The one-bundle catalog has nothing to upgrade to: Automatic is safe.
function automatic_approval() {
  [ "$(oc get subscription "$FUNCTIONS_SUB" -n "$FUNCTIONS_NS" -o jsonpath='{.spec.installPlanApproval}')" != Automatic ] \
    || return 0
  oc patch subscription "$FUNCTIONS_SUB" -n "$FUNCTIONS_NS" --type=merge -p '{"spec":{"installPlanApproval":"Automatic"}}' >/dev/null
  echo "subscription ${FUNCTIONS_SUB}: install plan approval set to Automatic"
}

# args: <bundle-image> <authfile>
function install_functions_bundle() {
  header_text "Serverless Functions operator (bundle)"
  local image="$1" authfile="$2" sub csv digest pinned sdk
  sub="$(functions_sub)"
  if [ -n "$sub" ]; then
    csv="$(oc get subscription "$sub" -n "$FUNCTIONS_NS" -o jsonpath='{.status.installedCSV}')"
    echo "already installed: ${csv:-<no CSV yet>} (subscription ${sub}, bundle $(oc get subscription "$sub" -n "$FUNCTIONS_NS" \
      -o jsonpath='{.metadata.annotations.functions\.dev/bundle-image}'))"
    echo "to install another bundle: operator-sdk cleanup ${FUNCTIONS_PACKAGE} -n ${FUNCTIONS_NS}, then re-run"
    FUNCTIONS_SUB="$sub"
    retry 90 10 "Functions operator CSV to succeed" csv_succeeded "$FUNCTIONS_SUB" "$FUNCTIONS_NS"
    automatic_approval
    wait_for_plugin
    return 0
  fi
  if [[ "$image" == *@sha256:* ]]; then
    pinned="$image"
  else
    digest="$(skopeo --command-timeout 60s inspect --authfile "$authfile" "docker://${image}" | jq -r .Digest)" \
      || die "cannot inspect bundle image ${image}"
    pinned="${image%:*}@${digest}"
  fi
  echo "bundle image: ${pinned} (from ${image})"
  sdk="$(find_operator_sdk)"
  mkdir -p "${WORKDIR}/docker"
  cp "$authfile" "${WORKDIR}/docker/config.json"
  DOCKER_CONFIG="${WORKDIR}/docker" "$sdk" run bundle "$pinned" -n "$FUNCTIONS_NS" \
    --install-mode AllNamespaces --security-context-config restricted --timeout 10m \
    || die "operator-sdk run bundle failed"
  FUNCTIONS_SUB="$(functions_sub)"
  [ -n "$FUNCTIONS_SUB" ] || die "operator-sdk created no subscription for ${FUNCTIONS_PACKAGE}"
  oc annotate subscription "$FUNCTIONS_SUB" -n "$FUNCTIONS_NS" --overwrite \
    "functions.dev/bundle-image=${pinned}" "functions.dev/bundle-image-requested=${image}" >/dev/null
  automatic_approval
  csv="$(oc get subscription "$FUNCTIONS_SUB" -n "$FUNCTIONS_NS" -o jsonpath='{.status.installedCSV}')"
  echo "installed: ${csv}"
  wait_for_plugin
}

# 6. Enable the plugin. On 4.19+ the allowlist is consoles.operator.openshift.io
# spec.plugins (console.config.openshift.io silently ignores it).
function enable_console_plugin() {
  header_text "Console plugin"
  local plugins
  plugins="$(oc get consoles.operator.openshift.io cluster -o json | jq -c '.spec.plugins // []')"
  if jq -e --arg p "$CONSOLE_PLUGIN" 'index($p) != null' <<<"$plugins" >/dev/null; then
    echo "${CONSOLE_PLUGIN} already enabled"
    return 0
  fi
  oc patch consoles.operator.openshift.io cluster --type=merge \
    -p "$(jq -c --arg p "$CONSOLE_PLUGIN" '{spec: {plugins: (. + [$p])}}' <<<"$plugins")"
  retry 60 10 "console to roll out with the plugin" \
    oc rollout status deployment/console -n openshift-console --timeout=10s
}

function summary() {
  header_text "Installed"
  oc get subscription "$SERVERLESS_SUB" -n "$SERVERLESS_NS" -o jsonpath='Serverless:  {.status.installedCSV}{"\n"}'
  oc get subscription "$FUNCTIONS_SUB" -n "$FUNCTIONS_NS" -o jsonpath='Functions:   {.status.installedCSV}{"\n"}'
  if [ "$1" = dev ]; then
    oc get catalogsource "$CATALOG_NAME" -n openshift-marketplace -o jsonpath='Catalog:     {.spec.image}{"\n"}'
  else
    oc get subscription "$FUNCTIONS_SUB" -n "$FUNCTIONS_NS" \
      -o jsonpath='Bundle:      {.metadata.annotations.functions\.dev/bundle-image}{"\n"}'
  fi
  oc get pods -n "$FUNCTIONS_NS" --no-headers -o custom-columns='POD:.metadata.name,STATUS:.status.phase' \
    | sed 's/^/  /'
  echo "Console:     $(oc get consoles.config.openshift.io cluster -o jsonpath='{.status.consoleURL}')/faas"
}

function main() {
  local mode="dev" catalog="$DEFAULT_CATALOG_IMAGE" catalog_explicit=false channel="candidate-v2" channel_explicit=false
  local authfile="" bundle="$DEFAULT_BUNDLE_IMAGE" bundle_explicit=false fail_if_installed=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode) mode="${2:?--mode needs a value}"; shift 2 ;;
      --catalog-image) catalog="${2:?--catalog-image needs a value}"; catalog_explicit=true; shift 2 ;;
      --channel) channel="${2:?--channel needs a value}"; channel_explicit=true; shift 2 ;;
      --registry-authfile) authfile="${2:?--registry-authfile needs a value}"; shift 2 ;;
      --bundle-image) bundle="${2:?--bundle-image needs a value}"; bundle_explicit=true; shift 2 ;;
      --fail-if-installed) fail_if_installed=true; shift ;;
      -h|--help) sed -n '3,/^$/{s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; exit 0 ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  case "$mode" in
    dev)
      [ -z "$authfile" ] && [ "$bundle_explicit" = false ] \
        || die "--registry-authfile and --bundle-image are only used with --mode staged" ;;
    staged)
      [ "$catalog_explicit" = false ] && [ "$channel_explicit" = false ] \
        || die "--catalog-image and --channel are only used with --mode dev (the staged release has no catalog)"
      [ -n "$authfile" ] || die "--mode staged needs --registry-authfile <auth.json with ${STAGE_REGISTRY} credentials>"
      [ -r "$authfile" ] || die "cannot read ${authfile}" ;;
    *) die "unknown mode '$mode' (valid: dev, staged)" ;;
  esac
  local tool
  for tool in oc jq yq skopeo; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
  done
  oc whoami >/dev/null 2>&1 || die "not logged in to a cluster (oc whoami failed)"
  [ "$(oc auth can-i '*' '*' --all-namespaces 2>/dev/null)" = "yes" ] || die "cluster-admin rights required"

  [ "$fail_if_installed" = false ] || refuse_existing_install
  WORKDIR="$(umask 077 && mktemp -d)"
  echo "cluster: $(oc whoami --show-server)  user: $(oc whoami)  mode: ${mode}"

  if [ "$mode" = dev ]; then
    install_mirror_set dev
    install_catalog "$catalog" "$catalog_explicit"
    install_serverless
    install_functions "$channel"
  else
    # Refuse a dev cluster before touching anything.
    refuse_mirror_sets_to "$KONFLUX_REPO" "Konflux" "this cluster was installed with --mode dev; staged needs a cluster without it"
    install_stage_pull_secret "$authfile"
    install_mirror_set staged
    install_serverless
    install_functions_bundle "$bundle" "$authfile"
  fi
  enable_console_plugin
  summary "$mode"
}

main "$@"
