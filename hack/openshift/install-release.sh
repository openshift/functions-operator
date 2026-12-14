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
# After the release no mirror is needed:
#
#   released  the product as customers get it: the Functions operator from the
#           cluster's default redhat-operators catalog, images from
#           registry.redhat.io with the cluster's own pull secret. No mirror
#           set, no extra credentials; a cluster with a dev or staged mirror
#           set is refused (it would redirect the release images).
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
#   install-release.sh [--mode dev|staged|released] [options]
#     --mode <mode>                dev (default), staged or released
#     --fail-if-installed          stop, changing nothing, if any part of a
#                                  Serverless Functions install is found (mirror
#                                  set, catalog, subscription or CSV)
#     --func-binary-source <url>   after installing, override the func tarball
#                                  URL the operator hands to the plugin
#                                  (FUNC_BINARY_SOURCE). Pre-release escape
#                                  hatch: the release URL (CGW) publishes at
#                                  release time; point it at an existing
#                                  tarball (e.g. the rolling CI artifact) to
#                                  exercise the full deploy flow early. The
#                                  override is set on the Functions
#                                  subscription (spec.config.env; patching
#                                  the deployments is reverted by OLM / the
#                                  operator) and is visible to
#                                  verify-release.sh (the CSV value and the
#                                  deployment value disagree -> warning)
#   dev:
#     --catalog-image <ref>        default: the latest Konflux FBC catalog for OCP 4.22,
#                                  pinned to its digest at the first install; later
#                                  runs keep that pin unless this option is given
#   dev:
#     --channel <name>             Functions operator channel (default: candidate-v2)
#     --registry-authfile <file>   optional; its entries are merged into the
#                                  global pull secret, to pull a private catalog
#                                  image (e.g. an IIB on the engineering registry)
#   staged:
#     --registry-authfile <file>   required; plain auth.json (credential helpers
#                                  are not read). ALL its entries are merged into
#                                  the cluster's global pull secret: the
#                                  registry.stage.redhat.io credentials for the
#                                  operands, plus any others, e.g. for pulling a
#                                  private catalog image
#     --bundle-image <ref>         default: the staged functions-operator-bundle:2.0,
#                                  pinned to its digest at install (the
#                                  operator-sdk run bundle path). An installed
#                                  operator is kept; to install another bundle, first
#                                  `operator-sdk cleanup serverless-functions -n openshift-operators`
#     --catalog-image <ref>        install from an index instead of the bundle,
#                                  e.g. a stage-release IIB
#                                  (registry-proxy.engineering.redhat.com/rh-osbs/iib:<n>);
#                                  its registry needs an entry in --registry-authfile
#     --channel <name>             Functions operator channel, with --catalog-image
#                                  (default: candidate-v2)
#   released:
#     --channel <name>             Functions operator channel (default: candidate-v2)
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
RELEASED_CATALOG="redhat-operators"
OPERATOR_DEPLOYMENT="func-operator-controller-manager"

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

# 1. Credentials in the cluster's global pull secret, so nodes and the
# catalog operator can pull: every entry of the authfile is merged in (the
# stage registry for the operands in staged mode, e.g. registry-proxy for a
# private catalog image in any mode). The file never leaves WORKDIR and
# nothing is printed.
# args: <authfile> <require-stage-entry: true|false>
function install_pull_secret() {
  header_text "Global pull secret"
  local authfile="$1" require_stage="$2" current merged
  jq -e '.auths | length > 0' "$authfile" >/dev/null 2>&1 \
    || die "no registry credentials in ${authfile} (a plain auth.json with .auths[...].auth entries)"
  if [ "$require_stage" = true ]; then
    jq -e --arg r "$STAGE_REGISTRY" '.auths[$r].auth // empty' "$authfile" >/dev/null 2>&1 \
      || die "no ${STAGE_REGISTRY} credentials in ${authfile} (staged mode pulls the operands from there)"
  fi
  current="${WORKDIR}/pull-secret.json" merged="${WORKDIR}/pull-secret-merged.json"
  oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d >"$current"
  jq --slurpfile a "$authfile" '.auths += $a[0].auths' "$current" >"$merged"
  if jq -e --slurpfile a "$authfile" \
       '(.auths) as $c | $a[0].auths | to_entries | all(.key as $k | ($c[$k] // {}) == .value)' "$current" >/dev/null; then
    echo "credentials already present"
    return 0
  fi
  oc set data secret/pull-secret -n openshift-config --from-file=.dockerconfigjson="$merged" >/dev/null
  echo "credentials added: $(jq -r --slurpfile a "$authfile" '$a[0].auths | keys | join(", ")' -n)"
  wait_for_nodes true
}

# 3. Catalog, pinned to the digest the tag points at now, so the install is
# reproducible and the installed catalog is visible on the cluster. An existing
# pin is kept unless --catalog-image is given: re-running must not move the
# cluster to a newer build behind the user's back.
# args: <image> <explicit: true|false> [<authfile> for a private registry]
function install_catalog() {
  header_text "Catalog"
  local image="$1" explicit="$2" authfile="${3:-}" digest pinned current skopeo_auth
  current="$(oc get catalogsource "$CATALOG_NAME" -n openshift-marketplace -o jsonpath='{.spec.image}' 2>/dev/null || true)"
  if [ -n "$current" ] && [ "$explicit" = false ]; then
    echo "catalog image: ${current} (already installed; pass --catalog-image to change it)"
    retry 60 5 "catalog to be READY" catalog_ready
    return 0
  fi
  if [[ "$image" == *@sha256:* ]]; then
    pinned="$image"
  else
    if [ -n "$authfile" ]; then skopeo_auth=(--authfile "$authfile"); else skopeo_auth=(--no-creds); fi
    digest="$(skopeo --command-timeout 60s inspect --no-tags "${skopeo_auth[@]}" "docker://${image}" | jq -r .Digest)" \
      || die "cannot inspect catalog image ${image} (needs credentials in the authfile?)"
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
# released: the package and channel are in the default catalog. Before the
# release they are not, and a subscription would just wait forever.
# args: <channel>
function require_released_package() {
  header_text "Released catalog (${RELEASED_CATALOG})"
  local channels
  retry 30 10 "${RELEASED_CATALOG} catalog to be READY" released_catalog_ready
  channels="$(oc get packagemanifests -n openshift-marketplace -l "catalog=${RELEASED_CATALOG}" -o json \
    | jq -r --arg p "$FUNCTIONS_PACKAGE" '.items[] | select(.metadata.name == $p) | .status.channels[].name')"
  [ -n "$channels" ] \
    || die "${FUNCTIONS_PACKAGE} is not in the ${RELEASED_CATALOG} catalog: not released yet (before the release use --mode staged)"
  grep -qx "$1" <<<"$channels" \
    || die "${FUNCTIONS_PACKAGE} in ${RELEASED_CATALOG} has no channel '$1' (channels: $(paste -sd, <<<"$channels")); pass --channel"
  echo "${FUNCTIONS_PACKAGE} is in ${RELEASED_CATALOG} (channels: $(paste -sd, <<<"$channels"))"
}

function released_catalog_ready() {
  [ "READY" = "$(oc get catalogsource "$RELEASED_CATALOG" -n openshift-marketplace \
    -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null)" ]
}

function install_functions() {
  header_text "Serverless Functions operator"
  local channel="$1" source="${2:-$CATALOG_NAME}" csv
  oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: ${FUNCTIONS_SUB}
  namespace: ${FUNCTIONS_NS}
spec:
  channel: ${channel}
  name: serverless-functions
  source: ${source}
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

# FUNC_BINARY_SOURCE in a deployment's first container, empty if unset.
# args: <deployment>
function deployment_binary_source() {
  oc get deployment "$1" -n "$FUNCTIONS_NS" \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="FUNC_BINARY_SOURCE")].value}' 2>/dev/null
}

# args: <deployment> <url>
function deployment_has_binary_source() {
  [ "$(deployment_binary_source "$1")" = "$2" ]
}

# Post-install override of the func tarball URL. FUNC_BINARY_SOURCE comes from
# the CSV onto the operator deployment; the operator reads it at startup and
# injects it into the plugin deployment, the plugin into every generated
# workflow. Both deployments are reconciled (operator: by OLM from the CSV;
# plugin: by the operator), so patching either directly is reverted at once.
# The supported OLM override is the subscription's spec.config.env: OLM merges
# it into the operator deployment and keeps it there. The operator then
# restarts and re-renders the plugin. Waits for both deployments to carry the
# URL and finish rolling out.
# args: <url>
function override_func_binary_source() {
  header_text "Func binary source override"
  local url="$1" sub csv csv_url env
  sub="$(functions_sub)"
  [ -n "$sub" ] || die "no subscription for ${FUNCTIONS_PACKAGE} in ${FUNCTIONS_NS}: nothing to override"
  csv="$(oc get subscription "$sub" -n "$FUNCTIONS_NS" -o jsonpath='{.status.installedCSV}')"
  csv_url=""
  [ -z "$csv" ] || csv_url="$(oc get csv "$csv" -n "$FUNCTIONS_NS" -o json | jq -r '
    [.spec.install.spec.deployments[].spec.template.spec.containers[].env[]?
     | select(.name == "FUNC_BINARY_SOURCE") | .value][0] // empty')"
  echo "csv declares:        ${csv_url:-<none>}"
  echo "overriding with:     ${url} (subscription ${sub}, spec.config.env)"
  # A merge patch replaces the whole env list: keep any other entries.
  env="$(oc get subscription "$sub" -n "$FUNCTIONS_NS" -o json | jq -c --arg u "$url" '
    [(.spec.config.env // [])[] | select(.name != "FUNC_BINARY_SOURCE")] + [{name: "FUNC_BINARY_SOURCE", value: $u}]')"
  oc patch subscription "$sub" -n "$FUNCTIONS_NS" --type=merge \
    -p "{\"spec\":{\"config\":{\"env\":${env}}}}" >/dev/null
  retry 30 10 "OLM to set the func binary source on the operator deployment" \
    deployment_has_binary_source "$OPERATOR_DEPLOYMENT" "$url"
  retry 30 10 "operator to roll out with the new func binary source" \
    oc rollout status deployment/"$OPERATOR_DEPLOYMENT" -n "$FUNCTIONS_NS" --timeout=10s
  retry 30 10 "operator to set the func binary source on the console plugin" \
    deployment_has_binary_source "$CONSOLE_PLUGIN" "$url"
  retry 60 10 "console plugin to roll out with the new func binary source" \
    oc rollout status deployment/"$CONSOLE_PLUGIN" -n "$FUNCTIONS_NS" --timeout=10s
  echo "operator and console plugin use: ${url}"
  echo "to undo: oc patch subscription ${sub} -n ${FUNCTIONS_NS} --type=json -p '[{\"op\":\"remove\",\"path\":\"/spec/config/env\"}]'"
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
    digest="$(skopeo --command-timeout 60s inspect --no-tags --authfile "$authfile" "docker://${image}" | jq -r .Digest)" \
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
  if [ "$1" = released ]; then
    echo "Catalog:     ${RELEASED_CATALOG} (released)"
  elif oc get catalogsource "$CATALOG_NAME" -n openshift-marketplace >/dev/null 2>&1; then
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
  local authfile="" bundle="$DEFAULT_BUNDLE_IMAGE" bundle_explicit=false fail_if_installed=false func_binary_source=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode) mode="${2:?--mode needs a value}"; shift 2 ;;
      --catalog-image) catalog="${2:?--catalog-image needs a value}"; catalog_explicit=true; shift 2 ;;
      --channel) channel="${2:?--channel needs a value}"; channel_explicit=true; shift 2 ;;
      --registry-authfile) authfile="${2:?--registry-authfile needs a value}"; shift 2 ;;
      --bundle-image) bundle="${2:?--bundle-image needs a value}"; bundle_explicit=true; shift 2 ;;
      --fail-if-installed) fail_if_installed=true; shift ;;
      --func-binary-source) func_binary_source="${2:?--func-binary-source needs a value}"; shift 2 ;;
      -h|--help) sed -n '3,/^$/{s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; exit 0 ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  case "$mode" in
    dev)
      [ "$bundle_explicit" = false ] || die "--bundle-image is only used with --mode staged"
      [ -z "$authfile" ] || [ -r "$authfile" ] || die "cannot read ${authfile}" ;;
    staged)
      [ -n "$authfile" ] || die "--mode staged needs --registry-authfile <auth.json with ${STAGE_REGISTRY} credentials>"
      [ -r "$authfile" ] || die "cannot read ${authfile}"
      if [ "$catalog_explicit" = true ]; then
        [ "$bundle_explicit" = false ] \
          || die "--bundle-image installs the bundle directly; with --catalog-image there is no bundle to run"
      else
        [ "$channel_explicit" = false ] || die "--channel is only used with --catalog-image"
      fi ;;
    released)
      [ "$bundle_explicit" = false ] || die "--bundle-image is only used with --mode staged"
      [ "$catalog_explicit" = false ] || die "--catalog-image is not used with --mode released (it installs from ${RELEASED_CATALOG})"
      [ -z "$authfile" ] || die "--registry-authfile is not used with --mode released (the cluster's own pull secret covers registry.redhat.io)" ;;
    *) die "unknown mode '$mode' (valid: dev, staged, released)" ;;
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

  if [ "$mode" = released ]; then
    refuse_mirror_sets_to "$KONFLUX_REPO" "Konflux" "this cluster was installed with --mode dev; released needs a cluster without it"
    refuse_mirror_sets_to "$STAGE_REPO" "the stage registry" "this cluster was installed with --mode staged; released needs a cluster without it"
    require_released_package "$channel"
    install_serverless
    install_functions "$channel" "$RELEASED_CATALOG"
  elif [ "$mode" = dev ]; then
    [ -z "$authfile" ] || install_pull_secret "$authfile" false
    install_mirror_set dev
    install_catalog "$catalog" "$catalog_explicit" "$authfile"
    install_serverless
    install_functions "$channel"
  else
    # Refuse a dev cluster before touching anything.
    refuse_mirror_sets_to "$KONFLUX_REPO" "Konflux" "this cluster was installed with --mode dev; staged needs a cluster without it"
    install_pull_secret "$authfile" true
    install_mirror_set staged
    install_serverless
    if [ "$catalog_explicit" = true ]; then
      install_catalog "$catalog" true "$authfile"
      install_functions "$channel"
    else
      install_functions_bundle "$bundle" "$authfile"
    fi
  fi
  [ -z "$func_binary_source" ] || override_func_binary_source "$func_binary_source"
  enable_console_plugin
  summary "$mode"
}

main "$@"
