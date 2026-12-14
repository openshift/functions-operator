#!/usr/bin/env bash
#
# Release verification for Serverless Functions (SRVOCF-1204).
#
# Checks that release artifacts are consistent and work, against an
# environment that someone else prepared (manual run, Jenkins, Prow). It does
# not create clusters or install the operator.
#
# Subcommands:
#
#   gen-versions --functions-ref <ref> [--release <name>] [--func-binary-url <url>]
#       Print the expected release references (versions.yaml) to stdout. The
#       values are read from openshift/functions Dockerfile.func-cli-artifacts.rhel9
#       at <ref> (tag, branch or commit), which is where the release build pins
#       the images baked into the func binary. Never hand-edit these values.
#
#   run [options]
#       Run the selected stages and write a JSON report.
#         --mode dev|staged|released where the release artifacts come from (default: dev)
#         --stages <list>            comma-separated stages (default: a,d; b is
#                                    added before c and d)
#         --report <file>            JSON report path (default: ./verify-release-report.json)
#         --func-bin <path>          additionally check a local func binary (e.g. a
#                                    source build); later stages then use it
#                                    instead of the tarball's
#         --check-published           also verify the published tarball against
#                                    the release's (B9; post-release mode; env
#                                    CHECK_PUBLISHED_TARBALL=true for CI)
#         --keep                     keep the work directory (downloads) for debugging
#         --junit <file>             also write the results as JUnit XML (for CI)
#       dev mode (release candidate builds, before staging):
#         --expected <versions.yaml> expected references (see gen-versions); the
#                                    func tarball comes from its func_binary_url.
#                                    Without it, the build the cluster runs is
#                                    verified: the commit the running operator's
#                                    func was built from gives the expected
#                                    references, and the CLI comes from the
#                                    Konflux CLI artifacts image of that commit
#         --func-binary-url <url>    override func_binary_url from versions.yaml;
#                                    without --expected, required for stage d
#                                    (the URL the GitHub runner downloads, and
#                                    the one D2 expects in the workflow)
#       staged mode (what a stage release put on registry.stage.redhat.io):
#         --registry-authfile <file> registry.stage.redhat.io credentials (required)
#         --cli-artifacts-image <ref> default: the staged
#                                    functions-func-cli-artifacts-rhel9:2.0 (the
#                                    image CGW takes the func tarballs from)
#         --bundle-image <ref>       default: the staged functions-operator-bundle:2.0
#         --expected <versions.yaml> optional; default: generated from the
#                                    openshift/functions commit in the CLI
#                                    artifacts image's vcs-ref label
#         --func-binary-url <url>    the func tarball URL D2 expects in the
#                                    generated workflow; default: the release's
#                                    CGW URL for the installed CSV version
#                                    (${CGW_BASE_URL}/<version>/func-linux-amd64.tar.gz).
#                                    The tarball under test always comes from
#                                    the CLI artifacts image (CGW publishes it)
#       released mode (after the release, operator installed from redhat-operators
#       with install-release.sh --mode released): the staged artifacts stay the
#       reference, so B6 shows the release is what was verified on stage; the
#       options are the staged ones. B1 expects the cluster to pull from
#       registry.redhat.io (no mirror), and --check-published (B9) is on.
#
#       stage d (needs a cluster prepared by install-release.sh, oc logged in):
#         --github-token-file <file> fine-grained GitHub PAT (required); permissions:
#                                    Administration, Contents, Workflows, Secrets,
#                                    Variables (read/write), Actions (read)
#         --github-owner <login>     owner of the throwaway repos (default: the
#                                    token's user)
#         --runtime node|quarkus     function runtime (default: node)
#         --namespace <ns>           test namespace (default: tp1-verify-<random>)
#         --timeout <seconds>        per workflow run (default: 1200)
#
#       stage c (needs a cluster with the operator installed by install-release.sh
#       in the same mode, oc logged in, Go; the cluster must reach ttl.sh):
#         --e2e-deployer raw|knative deployer the suite deploys with (default: raw,
#                                    the productized func's default)
#         --e2e-skip <regex>         spec texts to skip (default: the specs that
#                                    cannot run with on-cluster builds, see
#                                    run-e2e-tests.sh; "" runs all)
#         --e2e-timeout <duration>   whole-suite timeout (default: 90m)
#
#       The registry auth file is a plain containers auth.json, e.g.:
#         skopeo login --authfile ~/stage-auth.json registry.stage.redhat.io
#       (credential helpers such as "credsStore": "pass" are not read).
#
# Stages:
#   a  Image reference consistency (no cluster needed):
#        A1  func version -o json reports the expected utils image (socat, tar)
#        A2  release image refs embedded in the binary: expected utils and kafka
#            digests present, exactly one digest of each
#        A3  S2I builder images embedded in the binary (pulled by GitHub runners)
#        A4  the func tarball: obtained (dev: downloaded from func_binary_url;
#            staged: extracted from the CLI artifacts image), func at the archive
#            root, then A1-A3 and A5/A6 on the binary inside
#        A5  (dev) every embedded release digest exists in the Konflux build
#            registry (the mirror in .tekton/images-mirror-set.yaml)
#        A6  (staged) every embedded release digest, and every image the bundle
#            references, exists on registry.stage.redhat.io
#        A7  (staged) the func inside the bundle's operator image embeds the same
#            utils and kafka digests as expected (operator and CLI agree)
#   b  The installed operator; runs automatically before c and d, which are
#      skipped if B1 or B2 fail:
#        B1  the cluster pulls the release images from the mode's source (dev:
#            Konflux mirror, staged: stage mirror; mixed fails)
#        B2  the functions operator CSV in openshift-operators succeeded
#        B3  the func inside the running operator image embeds the expected
#            utils and kafka digests (operator and CLI agree)
#        B4  the operator's deployments and the console plugin run images listed
#            in the installed CSV's relatedImages; the plugin runs the CSV's
#            CONSOLE_PLUGIN_IMAGE
#        B5  every image the running operator's func references (utils, kafka
#            adapter, Tekton task images, S2I builders) is listed in
#            relatedImages: disconnected installs mirror only that list
#            (FAILS until SRVOCF-1268)
#        B6  (staged) the installed CSV is the staged bundle's: same name and
#            images
#        B7  (warning) every relatedImages entry is used by the product: a
#            leftover is a stale entry, or usage these checks do not exercise
#        B8  the operator's FUNC_BINARY_SOURCE matches the CSV's (warns when
#            an install-release.sh --func-binary-source override is in play)
#        B9  (--check-published) the published func tarball is downloadable
#            and identical to the release's (sha256); post-release mode
#   c  Operator e2e suite (test/e2e) against the release candidate, opt-in: it
#      installs Gitea and OpenShift Pipelines if missing; the suite takes ~5 min:
#        C0  Gitea and Pipelines present (installed with prepare-ocp-cluster.sh)
#        C1  one result per spec; the candidate func is the client, all builds
#            run on-cluster (FUNC_REMOTE=true), the catalog-installed operator
#            reconciles
#        C2  every suite pod that used a utils image (tar upload, Tekton
#            scaffold/s2i/deploy steps) ran the release utils image
#        C3  (warning) the suite's pods pull only Red Hat images, besides the
#            function images the suite built
#        C4  the function pods ran with the requested deployer (--e2e-deployer)
#        C5  every image the suite's builds and deploys pulled is listed in the
#            CSV relatedImages (besides the suite's function images and the
#            images OpenShift Pipelines injects); FAILS until SRVOCF-1268
#   d  Plugin flow with real GitHub Actions, through the console plugin
#      backend's REST API (the endpoints the UI calls), as a test ServiceAccount:
#        D0  setup: plugin backend reachable, GitHub token valid; a warning if
#            the port-forward to the plugin had to be restarted during the run
#        D1  GitHub token stored; function created (repo, scoped kubeconfig
#            secret and workflow made by the plugin), with a plain and a
#            secret-backed env var
#        D2  generated workflow: s2i builder, and it installs func from the
#            expected tarball URL: the operator's FUNC_BINARY_SOURCE (what the
#            plugin actually uses; an install-time override shows up there),
#            else --func-binary-url, else the expected file's / the derived
#            CGW URL
#        D3  first workflow run (the plugin's scaffold commit) succeeds; the
#            function answers. Works for both deployers: knative (the plugin
#            pins deployer: knative, SRVOCF-1261) and raw (the productized func's default when nothing is pinned); a
#            raw function without a Route is reached through a port-forward and
#            reported as a warning
#            If the workflow's tarball URL does not answer (a CGW URL before the
#            release publishes it: SRVOCF-1265), the failure says so
#        D5  source change committed through the plugin: run succeeds, new
#            revision, new image, new response
#        D6  the in-cluster dialer pods pulled the release utils image
#            (names the upstream image if it saw one)
#        D7  no "failed to sync Function CR" in the run logs (FAILS until SRVOCF-1145)
#        D8  cleanup, checked: stored token, GitHub repo, namespace
#        D9  env vars in the service spec and inside the running function
#      Interrupted runs still clean up (unless --keep).
#
# Requirements: bash, curl, jq, yq (mikefarah v4), strings (binutils), tar;
# skopeo for A5/A6 (A5 is skipped without it); oc for staged mode
# (oc image extract); oc, go and make for stage c.
#
# Exit code: 0 if no check failed, 1 if any check failed (failures caused by an
# open ticket name it in their note), 2 on usage or setup
# errors.

set -o errexit
set -o nounset
set -o pipefail

BASEDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${BASEDIR}/../.." && pwd)"
MIRROR_SET="${REPO_ROOT}/.tekton/images-mirror-set.yaml"

FUNCTIONS_RAW_URL="https://raw.githubusercontent.com/openshift/functions"
FUNCTIONS_RELEASES_URL="https://github.com/openshift/functions/releases/download"
CLI_DOCKERFILE="Dockerfile.func-cli-artifacts.rhel9"
PROD_REGISTRY="registry.redhat.io"
STAGE_REGISTRY="registry.stage.redhat.io"
PRODUCT_PATH="openshift-serverless-tech-preview"
RELEASE_REGISTRY="${PROD_REGISTRY}/${PRODUCT_PATH}"
UTILS_REPO="functions-utils-rhel9"
KAFKA_REPO="functions-adapter-kafka-rhel9"
DEFAULT_CLI_ARTIFACTS_IMAGE="${STAGE_REGISTRY}/${PRODUCT_PATH}/functions-func-cli-artifacts-rhel9:2.0"
DEFAULT_BUNDLE_IMAGE="${STAGE_REGISTRY}/${PRODUCT_PATH}/functions-operator-bundle:2.0"
# Where a release publishes the func tarballs (SRVOCF-1265), one directory per
# version; the operator injects that URL into the plugin (SRVOCF-1264).
CGW_BASE_URL="https://mirror.openshift.com/pub/cgw/serverless-functions"
CLI_TARBALL_PATH="/usr/share/func/linux_amd64/func-linux-amd64.tar.gz"
# The operator image carries its own func (Dockerfile.rhel9: COPY --from=func-cli).
OPERATOR_FUNC_PATH="/func/func"
# A release image ref: registry.redhat.io/<path>@sha256:<64 hex>. Go binaries
# store strings back to back without separators, so the digest length must be
# exact or the match runs into the next string.
RELEASE_REF_RE='registry\.redhat\.io/[a-z0-9/._-]+@sha256:[a-f0-9]{64}'

if [ -t 1 ]; then
  C_PASS=$'\e[32m' C_FAIL=$'\e[31m' C_WARN=$'\e[33m' C_SKIP=$'\e[36m' C_HEAD=$'\e[1m' C_OFF=$'\e[0m'
else
  C_PASS="" C_FAIL="" C_WARN="" C_SKIP="" C_HEAD="" C_OFF=""
fi

function die() { echo "error: $*" >&2; exit 2; }
function header_text() { echo "${C_HEAD}== $*${C_OFF}"; }

# Retry a command until it succeeds or the attempts run out (same helper as
# prepare-ocp-cluster.sh and install-release.sh).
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

function require_tools() {
  local tool missing=()
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  [ ${#missing[@]} -eq 0 ] || die "missing required tools: ${missing[*]}"
}

# registry.redhat.io/x -> registry.stage.redhat.io/x (stage repos use the prod names).
function to_stage() {
  if [[ "$1" == "${PROD_REGISTRY}/"* ]]; then
    echo "${STAGE_REGISTRY}/${1#"${PROD_REGISTRY}/"}"
  else
    echo "$1"
  fi
}

# Pin an image ref to a digest: <repo>[:tag] + sha256:... -> <repo>@sha256:...
function pin_ref() {
  local ref="$1" digest="$2" repo
  repo="${ref%@*}"
  [[ "${repo##*/}" == *:* ]] && repo="${repo%:*}"
  echo "${repo}@${digest}"
}

# Extract a path from an image. Retried: large layers over a remote registry
# occasionally break off mid-download ("unexpected EOF"), which must not show
# up as a failed check.
# args: <image> <path-in-image> <dest-dir> [extra oc args...]
function extract_from_image() {
  local image="$1" path="$2" dest="$3" attempt auth=(); shift 3
  [ -z "$REGISTRY_AUTHFILE" ] || auth=(--registry-config "$REGISTRY_AUTHFILE")
  mkdir -p "$dest"
  for attempt in 1 2 3; do
    if oc image extract "$image" "${auth[@]}" \
        --path "${path}:${dest}/" --confirm "$@" >/dev/null 2>"${dest}.log"; then
      return 0
    fi
    [ "$attempt" -eq 3 ] || { echo "extract of ${path} failed (attempt ${attempt}), retrying" >&2; sleep 5; }
  done
  return 1
}

# ---------------------------------------------------------------------------
# Results: one JSON object per check, appended to RESULTS; summarized at exit.
# ---------------------------------------------------------------------------

RESULTS=""

# args: <stage> <id> <status> <description> [<expected>] [<actual>] [<note>]
function record() {
  local stage="$1" id="$2" status="$3" desc="$4" expected="${5:-}" actual="${6:-}" note="${7:-}"
  local color
  case "$status" in
    pass) color="$C_PASS" ;; fail) color="$C_FAIL" ;; warn) color="$C_WARN" ;; *) color="$C_SKIP" ;;
  esac
  printf '%s%-5s%s %-3s %s\n' "$color" "${status^^}" "$C_OFF" "$id" "$desc"
  if [ "$status" = "fail" ] || [ "$status" = "warn" ]; then
    [ -z "$expected" ] || printf '          expected: %s\n' "$expected"
    [ -z "$actual" ] || printf '          actual:   %s\n' "$actual"
  fi
  [ -z "$note" ] || printf '          note:     %s\n' "$note"
  jq -nc --arg stage "$stage" --arg id "$id" --arg status "$status" --arg description "$desc" \
    --arg expected "$expected" --arg actual "$actual" --arg note "$note" \
    '{stage: $stage, id: $id, status: $status, description: $description}
     + (if $expected != "" then {expected: $expected} else {} end)
     + (if $actual != "" then {actual: $actual} else {} end)
     + (if $note != "" then {note: $note} else {} end)' >>"$RESULTS"
}

# args: <stage> <id> <description> <expected> <actual>
function check_eq() {
  if [ "$4" = "$5" ]; then
    record "$1" "$2" pass "$3"
  else
    record "$1" "$2" fail "$3" "$4" "${5:-<empty>}"
  fi
}

# ---------------------------------------------------------------------------
# gen-versions
# ---------------------------------------------------------------------------

function gen_versions() {
  local ref="" release="" binary_url=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --functions-ref) ref="${2:?--functions-ref needs a value}"; shift 2 ;;
      --release) release="${2:?--release needs a value}"; shift 2 ;;
      --func-binary-url) binary_url="${2:?--func-binary-url needs a value}"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "gen-versions: unknown argument: $1" ;;
    esac
  done
  [ -n "$ref" ] || die "gen-versions: --functions-ref is required"
  require_tools curl yq

  local dockerfile
  dockerfile="$(curl -fsSL --max-time 60 "${FUNCTIONS_RAW_URL}/${ref}/${CLI_DOCKERFILE}")" \
    || die "cannot fetch ${CLI_DOCKERFILE} at ref '${ref}' from openshift/functions"

  # The ARG defaults pin the images; later bare "ARG NAME" lines only re-declare them.
  function arg_default() {
    local value
    value="$(sed -n "s/^ARG $1=//p" <<<"$dockerfile" | head -n 1)"
    [ -n "$value" ] || die "ARG $1 has no default in ${CLI_DOCKERFILE} at '${ref}'"
    echo "$value"
  }

  local utils kafka go node python quarkus
  utils="$(arg_default FUNC_UTILS_IMG)"
  kafka="$(arg_default DEFAULT_KAFKA_RUNTIME_IMAGE)"
  go="$(arg_default DEFAULT_GO_BUILDER_IMAGE)"
  node="$(arg_default DEFAULT_NODE_BUILDER_IMAGE)"
  python="$(arg_default DEFAULT_PYTHON_BUILDER_IMAGE)"
  quarkus="$(arg_default DEFAULT_QUARKUS_BUILDER_IMAGE)"

  RELEASE="${release:-$ref}" FUNCTIONS_REF="$ref" \
  BINARY_URL="${binary_url:-${FUNCTIONS_RELEASES_URL}/${ref}/func-linux-amd64.tar.gz}" \
  UTILS="$utils" KAFKA="$kafka" GO="$go" NODE="$node" PYTHON="$python" QUARKUS="$quarkus" \
  yq -n '
    .release = strenv(RELEASE) |
    .functions_ref = strenv(FUNCTIONS_REF) |
    .utils_image = strenv(UTILS) |
    .kafka_runtime_image = strenv(KAFKA) |
    .builder_images.go = strenv(GO) |
    .builder_images.node = strenv(NODE) |
    .builder_images.python = strenv(PYTHON) |
    .builder_images.quarkus = strenv(QUARKUS) |
    .func_binary_url = strenv(BINARY_URL) |
    .func_version = "" |
    . head_comment = "Generated by verify-release.sh gen-versions from openshift/functions " + strenv(FUNCTIONS_REF) + "/" + "'"${CLI_DOCKERFILE}"'" + ".\nfunc_version is optional: set it to also assert the func version string."
  '
}

# ---------------------------------------------------------------------------
# Inputs
# ---------------------------------------------------------------------------

MODE="dev"
EXP_UTILS="" EXP_KAFKA="" EXP_VERSION="" EXP_BINARY_URL=""
declare -A EXP_BUILDERS=()
# Resolved in staged mode; recorded in the report.
CLI_ARTIFACTS_IMAGE="" CLI_ARTIFACTS_PINNED="" FUNCTIONS_REF=""
BUNDLE_IMAGE="" BUNDLE_PINNED="" CSV_NAME="" OPERATOR_IMAGE="" BUNDLE_CSV_FILE=""

function load_expected() {
  local file="$1" lang
  [ -f "$file" ] || die "expected file not found: $file"
  EXP_UTILS="$(yq -r '.utils_image // ""' "$file")"
  EXP_KAFKA="$(yq -r '.kafka_runtime_image // ""' "$file")"
  EXP_VERSION="$(yq -r '.func_version // ""' "$file")"
  EXP_BINARY_URL="$(yq -r '.func_binary_url // ""' "$file")"
  for lang in $(yq -r '.builder_images // {} | keys | .[]' "$file"); do
    EXP_BUILDERS[$lang]="$(yq -r ".builder_images.${lang}" "$file")"
  done
  [ -n "$EXP_UTILS" ] || die "$file: utils_image is empty"
  [ -n "$EXP_KAFKA" ] || die "$file: kafka_runtime_image is empty"
}

# Staged mode: pin the CLI artifacts image to its current digest (so a stage
# release landing mid-run can't mix inputs) and read the openshift/functions
# commit it was built from. The vcs-ref label, the commit tag, the commit
# compiled into func, and the Dockerfile at that commit were verified to agree
# for every staged build so far; if that ever breaks, A1/A2 fail visibly.
function resolve_cli_artifacts() {
  local info
  info="$(skopeo --command-timeout 60s inspect --no-tags --authfile "$REGISTRY_AUTHFILE" \
    "docker://${CLI_ARTIFACTS_IMAGE}" 2>&1)" \
    || die "cannot inspect ${CLI_ARTIFACTS_IMAGE}: $(tail -n 1 <<<"$info" | sed 's/.*msg=//')"
  FUNCTIONS_REF="$(jq -r '.Labels."vcs-ref" // ""' <<<"$info")"
  CLI_ARTIFACTS_PINNED="$(pin_ref "$CLI_ARTIFACTS_IMAGE" "$(jq -r '.Digest' <<<"$info")")"
  [ -n "$FUNCTIONS_REF" ] || die "${CLI_ARTIFACTS_IMAGE} has no vcs-ref label; pass --expected"
  echo "CLI artifacts image: ${CLI_ARTIFACTS_PINNED}"
  echo "built from:          openshift/functions@${FUNCTIONS_REF}"
}

# Dev mode without --expected: verify the build the cluster runs. The func
# inside the running operator image says which openshift/functions commit it
# was built from; the expected values come from that commit's Dockerfile and
# the CLI under test from the Konflux CLI artifacts image built from it (the
# image a release takes the CLI tarballs from). Everything is pulled by digest
# or commit from the Konflux mirror, so nothing here means "latest".
function resolve_from_cluster() {
  local dir="${WORKDIR}/cluster" location short cli_repo info
  CLUSTER_OPERATOR_IMAGE="$(oc get deployment "$OPERATOR_DEPLOYMENT" -n "$OPERATOR_NS" \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="manager")].image}' 2>/dev/null)" || true
  [ -n "$CLUSTER_OPERATOR_IMAGE" ] \
    || die "no --expected and no operator on the cluster (deployment/${OPERATOR_DEPLOYMENT} in ${OPERATOR_NS}): install it or pass --expected"
  location="$(pull_location "$CLUSTER_OPERATOR_IMAGE")" \
    || die "no Konflux mirror for ${CLUSTER_OPERATOR_IMAGE%@*} in $(basename "$MIRROR_SET")"
  extract_from_image "$location" "$OPERATOR_FUNC_PATH" "${dir}/operator" --filter-by-os linux/amd64 \
    && [ -f "${dir}/operator/func" ] \
    || die "cannot extract ${OPERATOR_FUNC_PATH} from ${location}: $(tail -n 1 "${dir}/operator.log" 2>/dev/null)"
  chmod +x "${dir}/operator/func"
  short="$("${dir}/operator/func" version -o json 2>/dev/null | jq -r '.commit // ""')"
  [ -n "$short" ] || die "the operator's func does not report its commit (func version -o json)"
  cli_repo="$(SRC="${RELEASE_REGISTRY}/functions-func-cli-artifacts-rhel9" \
    yq -r '.spec.imageDigestMirrors[] | select(.source == strenv(SRC)) | .mirrors[0]' "$MIRROR_SET" 2>/dev/null)"
  [ -n "$cli_repo" ] || die "no Konflux mirror for functions-func-cli-artifacts-rhel9 in $(basename "$MIRROR_SET")"

  # Short commit -> full commit. Konflux tags every CLI artifacts build with
  # its full commit, so the tag list answers it without the GitHub API, whose
  # anonymous limit (60 requests/hour per IP) shared CI machines exhaust.
  FUNCTIONS_REF="$(skopeo --command-timeout 120s list-tags --no-creds "docker://${cli_repo}" 2>/dev/null \
    | jq -r --arg s "$short" '.Tags[] | select(test("^" + $s + "[0-9a-f]{" + ((40 - ($s | length)) | tostring) + "}$"))' | head -n 1)" || true
  if [ -z "$FUNCTIONS_REF" ]; then
    local gh_auth=()
    [ -z "$GITHUB_TOKEN_FILE" ] || gh_auth=(-K -)
    FUNCTIONS_REF="$(printf 'header = "Authorization: Bearer %s"\n' "$([ -z "$GITHUB_TOKEN_FILE" ] || echo "$(<"$GITHUB_TOKEN_FILE")")" \
      | curl -fsS --max-time 30 "${gh_auth[@]}" "https://api.github.com/repos/openshift/functions/commits/${short}" \
      | jq -r '.sha // ""')" || true
  fi
  [ -n "$FUNCTIONS_REF" ] || die "cannot resolve openshift/functions commit ${short}: no Konflux CLI artifacts tag, and the GitHub API did not answer"
  CLI_ARTIFACTS_IMAGE="${cli_repo}:${FUNCTIONS_REF}"
  info="$(skopeo --command-timeout 60s inspect --no-tags --no-creds "docker://${CLI_ARTIFACTS_IMAGE}" 2>&1)" \
    || die "no Konflux CLI artifacts build for ${FUNCTIONS_REF}: $(tail -n 1 <<<"$info" | sed 's/.*msg=//')"
  CLI_ARTIFACTS_PINNED="$(pin_ref "$CLI_ARTIFACTS_IMAGE" "$(jq -r '.Digest' <<<"$info")")"
  echo "operator image:      ${CLUSTER_OPERATOR_IMAGE}"
  echo "built from:          openshift/functions@${FUNCTIONS_REF} (the operator's func)"
  echo "CLI artifacts image: ${CLI_ARTIFACTS_PINNED}"
}

# ---------------------------------------------------------------------------
# Stage A: image reference consistency
# ---------------------------------------------------------------------------

# The func tarball, obtained once before the stages run: extracted from the
# CLI artifacts image when one was resolved (staged mode, or dev mode without
# --expected), otherwise downloaded from func_binary_url. Stage A reports
# on it (A4); later stages use the extracted binary when no --func-bin is given.
TARBALL_STATE=""   # "" (none) | ok | fetch-failed | bad-layout
TARBALL_SOURCE="" TARBALL_ERROR="" TARBALL_LISTING="" TARBALL_BIN=""

function fetch_tarball() {
  local dir="${WORKDIR}/tarball" tarball="${WORKDIR}/tarball/func-linux-amd64.tar.gz"
  mkdir -p "$dir"
  if [ -n "$CLI_ARTIFACTS_PINNED" ]; then
    TARBALL_SOURCE="${CLI_ARTIFACTS_PINNED}:${CLI_TARBALL_PATH}"
    echo "extracting ${CLI_TARBALL_PATH}"
    if ! extract_from_image "$CLI_ARTIFACTS_PINNED" "$CLI_TARBALL_PATH" "$dir" --filter-by-os linux/amd64 \
        || [ ! -f "$tarball" ]; then
      TARBALL_STATE=fetch-failed
      TARBALL_ERROR="extract failed: $(tail -n 1 "${dir}.log" 2>/dev/null)"
      return 0
    fi
  else
    [ -n "$EXP_BINARY_URL" ] || return 0
    TARBALL_SOURCE="$EXP_BINARY_URL"
    echo "downloading ${EXP_BINARY_URL}"
    if ! curl -fsSL --max-time 300 -o "$tarball" "$EXP_BINARY_URL"; then
      TARBALL_STATE=fetch-failed
      TARBALL_ERROR="download failed"
      return 0
    fi
  fi
  # functions-dev/action is configured with binarySubpath "func": the binary
  # must sit at the root of the archive. (List into a variable first: piping
  # tar into grep -q trips pipefail when grep exits early.)
  TARBALL_LISTING="$(tar -tzf "$tarball" 2>/dev/null || true)"
  if ! grep -qxE '(\./)?func' <<<"$TARBALL_LISTING"; then
    TARBALL_STATE="bad-layout"
    return 0
  fi
  tar -xzf "$tarball" -C "$dir"
  chmod +x "${dir}/func"
  TARBALL_BIN="${dir}/func"
  TARBALL_STATE=ok
}

# A2/A7: the expected utils and kafka refs are embedded, one digest each.
# args: <id> <label> <refs-file>
# args: <id> <label> <refs file> [<stage>]
function check_embedded_refs() {
  local id="$1" label="$2" refs_file="$3" stage="${4:-a}" repo expected count found
  for repo in "$UTILS_REPO" "$KAFKA_REPO"; do
    if [ "$repo" = "$UTILS_REPO" ]; then expected="$EXP_UTILS"; else expected="$EXP_KAFKA"; fi
    found="$(grep -F "/${repo}@" "$refs_file" | paste -sd' ' - || true)"
    if grep -qxF "$expected" "$refs_file"; then
      record "$stage" "$id" pass "[$label] embeds the expected ${repo} ref"
    else
      record "$stage" "$id" fail "[$label] embeds the expected ${repo} ref" "$expected" "${found:-none}"
    fi
    count="$(grep -cF "/${repo}@" "$refs_file" || true)"
    if [ "$count" -eq 1 ]; then
      record "$stage" "$id" pass "[$label] exactly one ${repo} digest embedded"
    else
      record "$stage" "$id" fail "[$label] exactly one ${repo} digest embedded" "1" "$count" "$found"
    fi
  done
}

# Scan a binary for release refs. args: <binary> <refs-file-out>
function scan_release_refs() {
  { strings "$1" | grep -oE "$RELEASE_REF_RE" || true; } | sort -u >"$2"
}

# A1-A3 and A5/A6 on one func binary.
# args: <path-to-func> <label>
function check_binary() {
  local bin="$1" label="$2"
  local strings_file="${WORKDIR}/${label}.strings" refs_file="${WORKDIR}/${label}.refs"

  # A1: what the binary reports about itself.
  local version_json
  if version_json="$("$bin" version -o json 2>&1)" && jq -e . >/dev/null 2>&1 <<<"$version_json"; then
    check_eq a A1 "[$label] func version: socatImage is the expected utils image" \
      "$EXP_UTILS" "$(jq -r '.socatImage // ""' <<<"$version_json")"
    check_eq a A1 "[$label] func version: tarImage is the expected utils image" \
      "$EXP_UTILS" "$(jq -r '.tarImage // ""' <<<"$version_json")"
    if [ -n "$EXP_VERSION" ]; then
      check_eq a A1 "[$label] func version: version string" \
        "$EXP_VERSION" "$(jq -r '.version // ""' <<<"$version_json")"
    else
      record a A1 skip "[$label] func version: version string" "" "" \
        "func_version not set in the expected file; binary reports $(jq -r '.version // "?"' <<<"$version_json") (commit $(jq -r '.commit // "?"' <<<"$version_json"))"
    fi
  else
    record a A1 fail "[$label] func version -o json works" "JSON output" "$(head -c 200 <<<"$version_json")" \
      "binary too old or not a func binary"
  fi

  # A2: release refs baked in at build time. The kafka image (and the Tekton
  # utils image) are not printed by any func command, so scan the binary.
  strings "$bin" >"$strings_file"
  { grep -oE "$RELEASE_REF_RE" "$strings_file" || true; } | sort -u >"$refs_file"
  check_embedded_refs A2 "$label" "$refs_file"

  # A3: S2I builder images, pulled by the GitHub runner during s2i builds.
  local lang
  if [ ${#EXP_BUILDERS[@]} -eq 0 ]; then
    record a A3 skip "[$label] S2I builder images" "" "" "no builder_images in the expected file"
  fi
  for lang in $(printf '%s\n' "${!EXP_BUILDERS[@]}" | sort); do
    if grep -qF "${EXP_BUILDERS[$lang]}" "$strings_file"; then
      record a A3 pass "[$label] S2I ${lang} builder image embedded"
    else
      record a A3 fail "[$label] S2I ${lang} builder image embedded" "${EXP_BUILDERS[$lang]}" "not found in binary"
    fi
  done

  if staged_like; then
    check_digests_on_stage "$label" "$refs_file"
  else
    check_digests_in_konflux "$label" "$refs_file"
  fi
}

# A5 (dev): every embedded release digest exists in the Konflux build
# registry, using the same source -> mirror mapping the dev clusters use. This
# catches a binary pointing at a digest that was never built or pushed. It
# cannot tell whether the build is part of a release (Konflux holds every
# build); A6 (staged mode) does that.
# args: <label> <refs-file>
# Does an image ref exist in its registry? Sets IMAGE_STATE to found, missing
# (the registry answered "manifest unknown") or error (anything else, after 3
# attempts: a registry hiccup must not read as a missing image), and
# IMAGE_ERROR to skopeo's last message.
# args: <ref> <skopeo auth args...>
IMAGE_STATE="" IMAGE_ERROR=""
function probe_image() {
  local ref="$1" attempt out; shift
  for attempt in 1 2 3; do
    if out="$(skopeo --command-timeout 60s inspect --raw "$@" "docker://${ref}" 2>&1 >/dev/null)"; then
      IMAGE_STATE=found IMAGE_ERROR=""
      return 0
    fi
    IMAGE_ERROR="$(tail -n 1 <<<"$out" | sed -E 's/"$//' | tail -c 160)"
    if grep -qiE 'manifest unknown|not found' <<<"$out"; then
      IMAGE_STATE=missing
      return 0
    fi
    [ "$attempt" -eq 3 ] || sleep 5
  done
  IMAGE_STATE=error
}

function check_digests_in_konflux() {
  local label="$1" refs_file="$2"
  if ! command -v skopeo >/dev/null 2>&1; then
    record a A5 skip "[$label] release digests exist in Konflux" "" "" "skopeo not installed"
    return 0
  fi
  if [ ! -f "$MIRROR_SET" ]; then
    record a A5 skip "[$label] release digests exist in Konflux" "" "" "mirror set not found: $MIRROR_SET"
    return 0
  fi

  local ref source digest mirror
  while read -r ref; do
    [ -n "$ref" ] || continue
    source="${ref%@*}" digest="${ref#*@}"
    mirror="$(SRC="$source" yq -r '.spec.imageDigestMirrors[] | select(.source == strenv(SRC)) | .mirrors[0]' "$MIRROR_SET")"
    if [ -z "$mirror" ]; then
      record a A5 warn "[$label] ${source##*/} digest exists in Konflux" "" "" "no mirror for ${source} in $(basename "$MIRROR_SET")"
    else
      probe_image "${mirror}@${digest}" --no-creds
      case "$IMAGE_STATE" in
        found) record a A5 pass "[$label] ${source##*/} digest exists in Konflux" ;;
        missing) record a A5 fail "[$label] ${source##*/} digest exists in Konflux" "${mirror}@${digest}" "not found" ;;
        *) record a A5 fail "[$label] ${source##*/} digest exists in Konflux" "${mirror}@${digest}" \
             "registry error: ${IMAGE_ERROR}" "could not be checked (3 attempts); not necessarily missing" ;;
      esac
    fi
  done < <(grep -F "${RELEASE_REGISTRY}/" "$refs_file" || true)
}

# A6 (staged): an image ref exists on the stage registry. A digest missing
# there points at a build that is not part of the staged release.
# args: <label> <ref>
function check_ref_on_stage() {
  local label="$1" ref="$2" stage_ref name
  stage_ref="$(to_stage "$ref")"
  name="${ref%@*}"; name="${name##*/}"
  probe_image "$stage_ref" --authfile "$REGISTRY_AUTHFILE"
  case "$IMAGE_STATE" in
    found) record a A6 pass "[$label] ${name} exists on stage" ;;
    missing) record a A6 fail "[$label] ${name} exists on stage" "$stage_ref" "not found" ;;
    *) record a A6 fail "[$label] ${name} exists on stage" "$stage_ref" "registry error: ${IMAGE_ERROR}" \
         "could not be checked (3 attempts); not necessarily missing" ;;
  esac
}

# args: <label> <refs-file>
function check_digests_on_stage() {
  local label="$1" refs_file="$2" ref
  while read -r ref; do
    [ -n "$ref" ] || continue
    check_ref_on_stage "$label" "$ref"
  done < <(grep -F "${RELEASE_REGISTRY}/" "$refs_file" || true)
}

# A4: report on the tarball, then A1-A3 and A5/A6 on the binary inside it.
function check_tarball() {
  case "$TARBALL_STATE" in
    "")
      record a A4 skip "func tarball" "" "" "no func_binary_url in the expected file" ;;
    fetch-failed)
      record a A4 fail "func tarball obtained" "$TARBALL_SOURCE" "$TARBALL_ERROR" ;;
    bad-layout)
      record a A4 pass "func tarball obtained (${TARBALL_SOURCE})"
      record a A4 fail "func tarball has func at the archive root" "func" \
        "$(head -n 5 <<<"$TARBALL_LISTING" | paste -sd' ' -)" ;;
    ok)
      record a A4 pass "func tarball obtained (${TARBALL_SOURCE})"
      record a A4 pass "func tarball has func at the archive root"
      check_binary "$TARBALL_BIN" tarball ;;
  esac
}

# A7 (staged), plus A6 for the bundle: follow bundle -> CSV -> operator image
# -> the func it carries, and check it embeds the same utils and kafka refs as
# the CLI. The bundle CSV's relatedImages do not list utils/kafka; those refs
# only exist inside the operator's func.
function check_bundle() {
  local dir="${WORKDIR}/bundle" info csv ref
  mkdir -p "$dir"
  if ! info="$(skopeo --command-timeout 60s inspect --no-tags --authfile "$REGISTRY_AUTHFILE" "docker://${BUNDLE_IMAGE}" 2>&1)"; then
    record a A7 fail "bundle image readable" "$BUNDLE_IMAGE" "$(tail -n 1 <<<"$info" | sed 's/.*msg=//')"
    return 0
  fi
  BUNDLE_PINNED="$(pin_ref "$BUNDLE_IMAGE" "$(jq -r '.Digest' <<<"$info")")"
  echo "bundle image:        ${BUNDLE_PINNED}"
  if ! extract_from_image "$BUNDLE_PINNED" /manifests/ "${dir}/manifests"; then
    record a A7 fail "bundle manifests extracted" "/manifests/" "$(tail -n 1 "${dir}/manifests.log")"
    return 0
  fi
  csv="$(find "${dir}/manifests" -name '*clusterserviceversion.yaml' | head -n 1)"
  if [ -z "$csv" ]; then
    record a A7 fail "bundle contains a CSV" "*clusterserviceversion.yaml" "none"
    return 0
  fi
  CSV_NAME="$(yq -r '.metadata.name' "$csv")"
  BUNDLE_CSV_FILE="$csv"
  echo "CSV:                 ${CSV_NAME}"

  # A6 for the whole bundle: every image it references is staged.
  while read -r ref; do
    [ -n "$ref" ] || continue
    check_ref_on_stage bundle "$ref"
  done < <(yq -r '[.spec.relatedImages[].image, .spec.install.spec.deployments[].spec.template.spec.containers[].image] | unique | .[]' "$csv")

  OPERATOR_IMAGE="$(yq -r '.spec.relatedImages[] | select(.image | test("/functions-rhel9-operator@")) | .image' "$csv" | head -n 1)"
  if [ -z "$OPERATOR_IMAGE" ]; then
    record a A7 fail "bundle references the operator image" "functions-rhel9-operator" "not in relatedImages"
    return 0
  fi
  echo "operator image:      ${OPERATOR_IMAGE}"
  if ! extract_from_image "$(to_stage "$OPERATOR_IMAGE")" "$OPERATOR_FUNC_PATH" "${dir}/operator" --filter-by-os linux/amd64 \
      || [ ! -f "${dir}/operator/func" ]; then
    record a A7 fail "operator image carries func" "$OPERATOR_FUNC_PATH" "$(tail -n 1 "${dir}/operator.log" 2>/dev/null)"
    return 0
  fi
  scan_release_refs "${dir}/operator/func" "${dir}/operator.refs"
  check_embedded_refs A7 operator "${dir}/operator.refs"
}

function stage_a_image_consistency_check() {
  header_text "Stage A: image reference consistency (${MODE} mode)"
  echo "expected: utils ${EXP_UTILS}"
  echo "          kafka ${EXP_KAFKA}"
  # A local binary is only checked when given explicitly (e.g. a source build);
  # for release verification the tarball is the artifact under test.
  [ -z "$LOCAL_FUNC_BIN" ] || check_binary "$LOCAL_FUNC_BIN" local
  check_tarball
  ! staged_like || check_bundle
}

# ---------------------------------------------------------------------------
# Stage D: the plugin flow with real GitHub Actions
#
# Drives the console plugin backend's REST API (the endpoints the UI calls):
# store the GitHub token, create a function (the backend creates the repo, the
# namespace-scoped kubeconfig secret and the workflow), then follow the real
# GitHub Actions runs: as shipped, with the productized func binary patched
# in, and after a source change.
# ---------------------------------------------------------------------------

GH_API="https://api.github.com"
PLUGIN_NS="openshift-operators"
PLUGIN_SVC="console-functions-plugin"
PLUGIN_PORT=9443
INTERNAL_REGISTRY="image-registry.openshift-image-registry.svc:5000"
GITHUB_TOKEN_FILE="" GITHUB_OWNER="" RUNTIME="node" TEST_NAMESPACE="" RUN_TIMEOUT=1200
PF_PID="" PF_PORT="" PF_RESTARTS=0 API_TOKEN="" API_CODE="" D_NAME="" D_CLEANUP_PENDING=false D_CRED_STORED=false D_RUN_LOGS=()
RUN_ID="" RUN_CONCLUSION="" RUN_URL="" RUN_STARTED="" RUN_LOG="" RUN_LOG_DIR="" D_RUN_NOTE=""

# GitHub API. The token is read from its file on each call and never printed.
# Response body in ${WORKDIR}/gh.resp; prints the HTTP status.
# args: <method> <path> [<json body>]
function gh_api() {
  local args=(-sS --max-time 60 -o "${WORKDIR}/gh.resp" -w '%{http_code}' -X "$1"
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')
  [ -z "${3:-}" ] || args+=(-H 'Content-Type: application/json' --data-binary "@$(request_body "$3")")
  curl_auth "$(<"$GITHUB_TOKEN_FILE")" "${args[@]}" "${GH_API}$2" || true
  rm -f "${WORKDIR}/request.json"
}

# Secrets never go on a command line, where other users can read them (ps):
# the bearer token reaches curl on stdin (-K -, written by the printf builtin)
# and request bodies through a file in the private work directory (mode 700).
# args: <token> <curl args...>
function curl_auth() {
  local token="$1"; shift
  printf 'header = "Authorization: Bearer %s"\n' "$token" | curl -K - "$@"
}

# Writes a request body to the work directory; prints its path.
function request_body() {
  printf '%s' "$1" >"${WORKDIR}/request.json"
  echo "${WORKDIR}/request.json"
}

# Plugin backend API through the port-forward, as the test ServiceAccount.
# Response body in ${WORKDIR}/api.resp; HTTP status in API_CODE.
# args: <method> <path> [<json body>]
function plugin_api() {
  # The port-forward can drop mid-run; restore it first. This must run in the
  # main shell (never call plugin_api inside $(...)): a restart started in a
  # subshell would be lost and leak the tunnel.
  if ! ensure_port_forward >&2; then
    printf '{"message":"plugin backend unreachable: port-forward lost and could not be restarted (see %s)"}' \
      "${WORKDIR}/port-forward.log" >"${WORKDIR}/api.resp"
    API_CODE=000
    return 0
  fi
  local args=(-sk --max-time 180 -o "${WORKDIR}/api.resp" -w '%{http_code}' -X "$1")
  [ -z "${3:-}" ] || args+=(-H 'Content-Type: application/json' --data-binary "@$(request_body "$3")")
  API_CODE="$(curl_auth "$API_TOKEN" "${args[@]}" "https://localhost:${PF_PORT}/api/v1$2")" || API_CODE=000
  # The tunnel can also die during a request (000: no HTTP answer). Retry once
  # after restoring it, but only reads and deletes: a POST or PUT may have
  # reached the plugin already and must not run twice.
  if [ "$API_CODE" = 000 ] && { [ "$1" = GET ] || [ "$1" = DELETE ]; } && ensure_port_forward >&2; then
    API_CODE="$(curl_auth "$API_TOKEN" "${args[@]}" "https://localhost:${PF_PORT}/api/v1$2")" || API_CODE=000
  fi
  rm -f "${WORKDIR}/request.json"
}

function api_error() { jq -r '.message // empty' "${WORKDIR}/api.resp" 2>/dev/null | head -c 200; }

function plugin_healthy() { curl -skf -m 5 -o /dev/null "https://localhost:${PF_PORT}/healthz"; }

# Port-forward to the plugin backend on a random local port; another port is
# tried if the first is taken or never answers.
function start_port_forward() {
  local attempt
  for attempt in 1 2 3; do
    PF_PORT="$(( 20000 + RANDOM % 20000 ))"
    oc port-forward -n "$PLUGIN_NS" "svc/${PLUGIN_SVC}" "${PF_PORT}:${PLUGIN_PORT}" >"${WORKDIR}/port-forward.log" 2>&1 &
    PF_PID=$!
    echo "Waiting for plugin backend port-forward (local port ${PF_PORT})"
    # Stop early if oc exits (e.g. the port is taken).
    for _ in $(seq 1 20); do
      kill -0 "$PF_PID" 2>/dev/null || break
      plugin_healthy && return 0
      sleep 1
    done
    kill "$PF_PID" 2>/dev/null || true
    PF_PID=""
    echo "port-forward attempt ${attempt} failed: $(tail -n 1 "${WORKDIR}/port-forward.log")" >&2
  done
  return 1
}

# A Stage D run lasts minutes; a plugin pod restart or a network blip ends the
# port-forward, and every later call would fail with HTTP 000 as if the plugin
# were broken. Restart it instead (noted in the output).
function ensure_port_forward() {
  if [ -n "$PF_PID" ] && kill -0 "$PF_PID" 2>/dev/null && plugin_healthy; then
    return 0
  fi
  echo "plugin backend port-forward lost ($(tail -n 1 "${WORKDIR}/port-forward.log" 2>/dev/null)): restarting"
  [ -z "$PF_PID" ] || kill "$PF_PID" 2>/dev/null || true
  PF_RESTARTS=$(( PF_RESTARTS + 1 ))
  start_port_forward
}

# The commit the branch points at now. args: <expected-not-equal-sha>
function branch_head() {
  local previous="${1:-}" sha
  for _ in $(seq 1 12); do
    if [ "$(gh_api GET "/repos/${GITHUB_OWNER}/${D_NAME}/commits/main")" = 200 ]; then
      sha="$(jq -r .sha "${WORKDIR}/gh.resp")"
      if [ -n "$sha" ] && [ "$sha" != "$previous" ]; then echo "$sha"; return 0; fi
    fi
    sleep 5
  done
  return 1
}

# Wait for the workflow run of a commit to complete. Sets RUN_ID,
# RUN_CONCLUSION, RUN_URL, RUN_STARTED. args: <sha>
function wait_for_run() {
  local sha="$1" deadline status="" last=""
  deadline=$(( $(date +%s) + RUN_TIMEOUT ))
  RUN_ID="" RUN_CONCLUSION="" RUN_URL="" RUN_STARTED=""
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if [ "$(gh_api GET "/repos/${GITHUB_OWNER}/${D_NAME}/actions/runs?head_sha=${sha}&per_page=1")" = 200 ]; then
      RUN_ID="$(jq -r '.workflow_runs[0].id // empty' "${WORKDIR}/gh.resp")"
      status="$(jq -r '.workflow_runs[0].status // empty' "${WORKDIR}/gh.resp")"
      RUN_URL="$(jq -r '.workflow_runs[0].html_url // empty' "${WORKDIR}/gh.resp")"
      RUN_STARTED="$(jq -r '.workflow_runs[0].run_started_at // empty' "${WORKDIR}/gh.resp")"
      if [ "${status:-queued}" != "$last" ]; then
        echo "  run ${RUN_ID:-(not created yet)} for ${sha:0:8}: ${status:-waiting}"
        last="${status:-queued}"
      fi
      if [ "$status" = completed ]; then
        RUN_CONCLUSION="$(jq -r '.workflow_runs[0].conclusion // empty' "${WORKDIR}/gh.resp")"
        return 0
      fi
    fi
    sleep 15
  done
  return 1
}

# Download the logs of all jobs of a run. args: <run-id> <out-file>
function fetch_run_log() {
  local id
  : >"$2"
  [ "$(gh_api GET "/repos/${GITHUB_OWNER}/${D_NAME}/actions/runs/$1/jobs")" = 200 ] || return 0
  for id in $(jq -r '.jobs[].id' "${WORKDIR}/gh.resp"); do
    curl_auth "$(<"$GITHUB_TOKEN_FILE")" -sSL \
      "${GH_API}/repos/${GITHUB_OWNER}/${D_NAME}/actions/jobs/${id}/logs" >>"$2" 2>/dev/null || true
  done
  D_RUN_LOGS+=("$2")
}

# One workflow run: wait, record, keep its log. args: <id> <label> <sha>
function check_run() {
  local id="$1" label="$2" sha="$3"
  header_text "Workflow run: ${label}"
  if ! wait_for_run "$sha"; then
    record d "$id" fail "[${label}] workflow run completed" "completed within ${RUN_TIMEOUT}s" "${RUN_ID:-no run}"
    return 1
  fi
  RUN_LOG="${RUN_LOG_DIR}/run-${RUN_ID}-${id}.log"
  fetch_run_log "$RUN_ID" "$RUN_LOG"
  if [ "$RUN_CONCLUSION" = success ]; then
    record d "$id" pass "[${label}] workflow run succeeded (${RUN_URL})"
  else
    record d "$id" fail "[${label}] workflow run succeeded" success "$RUN_CONCLUSION" \
      "${RUN_URL} (log: ${RUN_LOG})${D_RUN_NOTE:+; ${D_RUN_NOTE}}"
    # The repository is deleted at cleanup; show why the run failed now.
    echo "  --- errors from the run log ---"
    { grep -E '##\[error\]|Error:|error:' "$RUN_LOG" || tail -n 30 "$RUN_LOG"; } | sed -E 's/^[0-9TZ:.-]+ /  /' | head -n 40
    return 1
  fi
}

# Fetch repo files through the plugin API into ${WORKDIR}/files.json.
function get_files() {
  plugin_api GET "/func/${GITHUB_OWNER}/${D_NAME}/files"
  [ "$API_CODE" = 200 ] && cp "${WORKDIR}/api.resp" "${WORKDIR}/files.json"
}

# Commit files through the plugin API (what the editor's Save does).
# args: <message> <files-json-array>
function put_files() {
  local body
  body="$(jq -n --arg m "$1" --argjson f "$2" '{files: $f, message: $m, branch: "main"}')"
  plugin_api PUT "/func/${GITHUB_OWNER}/${D_NAME}/files" "$body"
}

# What a run deployed: a Knative Service (knative deployer: upstream func's
# default) or a plain Deployment + Service (raw deployer: the productized
# func's default, a midstream carry in openshift/functions). The plugin's
# func.yaml pins no deployer, so it depends on the func binary the workflow
# installs. Sets DEPLOYER.
DEPLOYER="" FUNC_URL="" FUNC_EXTERNAL=false SVC_PF_PID="" SVC_PF_PORT=""
function detect_deployer() {
  if oc get ksvc "$D_NAME" -n "$TEST_NAMESPACE" >/dev/null 2>&1; then
    DEPLOYER=knative
  elif oc get deployment "$D_NAME" -n "$TEST_NAMESPACE" >/dev/null 2>&1; then
    DEPLOYER=raw
  else
    DEPLOYER=""
  fi
}

function workload_ready() {
  case "$DEPLOYER" in
    knative) oc wait "ksvc/${D_NAME}" -n "$TEST_NAMESPACE" --for=condition=Ready --timeout=10s ;;
    raw) oc rollout status "deployment/${D_NAME}" -n "$TEST_NAMESPACE" --timeout=10s ;;
    *) return 1 ;;
  esac
}

function workload_json() {
  case "$DEPLOYER" in
    knative) oc get ksvc "$D_NAME" -n "$TEST_NAMESPACE" -o json ;;
    raw) oc get deployment "$D_NAME" -n "$TEST_NAMESPACE" -o json ;;
  esac
}

# Knative: the service URL. Raw: the Route if one exists, otherwise a
# port-forward to the Service (FUNC_EXTERNAL=false: no external URL).
function resolve_function_url() {
  local host port
  FUNC_EXTERNAL=true
  if [ "$DEPLOYER" = knative ]; then
    FUNC_URL="$(oc get ksvc "$D_NAME" -n "$TEST_NAMESPACE" -o jsonpath='{.status.url}')"
    return 0
  fi
  host="$(oc get route -n "$TEST_NAMESPACE" -l "function.knative.dev/name=${D_NAME}" \
    -o jsonpath='{.items[0].spec.host}' 2>/dev/null || true)"
  if [ -n "$host" ]; then
    FUNC_URL="https://${host}"
    return 0
  fi
  FUNC_EXTERNAL=false
  start_svc_port_forward
}

# Port-forward to the function's Service (raw deployer without a Route); any
# HTTP answer means it is up. Another port is tried if one fails.
function start_svc_port_forward() {
  local port attempt
  port="$(oc get service "$D_NAME" -n "$TEST_NAMESPACE" -o jsonpath='{.spec.ports[0].port}')"
  for attempt in 1 2 3; do
    [ -z "$SVC_PF_PID" ] || kill "$SVC_PF_PID" 2>/dev/null || true
    SVC_PF_PORT="$(( 20000 + RANDOM % 20000 ))"
    oc port-forward -n "$TEST_NAMESPACE" "svc/${D_NAME}" "${SVC_PF_PORT}:${port}" >"${WORKDIR}/svc-port-forward.log" 2>&1 &
    SVC_PF_PID=$!
    FUNC_URL="http://localhost:${SVC_PF_PORT}"
    retry 10 1 "function port-forward (local port ${SVC_PF_PORT})" curl -s -m 5 -o /dev/null "$FUNC_URL" && return 0
    echo "function port-forward attempt ${attempt} failed: $(tail -n 1 "${WORKDIR}/svc-port-forward.log")" >&2
  done
  return 1
}

# The function is deployed, ready, and its response contains a marker.
# Retried: a fresh deployment and its route take a moment, and a Knative
# service may scale from zero.
# args: <id> <label> <marker>
function check_response() {
  local id="$1" label="$2" marker="$3" body=""
  detect_deployer
  if [ -z "$DEPLOYER" ]; then
    record d "$id" fail "[${label}] function deployed" \
      "ksvc/${D_NAME} (knative) or deployment/${D_NAME} (raw)" "neither found in ${TEST_NAMESPACE}"
    return 1
  fi
  if ! retry 30 10 "${DEPLOYER} workload ${D_NAME} to be ready" workload_ready; then
    record d "$id" fail "[${label}] function ready (${DEPLOYER})" "ready" \
      "$(workload_json | jq -r '[.status.conditions[]? | select(.status != "True") | .message] | join("; ")' | head -c 200)"
    return 1
  fi
  resolve_function_url
  if [ "$FUNC_EXTERNAL" = false ]; then
    record d "$id" warn "[${label}] function has an external URL" "a Route" "none (reached through a port-forward)" \
      "the raw deployer creates a Route only with expose: route in func.yaml; the plugin's scaffold does not set it"
  fi
  for _ in $(seq 1 18); do
    if [ "$FUNC_EXTERNAL" = false ] && ! kill -0 "$SVC_PF_PID" 2>/dev/null; then
      echo "function port-forward lost: restarting" >&2
      start_svc_port_forward || true
    fi
    body="$(curl -sk -m 30 -X POST -H 'Content-Type: application/json' -d '{"message":"verify"}' "$FUNC_URL" 2>/dev/null || true)"
    [[ "$body" == *"$marker"* ]] && break
    sleep 10
  done
  if [[ "$body" == *"$marker"* ]]; then
    record d "$id" pass "[${label}] function (${DEPLOYER} deployer) answers with \"${marker}\" (${FUNC_URL})"
  else
    record d "$id" fail "[${label}] function (${DEPLOYER} deployer) answers with \"${marker}\"" "$marker" \
      "${body:-no response}" "$FUNC_URL"
    return 1
  fi
}

# Knative: the latest ready revision and its image digest. Raw: the
# Deployment's generation and its image (func deploys by digest).
function workload_revision() {
  case "$DEPLOYER" in
    knative) oc get ksvc "$D_NAME" -n "$TEST_NAMESPACE" -o jsonpath='{.status.latestReadyRevisionName}' 2>/dev/null ;;
    raw) oc get deployment "$D_NAME" -n "$TEST_NAMESPACE" -o jsonpath='generation {.metadata.generation}' 2>/dev/null ;;
  esac
}
function workload_image() {
  case "$DEPLOYER" in
    knative) oc get revision "$(workload_revision)" -n "$TEST_NAMESPACE" \
      -o jsonpath='{.status.containerStatuses[0].imageDigest}' 2>/dev/null ;;
    raw) oc get deployment "$D_NAME" -n "$TEST_NAMESPACE" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null ;;
  esac
}

# Images the in-cluster dialer pods pulled since a point in time. The pods
# have no labels and are deleted after use, so events are the only trace.
# args: <since (RFC 3339)>
function dialer_images() {
  oc get events -n "$TEST_NAMESPACE" -o json 2>/dev/null | jq -r --arg since "$1" '
    .items[]
    | select(.involvedObject.name | startswith("in-cluster-dialer-"))
    | select(.reason == "Pulling" or .reason == "Pulled")
    | select((.lastTimestamp // .eventTime // .firstTimestamp // "") >= $since)
    | .message | capture("image \"(?<i>[^\"]+)\"").i' | sort -u
}

# Files the source change edits, per runtime: the handler and the template's
# own tests (the workflow runs them before building, and they assert "OK").
function source_files() {
  case "$RUNTIME" in
    node) echo "index.js test/unit.js test/integration.js" ;;
    quarkus) echo "src/main/java/functions/Function.java src/test/java/functions/FunctionTest.java" ;;
  esac
}

# D9: env vars from the create request, in the deployed spec and at runtime.
function check_env_vars() {
  local plain="$1" secret="$2" env_json pod got exec_args=()
  env_json="$(workload_json | jq -c '.spec.template.spec.containers[0].env // []')"
  check_eq d D9 "plain env var in the ${DEPLOYER} spec" "$plain" \
    "$(jq -r '.[] | select(.name == "VERIFY_PLAIN") | .value // ""' <<<"$env_json")"
  check_eq d D9 "secret env var references the secret" "tp1-verify-secret/token" \
    "$(jq -r '.[] | select(.name == "VERIFY_SECRET") | .valueFrom.secretKeyRef | "\(.name)/\(.key)"' <<<"$env_json")"
  pod="$(oc get pods -n "$TEST_NAMESPACE" -l "function.knative.dev/name=${D_NAME}" \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [ "$DEPLOYER" != knative ] || exec_args=(-c user-container)
  if [ -n "$pod" ] && got="$(oc exec "$pod" -n "$TEST_NAMESPACE" "${exec_args[@]}" -- printenv VERIFY_PLAIN VERIFY_SECRET 2>/dev/null)"; then
    check_eq d D9 "env vars visible to the running function" "${plain} ${secret}" "$(paste -sd' ' - <<<"$got")"
  else
    record d D9 warn "env vars visible to the running function" "" "" \
      "could not exec into the function pod (${pod:-no running pod}); spec checked above"
  fi
}

function stage_d_plugin_flow_check() {
  header_text "Stage D: plugin flow with GitHub Actions (${RUNTIME})"
  local suffix secret_value plain_value code body sha1 sha2 rev1 rev2 img1 img2 marker changed workflow run1_started
  suffix="$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9' | head -c 6)"
  D_NAME="tp1-verify-${suffix}"
  TEST_NAMESPACE="${TEST_NAMESPACE:-$D_NAME}"
  secret_value="secret-${suffix}" plain_value="plain-${suffix}"

  # Setup: the backend must be reachable, the GitHub token valid.
  if ! oc get service "$PLUGIN_SVC" -n "$PLUGIN_NS" >/dev/null 2>&1; then
    record d D0 fail "plugin backend installed" "svc/${PLUGIN_SVC} in ${PLUGIN_NS}" "not found" \
      "install the operator first (hack/openshift/install-release.sh)"
    return 0
  fi
  if [ "$(gh_api GET /user)" != 200 ]; then
    record d D0 fail "GitHub token valid" "HTTP 200 from ${GH_API}/user" "$(jq -r '.message // empty' "${WORKDIR}/gh.resp" 2>/dev/null)"
    return 0
  fi
  GITHUB_OWNER="${GITHUB_OWNER:-$(jq -r .login "${WORKDIR}/gh.resp")}"
  echo "function: ${D_NAME}  namespace: ${TEST_NAMESPACE}  repo: ${GITHUB_OWNER}/${D_NAME}"

  # Test namespace, a secret for the env var reference, and a ServiceAccount
  # whose token calls the backend (it identifies callers by SelfSubjectReview,
  # so no user password is needed). Everything lives in the test namespace.
  D_CLEANUP_PENDING=true
  oc create namespace "$TEST_NAMESPACE" >/dev/null
  oc create secret generic tp1-verify-secret -n "$TEST_NAMESPACE" --from-literal=token="$secret_value" >/dev/null
  oc create serviceaccount tp1-verify-caller -n "$TEST_NAMESPACE" >/dev/null
  oc create rolebinding tp1-verify-caller-admin -n "$TEST_NAMESPACE" --clusterrole=admin \
    --serviceaccount="${TEST_NAMESPACE}:tp1-verify-caller" >/dev/null
  API_TOKEN="$(oc create token tp1-verify-caller -n "$TEST_NAMESPACE" --duration="$(( RUN_TIMEOUT * 4 + 3600 ))s")"
  if ! start_port_forward; then
    record d D0 fail "plugin backend reachable" "https://localhost:${PF_PORT}/healthz" "$(tail -n 1 "${WORKDIR}/port-forward.log")"
    return 0
  fi

  # D1: store the token and create the function, like the UI does.
  plugin_api POST /scm/github/credential "$(jq -n --rawfile p "$GITHUB_TOKEN_FILE" '{pat: ($p | rtrimstr("\n"))}')"
  code="$API_CODE"
  if [[ "$code" != 2* ]]; then
    record d D1 fail "GitHub token stored in the plugin" "HTTP 2xx" "HTTP ${code}: $(api_error)"
    return 0
  fi
  D_CRED_STORED=true
  record d D1 pass "GitHub token stored in the plugin"
  body="$(jq -n --arg n "$D_NAME" --arg rt "$RUNTIME" --arg ns "$TEST_NAMESPACE" --arg o "$GITHUB_OWNER" \
    --arg reg "${INTERNAL_REGISTRY}/${TEST_NAMESPACE}" --arg plain "$plain_value" '{
      name: $n, runtime: $rt, registry: $reg, namespace: $ns, branch: "main", owner: $o, repo: $n,
      envVars: [
        {name: "VERIFY_PLAIN", source: "value", value: $plain},
        {name: "VERIFY_SECRET", source: "secret", resourceName: "tp1-verify-secret", resourceKey: "token"}
      ]}')"
  plugin_api POST /func/create "$body"
  code="$API_CODE"
  if [ "$code" != 201 ]; then
    record d D1 fail "function created through the plugin" "HTTP 201" "HTTP ${code}: $(api_error)"
    return 0
  fi
  record d D1 pass "function created through the plugin (repo ${GITHUB_OWNER}/${D_NAME})"

  # D2: the generated workflow, read back through the plugin's files API.
  if ! get_files; then
    record d D2 fail "repository files readable through the plugin" "HTTP 200" "$(api_error)"
    return 0
  fi
  workflow="${WORKDIR}/func-deploy.yaml"
  jq -r '.[] | select(.path == ".github/workflows/func-deploy.yaml") | .content' "${WORKDIR}/files.json" >"$workflow"
  check_eq d D2 "workflow builds with s2i" s2i \
    "$(yq -r '[.jobs[].steps[] | select(.env.FUNC_BUILDER) | .env.FUNC_BUILDER][0] // ""' "$workflow")"
  local install_with source productized=false
  install_with="$(yq -o json '[.jobs[].steps[] | select((.uses // "") | test("^functions-dev/action@"))][0].with // {}' "$workflow")"
  source="$(jq -r '.binarySource // empty' <<<"$install_with")"
  # The binary the workflow installs decides the utils image the dialer uses
  # (D6) and the deployer; it must be the productized tarball.
  local expected
  expected="$(expected_binary_source)"
  if [ -n "$source" ] && [ -z "$expected" ]; then
    record d D2 warn "workflow installs the productized func" "" "binarySource: ${source}" \
      "no expected URL resolved (neither the operator's FUNC_BINARY_SOURCE nor --func-binary-url); the workflow's choice could not be verified"
    productized=true
  elif [ -n "$source" ] && [ "$source" = "$expected" ]; then
    record d D2 pass "workflow installs the productized func (${source})"
    productized=true
  elif [ -n "$source" ]; then
    record d D2 fail "workflow installs the productized func" "binarySource: ${expected}" \
      "binarySource: ${source}" "the workflow downloads a different func tarball than the release"
  else
    record d D2 fail "workflow installs the productized func" "binarySource: ${expected:-<productized tarball URL>}" \
      "the UPSTREAM func ($(jq -r 'to_entries | map("\(.key): \(.value)") | join(", ")' <<<"$install_with"))" \
      "the plugin generated no productized binary source (regression of SRVOCF-1246?)"
  fi
  # A tarball URL that is not published yet makes the first run fail; say so
  # there instead of leaving a bare "failure".
  D_RUN_NOTE=""
  if [ -n "$source" ]; then
    local code
    code="$(curl -sSIL -o /dev/null -w '%{http_code}' -m 30 "$source" 2>/dev/null || true)"
    if [ "$code" != 200 ]; then
      D_RUN_NOTE="the workflow's func tarball ${source} answers HTTP ${code:-000}"
      [[ "$source" != "${CGW_BASE_URL}/"* ]] || D_RUN_NOTE+=": not published on CGW yet (SRVOCF-1265)"
      echo "note: ${D_RUN_NOTE}" >&2
    fi
  fi

  # D3: run #1, triggered by the plugin's scaffold commit.
  sha1="$(branch_head)" || { record d D3 fail "scaffold commit found" "a commit on main" "none"; return 0; }
  check_run D3 "first deploy" "$sha1" || return 0
  run1_started="$RUN_STARTED"
  check_response D3 "first deploy" OK || return 0
  rev1="$(workload_revision)" img1="$(workload_image)"

  # D9: env vars.
  check_env_vars "$plain_value" "$secret_value"

  # D5: a source change, committed like the editor's Save, rebuilds and redeploys.
  marker="OK-${suffix}"
  if ! get_files; then
    record d D5 fail "repository files readable through the plugin" "HTTP 200" "HTTP ${API_CODE}: $(api_error)"
    return 0
  fi
  changed="$(jq -c --arg m "$marker" --arg paths "$(source_files)" '
    ($paths | split(" ")) as $p
    | [.[] | select(.path as $x | $p | index($x))
       | .content |= (gsub("\"OK\""; "\"" + $m + "\"") | gsub("'"'"'OK'"'"'"; "'"'"'" + $m + "'"'"'"))
       | {path, mode, type, content}]' "${WORKDIR}/files.json")"
  if [ "$(jq length <<<"$changed")" -ne "$(wc -w <<<"$(source_files)")" ] \
      || [ "$(jq --arg m "$marker" '[.[] | select(.content | contains($m))] | length' <<<"$changed")" -ne "$(jq length <<<"$changed")" ]; then
    record d D5 fail "source change prepared" "\"OK\" replaced in: $(source_files)" \
      "changed $(jq -r --arg m "$marker" '[.[] | select(.content | contains($m)) | .path] | join(" ")' <<<"$changed")" \
      "the ${RUNTIME} template layout changed"
    return 0
  fi
  put_files "verify-release: source change" "$changed"
  code="$API_CODE"
  if [[ "$code" != 2* ]]; then
    record d D5 fail "source change committed through the plugin" "HTTP 2xx" "HTTP ${code}: $(api_error)"
    return 0
  fi
  sha2="$(branch_head "$sha1")" || { record d D5 fail "source change commit found" "a new commit" "none"; return 0; }
  check_run D5 "source change" "$sha2" || return 0
  check_response D5 "source change" "$marker" || return 0
  rev2="$(workload_revision)" img2="$(workload_image)"
  if [ -n "$rev2" ] && [ "$rev2" != "$rev1" ]; then
    record d D5 pass "new ${DEPLOYER} revision (${rev1} -> ${rev2})"
  else
    record d D5 fail "new revision after the source change" "other than ${rev1}" "${rev2:-none}"
  fi
  if [ -n "$img2" ] && [ "$img2" != "$img1" ]; then
    record d D5 pass "new image"
  else
    record d D5 fail "new image after the source change" "other than ${img1}" "${img2:-none}"
  fi

  # D6: the dialer pods (the utils image baked into the func the workflow
  # runs) pulled exactly the release utils image. The message says why not.
  local images
  images="$(dialer_images "$run1_started" | paste -sd' ' -)"
  if [ "$images" = "$EXP_UTILS" ]; then
    record d D6 pass "in-cluster dialer used the release utils image"
  elif [ -z "$images" ]; then
    record d D6 fail "in-cluster dialer used the release utils image" "$EXP_UTILS" "no dialer pod events found" \
      "the push to the internal registry did not go through the in-cluster dialer"
  elif [ "$productized" = false ] && ! grep -qF "$RELEASE_REGISTRY/" <<<"$images"; then
    record d D6 fail "in-cluster dialer used the release utils image" "$EXP_UTILS" "the UPSTREAM utils image: ${images}" \
      "the workflow installs the upstream func (D2), whose dialer is not the release image (regression of SRVOCF-1246?)"
  else
    record d D6 fail "in-cluster dialer used the release utils image" "$EXP_UTILS" "$images" \
      "the func the workflow runs embeds a different utils image than the release"
  fi

  # D7: func deploy creates the Function CR (fails while SRVOCF-1145 is open).
  local log hits=0
  for log in "${D_RUN_LOGS[@]}"; do
    grep -q "failed to sync Function CR" "$log" && hits=$(( hits + 1 ))
  done
  if [ "$hits" -gt 0 ]; then
    record d D7 fail "func deploy syncs the Function CR" "no \"failed to sync Function CR\"" \
      "\"failed to sync Function CR\" in ${hits} of ${#D_RUN_LOGS[@]} run logs" \
      "the function is deployed but the operator gets no Function CR for it: SRVOCF-1145"
  else
    record d D7 pass "func deploy syncs the Function CR (${#D_RUN_LOGS[@]} run logs)"
  fi
}

# D8: remove everything Stage D created, checking each step: an incomplete
# cleanup can hide RBAC problems. In "quiet" mode (aborted run) nothing is
# recorded. args: record|quiet
function stage_d_cleanup() {
  local mode="$1" code
  function c8() { [ "$mode" = quiet ] || record d D8 "$@"; }
  header_text "Stage D cleanup"
  if [ "$D_CRED_STORED" = true ]; then
    plugin_api DELETE /scm/github/credential
    code="$API_CODE"
    if [[ "$code" == 2* ]] || [ "$code" = 404 ]; then c8 pass "stored GitHub token removed"
    else c8 fail "stored GitHub token removed" "HTTP 2xx" "HTTP ${code}: $(api_error)"; fi
  fi
  if [ -n "$GITHUB_OWNER" ] && [ -n "$D_NAME" ]; then
    code="$(gh_api DELETE "/repos/${GITHUB_OWNER}/${D_NAME}")"
    if [ "$code" = 204 ] || [ "$code" = 404 ]; then c8 pass "GitHub repository ${GITHUB_OWNER}/${D_NAME} deleted"
    else c8 fail "GitHub repository deleted" "HTTP 204" "HTTP ${code}: $(jq -r '.message // empty' "${WORKDIR}/gh.resp" 2>/dev/null)"; fi
  fi
  if [ -n "$TEST_NAMESPACE" ] && oc get namespace "$TEST_NAMESPACE" >/dev/null 2>&1; then
    if oc delete namespace "$TEST_NAMESPACE" --timeout=5m >/dev/null 2>&1; then
      c8 pass "namespace ${TEST_NAMESPACE} deleted (function, func-scm RBAC, secrets)"
    else
      c8 fail "namespace ${TEST_NAMESPACE} deleted" "deleted within 5m" \
        "$(oc get namespace "$TEST_NAMESPACE" -o jsonpath='{.status.phase}' 2>&1)"
    fi
  fi
  D_CLEANUP_PENDING=false
}

# ---------------------------------------------------------------------------
# Stage B: the installed operator (cluster checks). Runs before stages c and d,
# which skip when B1 or B2 fail: a mismatched cluster makes their results
# meaningless.
# ---------------------------------------------------------------------------

OPERATOR_NS="openshift-operators"
OPERATOR_DEPLOYMENT="func-operator-controller-manager"
CLUSTER_SOURCE="" CLUSTER_CSV="" CLUSTER_OPERATOR_IMAGE="" CLUSTER_OK=""

# Staged and released modes share the reference: the staged artifacts.
function staged_like() { [ "$MODE" = staged ] || [ "$MODE" = released ]; }

# Where the cluster pulls the release images from, judged by the mirrors for
# the utils repo in its ImageDigestMirrorSets: konflux (dev install), stage
# (staged install), prod (no mirror), or mixed.
function cluster_image_source() {
  local mirrors konflux=false stage=false
  mirrors="$(oc get imagedigestmirrorset -o json | jq -r --arg src "${RELEASE_REGISTRY}/${UTILS_REPO}" '
    .items[].spec.imageDigestMirrors[]? | select(.source == $src) | .mirrors[]')" || return 1
  grep -q '^quay\.io/redhat-user-workloads/' <<<"$mirrors" && konflux=true
  grep -q "^${STAGE_REGISTRY//./\\.}/" <<<"$mirrors" && stage=true
  case "${konflux}${stage}" in
    truetrue) echo mixed ;; truefalse) echo konflux ;; falsetrue) echo stage ;; *) echo prod ;;
  esac
}

# A release image ref -> where this mode pulls it from: the Konflux mirror
# (dev, per .tekton/images-mirror-set.yaml) or the stage registry (staged).
function pull_location() {
  local ref="$1" mirror
  if staged_like; then
    to_stage "$ref"
    return 0
  fi
  mirror="$(SRC="${ref%@*}" yq -r '.spec.imageDigestMirrors[] | select(.source == strenv(SRC)) | .mirrors[0]' "$MIRROR_SET" 2>/dev/null)"
  [ -n "$mirror" ] || return 1
  echo "${mirror}@${ref#*@}"
}

function stage_b_installed_operator_check() {
  header_text "Stage B: installed operator (${MODE} mode)"
  local want phase
  CLUSTER_OK=false
  case "$MODE" in dev) want=konflux ;; staged) want=stage ;; released) want=prod ;; esac

  # B1: the cluster's install matches the mode.
  if ! CLUSTER_SOURCE="$(cluster_image_source)"; then
    record b B1 fail "cluster image source readable" "" "oc get imagedigestmirrorset failed"
    return 0
  fi
  if [ "$CLUSTER_SOURCE" != "$want" ]; then
    local hint="install the operator with install-release.sh --mode ${MODE}"
    [ "$CLUSTER_SOURCE" != mixed ] || hint="the cluster mirrors the release repos to both Konflux and stage: remove one ImageDigestMirrorSet"
    [ "$MODE" != staged ] || [ "$CLUSTER_SOURCE" = mixed ] \
      || hint="install the operator with install-release.sh --mode staged, on a cluster without the ${CLUSTER_SOURCE} install (the two would mix sources)"
    [ "$MODE" != released ] || [ "$CLUSTER_SOURCE" = mixed ] \
      || hint="install the operator with install-release.sh --mode released, on a cluster without the ${CLUSTER_SOURCE} mirror set (it redirects registry.redhat.io)"
    record b B1 fail "cluster pulls the release images from ${want} (${MODE} mode)" "$want" "$CLUSTER_SOURCE" "$hint"
    return 0
  fi
  record b B1 pass "cluster pulls the release images from ${want} (${MODE} mode)"

  # B2: the operator is installed and running.
  CLUSTER_CSV="$(oc get csv -n "$OPERATOR_NS" -o json 2>/dev/null | jq -r '
    .items[] | select(.metadata.name | startswith("serverless-functions.")) | .metadata.name' | head -n 1)"
  phase="$([ -z "$CLUSTER_CSV" ] || oc get csv "$CLUSTER_CSV" -n "$OPERATOR_NS" -o jsonpath='{.status.phase}' 2>/dev/null)"
  if [ "$phase" != Succeeded ]; then
    record b B2 fail "functions operator installed in ${OPERATOR_NS}" "CSV serverless-functions.* Succeeded" \
      "${CLUSTER_CSV:-no CSV}${phase:+ ${phase}}" "install it with install-release.sh"
    return 0
  fi
  record b B2 pass "functions operator installed in ${OPERATOR_NS} (${CLUSTER_CSV})"
  CLUSTER_OK=true
  CLUSTER_BINARY_SOURCE="$(oc get deployment "$OPERATOR_DEPLOYMENT" -n "$OPERATOR_NS" \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="manager")].env[?(@.name=="FUNC_BINARY_SOURCE")].value}' 2>/dev/null || true)"
  if staged_like && [ -z "$EXP_BINARY_URL" ]; then
    local version
    version="$(oc get csv "$CLUSTER_CSV" -n "$OPERATOR_NS" -o jsonpath='{.spec.version}' 2>/dev/null)"
    [ -z "$version" ] || EXP_BINARY_URL="${CGW_BASE_URL}/${version}/func-linux-amd64.tar.gz"
  fi
  echo "func tarball URL:     $(expected_binary_source) (expected in the workflow, D2)"

  check_running_operator_func
  CLUSTER_CSV_FILE="${WORKDIR}/cluster/csv.json"
  if ! oc get csv "$CLUSTER_CSV" -n "$OPERATOR_NS" -o json >"$CLUSTER_CSV_FILE" 2>/dev/null; then
    record b B4 fail "installed CSV readable" "csv/${CLUSTER_CSV}" "oc get csv failed"
    return 0
  fi
  CLUSTER_RELATED="$(jq -r '.spec.relatedImages[]?.image' "$CLUSTER_CSV_FILE" | sort -u)"
  USED_IMAGES_FILE="${WORKDIR}/cluster/used-images.txt"
  : >"$USED_IMAGES_FILE"
  check_workloads_listed
  check_func_images_listed
  check_related_unused
  check_func_binary_source_consistency
  check_published_tarball
  check_csv_matches_bundle
}

# B3: the func inside the running operator embeds the expected images (the
# operator and the CLI agree). Read from the image the cluster runs, pulled
# from where this mode's mirror points.
function check_running_operator_func() {
  local dir="${WORKDIR}/cluster" location
  CLUSTER_OPERATOR_IMAGE="$(oc get deployment "$OPERATOR_DEPLOYMENT" -n "$OPERATOR_NS" \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="manager")].image}' 2>/dev/null)"
  if [ -z "$CLUSTER_OPERATOR_IMAGE" ]; then
    record b B3 fail "operator deployment readable" "deployment/${OPERATOR_DEPLOYMENT} container manager" "not found"
    return 0
  fi
  echo "operator image:      ${CLUSTER_OPERATOR_IMAGE}"
  if ! location="$(pull_location "$CLUSTER_OPERATOR_IMAGE")"; then
    record b B3 fail "operator image pullable" "a mirror for ${CLUSTER_OPERATOR_IMAGE%@*}" "none in $(basename "$MIRROR_SET")"
    return 0
  fi
  # Already extracted when the inputs were resolved from the cluster.
  if [ ! -f "${dir}/operator/func" ] && { ! extract_from_image "$location" "$OPERATOR_FUNC_PATH" "${dir}/operator" \
      --filter-by-os linux/amd64 || [ ! -f "${dir}/operator/func" ]; }; then
    record b B3 fail "running operator image carries func" "${location}:${OPERATOR_FUNC_PATH}" \
      "$(tail -n 1 "${dir}/operator.log" 2>/dev/null)"
    return 0
  fi
  scan_release_refs "${dir}/operator/func" "${dir}/operator.refs"
  check_embedded_refs B3 "running operator" "${dir}/operator.refs" b
}

# ---------------------------------------------------------------------------
# relatedImages: the CSV's list of every image the product uses. Disconnected
# installs mirror exactly that list (oc-mirror), so an image used but not listed
# is missing there (and a listed digest that differs from the one in use breaks
# the install the same way). The list is incomplete for TP1: SRVOCF-1268.
# ---------------------------------------------------------------------------

CLUSTER_CSV_FILE="" CLUSTER_RELATED="" USED_IMAGES_FILE="" CLUSTER_BINARY_SOURCE="" URL_OVERRIDE=""
RELATED_TICKET="SRVOCF-1268"

# Image refs a CSV declares: deployment containers, and env values that are
# image refs (the operator deploys the console plugin from CONSOLE_PLUGIN_IMAGE).
# args: <csv file (yaml or json)>
function csv_images() {
  yq -r '[.spec.install.spec.deployments[].spec.template.spec.containers[] |
      (.image, (.env[]? | select((.value // "") | test("@sha256:[0-9a-f]{64}$")) | .value))] | unique | .[]' "$1"
}

# args: <id> <stage> <label> <image> <where it is used>
function check_listed() {
  local id="$1" stage="$2" label="$3" image="$4" where="$5" name listed
  name="${image##*/}"; name="${name%@*}"
  if grep -qxF "$image" <<<"$CLUSTER_RELATED"; then
    record "$stage" "$id" pass "[${label}] ${name} listed in the CSV relatedImages"
  elif [[ "$image" != *@sha256:* ]]; then
    record "$stage" "$id" fail "[${label}] ${name} listed in the CSV relatedImages" "$image (by digest)" \
      "not listed; referenced without a digest" "used by ${where}; needs a digest pin to be listed: ${RELATED_TICKET}"
  elif listed="$(grep -F "${image%@*}@" <<<"$CLUSTER_RELATED" | head -n 1)"; [ -n "$listed" ]; then
    record "$stage" "$id" fail "[${label}] ${name} listed at the same digest" "$image" \
      "relatedImages lists ${listed}" \
      "the digest in use differs from the listed one; a disconnected install would mirror the listed digest"
  else
    record "$stage" "$id" fail "[${label}] ${name} listed in the CSV relatedImages" "$image" "not listed" \
      "used by ${where}; a disconnected install would not mirror it: ${RELATED_TICKET}"
  fi
}

# The func tarball URL the generated workflows are expected to use: what the
# operator deployment declares (post-SRVOCF-1264 builds; an install-time
# --func-binary-source override shows up here), else --func-binary-url, else
# the expected file's / the derived release URL.
function expected_binary_source() {
  if [ -n "$CLUSTER_BINARY_SOURCE" ]; then echo "$CLUSTER_BINARY_SOURCE"
  elif [ -n "${EXP_BINARY_URL:-}" ]; then echo "$EXP_BINARY_URL"
  else echo "$URL_OVERRIDE"; fi
}

# B4: the product's workloads run images the installed CSV lists: the CSV's
# deployments (created by OLM) and the console plugin (created by the operator
# from CONSOLE_PLUGIN_IMAGE, so not guaranteed by OLM).
function check_workloads_listed() {
  local deploy image want
  for deploy in $(jq -r '.spec.install.spec.deployments[].name' "$CLUSTER_CSV_FILE") "$PLUGIN_SVC"; do
    while read -r image; do
      [ -n "$image" ] || continue
      printf '%s\n' "$image" >>"$USED_IMAGES_FILE"
      check_listed B4 b "$deploy" "$image" "deployment/${deploy}"
    done < <(oc get deployment "$deploy" -n "$OPERATOR_NS" -o json 2>/dev/null \
      | jq -r '((.spec.template.spec.initContainers // []) + .spec.template.spec.containers)[].image' | sort -u)
  done
  want="$(jq -r '[.spec.install.spec.deployments[].spec.template.spec.containers[].env[]? |
    select(.name == "CONSOLE_PLUGIN_IMAGE") | .value][0] // empty' "$CLUSTER_CSV_FILE")"
  image="$(oc get deployment "$PLUGIN_SVC" -n "$OPERATOR_NS" \
    -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
  if [ -z "$want" ]; then
    record b B4 fail "console plugin image declared in the CSV" "CONSOLE_PLUGIN_IMAGE on the operator" "not set"
  elif [ "$image" = "$want" ]; then
    [ -z "$image" ] || printf '%s\n' "$image" >>"$USED_IMAGES_FILE"
    record b B4 pass "console plugin runs the CSV's CONSOLE_PLUGIN_IMAGE"
  else
    record b B4 fail "console plugin runs the CSV's CONSOLE_PLUGIN_IMAGE" "$want" "${image:-no deployment/${PLUGIN_SVC}}" \
      "the operator deploys another plugin image than the CSV declares"
  fi
}

# B5: the images the running operator's func references (utils, kafka
# adapter, Tekton task images pinned by digest, S2I builders) are listed. The
# cluster pulls them at build and deploy time.
function check_func_images_listed() {
  local refs="${WORKDIR}/cluster/operator.refs" image lang
  if [ ! -s "$refs" ]; then
    record b B5 skip "images referenced by the operator's func listed in relatedImages" "" "" "the operator's func could not be read (B3)"
    return 0
  fi
  while read -r image; do
    [ -n "$image" ] || continue
    printf '%s\n' "$image" >>"$USED_IMAGES_FILE"
    check_listed B5 b "operator func" "$image" "func (builds, deploys)"
  done <"$refs"
  for lang in $(printf '%s\n' "${!EXP_BUILDERS[@]}" | sort); do
    printf '%s\n' "${EXP_BUILDERS[$lang]}" >>"$USED_IMAGES_FILE"
    check_listed B5 b "operator func" "${EXP_BUILDERS[$lang]}" "func (S2I ${lang} builds)"
  done
}

# B7: every relatedImages entry is used by the product. Over-listing only
# wastes a mirror entry on a disconnected install, so a leftover warns: a
# stale entry, or an image whose usage these checks do not exercise (e.g. a
# runtime image only pulled for a feature the run does not use). Compared
# against the static usage - B4 workloads + B5 func references - by repo,
# so a digest difference between list and build does not count as stale.
function check_related_unused() {
  local refs="${WORKDIR}/cluster/operator.refs" used extra count
  if [ ! -s "$refs" ]; then
    record b B7 skip "every relatedImages entry is used by the product" "" "" "the operator's func could not be read (B3)"
    return 0
  fi
  used="$(sed -E 's/@sha256:[0-9a-f]{64}$//' "$USED_IMAGES_FILE" | sort -u)"
  extra="$(comm -23 <(printf '%s\n' "$CLUSTER_RELATED" | sed -E 's/@sha256:[0-9a-f]{64}$//' | sort -u) \
             <(printf '%s\n' "$used"))"
  count=$(grep -c . <<<"$CLUSTER_RELATED" || true)
  if [ -z "$extra" ]; then
    record b B7 pass "every relatedImages entry is used by the product (${count} entries)"
  else
    record b B7 warn "every relatedImages entry is used by the product" "" \
      "$(paste -sd' ' - <<<"$extra")" \
      "declared in relatedImages but not used by the operator workloads or referenced by the running func: stale entry, or usage not exercised by these checks"
  fi
}

# B8: the operator deployment's FUNC_BINARY_SOURCE matches the CSV's. A
# mismatch warns: an install-release.sh --func-binary-source override (the
# pre-release escape hatch) is intentional, an accidental mutation is not -
# either way the report must not mistake it for the released value.
function check_func_binary_source_consistency() {
  local csv_url
  csv_url="$(jq -r '[.spec.install.spec.deployments[].spec.template.spec.containers[].env[]
      | select(.name == "FUNC_BINARY_SOURCE") | .value][0] // empty' "$CLUSTER_CSV_FILE")"
  if [ -z "$csv_url" ] && [ -z "$CLUSTER_BINARY_SOURCE" ]; then
    record b B8 skip "operator's FUNC_BINARY_SOURCE matches the CSV's" "" "" \
      "neither declares one (pre-SRVOCF-1264 build)"
    return 0
  fi
  if [ "$csv_url" = "$CLUSTER_BINARY_SOURCE" ]; then
    record b B8 pass "operator's FUNC_BINARY_SOURCE matches the CSV's"
  else
    record b B8 warn "operator's FUNC_BINARY_SOURCE matches the CSV's" "${csv_url:-<none>}" \
      "${CLUSTER_BINARY_SOURCE:-<none>}" \
      "the deployment value is what the generated workflows use; it differs from the release's (install-release.sh --func-binary-source?)"
  fi
}

# B9 (--check-published): the published func tarball is downloadable and is
# the same artifact as the staged one. Post-release check: the CGW pipeline
# (SRVOCF-1265) publishes the CLI-artifacts image's tarball at release time.
function check_published_tarball() {
  local url published staged_sum published_sum
  if [ "$CHECK_PUBLISHED" != true ]; then
    record b B9 skip "published tarball matches the release's" "" "" "not requested (--check-published)"
    return 0
  fi
  url="$(expected_binary_source)"
  [ -n "$url" ] || { record b B9 fail "published tarball matches the release's" "a func tarball URL" "none resolved"; return 0; }
  if [ "$TARBALL_STATE" != ok ]; then
    record b B9 skip "published tarball matches the release's" "" "" "the release tarball was not extracted (stage A)"
    return 0
  fi
  published="${WORKDIR}/published-tarball/func-linux-amd64.tar.gz"
  mkdir -p "$(dirname "$published")"
  if ! curl -fsSL --max-time 300 -o "$published" "$url"; then
    record b B9 fail "published tarball downloadable" "$url" "download failed" \
      "the release should have published it: SRVOCF-1265"
    return 0
  fi
  record b B9 pass "published tarball downloadable (${url})"
  staged_sum="$(sha256sum "${WORKDIR}/tarball/func-linux-amd64.tar.gz" | cut -d' ' -f1)"
  published_sum="$(sha256sum "$published" | cut -d' ' -f1)"
  if [ "$staged_sum" = "$published_sum" ]; then
    record b B9 pass "published tarball is the release's (sha256 ${staged_sum:0:16}...)"
  else
    record b B9 fail "published tarball is the release's" "sha256:${staged_sum}" "sha256:${published_sum}" \
      "the published artifact differs from the staged one: SRVOCF-1265"
  fi
}

# B6 (staged): the installed CSV is the staged bundle's: same name, same
# images. A cluster installed from an older staged bundle fails here even when
# the func references did not change between the builds.
function check_csv_matches_bundle() {
  if ! staged_like; then
    record b B6 skip "installed CSV is the staged bundle's" "" "" "dev mode: the CSV comes from the installed catalog"
    return 0
  fi
  if [ -z "$BUNDLE_CSV_FILE" ]; then
    load_bundle_csv || return 0
  fi
  local want got
  if [ "$CLUSTER_CSV" != "$CSV_NAME" ]; then
    record b B6 fail "installed CSV is the staged bundle's" "$CSV_NAME" "$CLUSTER_CSV"
    return 0
  fi
  want="$( { csv_images "$BUNDLE_CSV_FILE"; yq -r '.spec.relatedImages[]?.image' "$BUNDLE_CSV_FILE"; } | sort -u)"
  got="$( { csv_images "$CLUSTER_CSV_FILE"; printf '%s\n' "$CLUSTER_RELATED"; } | sort -u)"
  if [ "$want" = "$got" ]; then
    record b B6 pass "installed CSV is the staged bundle's (${CSV_NAME}, same images)"
  else
    record b B6 fail "installed CSV is the staged bundle's (same images)" \
      "$(comm -23 <(echo "$want") <(echo "$got") | paste -sd' ' -)" \
      "$(comm -13 <(echo "$want") <(echo "$got") | paste -sd' ' -)" "expected: only in the staged bundle; actual: only on the cluster"
  fi
}

# The staged bundle's CSV, for B6 when stage a did not run.
function load_bundle_csv() {
  local dir="${WORKDIR}/bundle" info
  if ! info="$(skopeo --command-timeout 60s inspect --no-tags --authfile "$REGISTRY_AUTHFILE" "docker://${BUNDLE_IMAGE}" 2>&1)"; then
    record b B6 fail "staged bundle readable" "$BUNDLE_IMAGE" "$(tail -n 1 <<<"$info" | sed 's/.*msg=//')"
    return 1
  fi
  BUNDLE_PINNED="$(pin_ref "$BUNDLE_IMAGE" "$(jq -r '.Digest' <<<"$info")")"
  if ! extract_from_image "$BUNDLE_PINNED" /manifests/ "${dir}/manifests"; then
    record b B6 fail "staged bundle manifests extracted" "/manifests/" "$(tail -n 1 "${dir}/manifests.log")"
    return 1
  fi
  BUNDLE_CSV_FILE="$(find "${dir}/manifests" -name '*clusterserviceversion.yaml' | head -n 1)"
  [ -n "$BUNDLE_CSV_FILE" ] || { record b B6 fail "staged bundle contains a CSV" "*clusterserviceversion.yaml" "none"; return 1; }
  CSV_NAME="$(yq -r '.metadata.name' "$BUNDLE_CSV_FILE")"
}

# ---------------------------------------------------------------------------
# Stage C: the operator e2e suite against the release candidate
#
# Runs test/e2e (the suite run-e2e-tests.sh runs) against the operator the
# cluster has installed from the catalog, with the candidate func as the
# client. With FUNC_REMOTE=true every build runs on-cluster in Tekton, which
# exercises the half of the utils image Stage D never touches (source upload
# with tar, the scaffold/s2i/deploy steps); C2 checks those pods ran the
# release utils image.
# ---------------------------------------------------------------------------

E2E_DEPLOYER="raw"
E2E_SKIP_DEFAULT="SSH|Middleware Update|registry auth secret|monorepo"
E2E_SKIP="$E2E_SKIP_DEFAULT"
E2E_REGISTRY="" E2E_TIMEOUT="90m" POD_WATCH_PID=""

# Record every image the suite's pods use, while the suite runs: the test
# namespaces (test-<8 chars>) and their pods are deleted after each spec, and
# the tar upload pod lives only seconds, so a watch is the only way to see them.
# Output lines: <namespace> <pod> <image> <workload>, where workload is knative
# or raw for function pods and - for everything else. args: <output file>
function start_pod_watch() {
  local out="$1"
  (
    while true; do
      oc get pods -A --watch -o json --request-timeout=0 2>/dev/null | jq -r --unbuffered '
        select(.metadata.namespace | test("^test-[a-z0-9]{8}$"))
        | .metadata.namespace as $ns | .metadata.name as $pod
        | (.metadata.labels // {}) as $l
        | (if $l["serving.knative.dev/service"] then "knative"
           elif $l["function.knative.dev/name"] then "raw" else "-" end) as $w
        | ((.spec.initContainers // []) + .spec.containers)[] | "\($ns) \($pod) \(.image) \($w)"' >>"$out" || true
      sleep 2
    done
  ) &
  POD_WATCH_PID=$!
}

function stop_pod_watch() {
  [ -n "$POD_WATCH_PID" ] || return 0
  pkill -P "$POD_WATCH_PID" 2>/dev/null || true
  kill "$POD_WATCH_PID" 2>/dev/null || true
  wait "$POD_WATCH_PID" 2>/dev/null || true
  POD_WATCH_PID=""
}

# C0: the suite's dependencies (Gitea, OpenShift Pipelines) are present;
# missing ones are installed with prepare-ocp-cluster.sh. The installed
# operator itself is checked in stage B. Returns 1 if the suite cannot run.
function stage_c_preconditions() {
  local gitea=true pipelines=true phase
  [ -n "$FUNC_BIN" ] || { record c C0 fail "candidate func binary" "func from the tarball" "none (${TARBALL_STATE:-not configured})"; return 1; }

  oc get configmap gitea-endpoint -n kube-public >/dev/null 2>&1 && gitea=false
  phase="$(oc get csv -n openshift-operators -o json 2>/dev/null | jq -r '
    .items[] | select(.metadata.name | startswith("openshift-pipelines-operator-rh.")) | .status.phase' | head -n 1)"
  [ "$phase" = Succeeded ] && pipelines=false
  if [ "$gitea" = true ] || [ "$pipelines" = true ]; then
    echo "installing e2e dependencies (Gitea: ${gitea}, OpenShift Pipelines: ${pipelines}), log: ${RUN_LOG_DIR}/prepare-cluster.log"
    if ! INSTALL_GITEA="$gitea" INSTALL_PIPELINES="$pipelines" INSTALL_KEDA=false \
        "${BASEDIR}/prepare-ocp-cluster.sh" >"${RUN_LOG_DIR}/prepare-cluster.log" 2>&1; then
      record c C0 fail "e2e dependencies installed (Gitea, OpenShift Pipelines)" "prepare-ocp-cluster.sh succeeds" \
        "$(tail -n 1 "${RUN_LOG_DIR}/prepare-cluster.log")" "${RUN_LOG_DIR}/prepare-cluster.log"
      return 1
    fi
  fi
  record c C0 pass "e2e dependencies installed (Gitea, OpenShift Pipelines)"
}

# C1: one result per spec from the suite's JUnit report; skipped specs are
# summed up in a single line.
function record_suite_results() {
  local junit="$1" cases skipped
  cases="$(yq -p xml -o json '.' "$junit" | jq -c '
    [.testsuites.testsuite | if type == "array" then .[] else . end | .testcase
     | if type == "array" then .[] elif . == null then empty else . end]
    | .[] | {name: ."+@name", status: ."+@status",
             message: ((.failure // .error // {}) | if type == "object" then ."+@message" // ."+content" // "" else . end)}')" \
    || { record c C1 fail "suite results readable" "JUnit report" "cannot parse ${junit}"; return 0; }
  while IFS= read -r c; do
    local name status message
    name="$(jq -r '.name | sub("^\\[It\\] "; "")' <<<"$c")"; status="$(jq -r '.status' <<<"$c")"
    message="$(jq -r '.message // ""' <<<"$c" | head -n 3 | paste -sd' ' - | head -c 300)"
    case "$status" in
      # Suite hooks ([BeforeSuite], [SynchronizedAfterSuite], ...) only matter when they fail.
      passed) [[ "$name" == "["* ]] || record c C1 pass "$name" ;;
      failed|panicked|interrupted|timedout|aborted) record c C1 fail "$name" "passed" "$status" "$message" ;;
    esac
  done < <(jq -c 'select(.status != "skipped" and .status != "pending")' <<<"$cases")
  skipped="$(jq -s 'map(select(.status == "skipped" or .status == "pending")) | length' <<<"$cases")"
  [ "$skipped" -eq 0 ] || record c C1 skip "${skipped} specs skipped (label !bundle, --skip '${E2E_SKIP}', or self-skipped)"
}

# C2: the suite's pods that use a utils image ran the release one.
function check_suite_utils_images() {
  local images="$1" utils_repo seen bad pods nss
  utils_repo="${EXP_UTILS%@*}"
  seen="$(awk '$3 ~ /func-utils|functions-utils/' "$images" 2>/dev/null | sort -u)"
  if [ -z "$seen" ]; then
    record c C2 fail "on-cluster builds used the release utils image" "$EXP_UTILS" "no pod used a utils image" \
      "no on-cluster build ran (did every deploy spec fail early?)"
    return 0
  fi
  bad="$(awk -v want="$EXP_UTILS" '$3 != want {print $3}' <<<"$seen" | sort -u | paste -sd' ' -)"
  pods="$(awk '{print $2}' <<<"$seen" | sort -u | wc -l)"
  nss="$(awk '{print $1}' <<<"$seen" | sort -u | wc -l)"
  if [ -n "$bad" ]; then
    local note="not the release utils image"
    [[ "$bad" != *ghcr.io/knative/* ]] || note="upstream utils image: the func that started the build was not the productized one"
    [[ "$bad" != *"${utils_repo}@"* ]] || note="${note}; a different ${UTILS_REPO} digest: the operator's func and the candidate CLI disagree"
    record c C2 fail "on-cluster builds used the release utils image" "$EXP_UTILS" "$bad" "$note"
  else
    record c C2 pass "on-cluster builds used the release utils image (${pods} pods in ${nss} test namespaces)"
  fi
}

# C3: images in the suite's pods that are neither Red Hat images nor the
# function images the suite built: on-cluster builds pull them at run time, so
# they break disconnected clusters. A warning, not a release blocker by itself.
function check_suite_foreign_images() {
  local images="$1" foreign
  # One entry per image: "<image> (<n> pods, e.g. <pod>)".
  foreign="$(awk -v own="${E2E_REGISTRY}/" '
    $3 !~ /^registry\.redhat\.io\// && $3 !~ /^registry\.access\.redhat\.com\// && index($3, own) != 1 {
      if (!seen[$3 " " $2]++) { n[$3]++; ex[$3] = $2 }
    }
    END { for (i in n) printf "%s (%d pods, e.g. %s)\n", i, n[i], ex[i] }' "$images" 2>/dev/null | sort)"
  if [ -z "$foreign" ]; then
    record c C3 pass "on-cluster builds pull only Red Hat images"
  else
    record c C3 warn "on-cluster builds pull only Red Hat images" "registry.redhat.io/..." \
      "$(paste -sd';' - <<<"$foreign" | sed 's/;/; /g')" "pulled at build time: breaks disconnected clusters"
  fi
}

# C4: the functions ran with the requested deployer. The suite's
# DEFAULT_DEPLOYER only works if every func invocation passes it on, and
# upstream and OpenShift func builds default to different deployers.
function check_suite_deployer() {
  local images="$1" kinds
  # Function pods are the ones running an image the suite built (Tekton and
  # affinity-assistant pods carry the function label too).
  kinds="$(awk -v own="${E2E_REGISTRY}/" 'index($3, own) == 1 && ($4 == "knative" || $4 == "raw") {print $2, $4}' \
    "$images" 2>/dev/null | sort -u)"
  if [ -z "$kinds" ]; then
    record c C4 fail "functions deployed with the ${E2E_DEPLOYER} deployer" "$E2E_DEPLOYER" "no function pod seen"
    return 0
  fi
  local summary
  summary="$(awk '{n[$2]++} END {for (k in n) printf "%s %d pods; ", k, n[k]}' <<<"$kinds" | sed 's/; $//')"
  if awk -v want="$E2E_DEPLOYER" '$2 != want {bad = 1} END {exit !bad}' <<<"$kinds"; then
    record c C4 fail "functions deployed with the ${E2E_DEPLOYER} deployer" "$E2E_DEPLOYER" "$summary"
  else
    record c C4 pass "functions deployed with the ${E2E_DEPLOYER} deployer (${summary})"
  fi
}

function stage_c_operator_e2e_check() {
  header_text "Stage C: operator e2e suite (${MODE} mode, ${E2E_DEPLOYER} deployer)"
  stage_c_preconditions || return 0

  local ginkgo junit="e2e-junit.xml" log="${RUN_LOG_DIR}/e2e.log" images="${RUN_LOG_DIR}/e2e-pod-images.txt" rc=0
  make -C "$REPO_ROOT" ginkgo >"${RUN_LOG_DIR}/ginkgo-install.log" 2>&1 \
    || { record c C1 fail "ginkgo installed" "make ginkgo succeeds" "$(tail -n 1 "${RUN_LOG_DIR}/ginkgo-install.log")"; return 0; }
  ginkgo="${REPO_ROOT}/bin/ginkgo"
  # A fresh ttl.sh namespace per run, as run-e2e-tests.sh does (see there for
  # why ttl.sh needs FUNC_REMOTE=true and why FUNC_MANAGEMENT_DISABLED=true).
  E2E_REGISTRY="ttl.sh/funcop-e2e-$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'a-z0-9' | head -c 8)"
  echo "registry: ${E2E_REGISTRY}  skip: '${E2E_SKIP}'"
  echo "suite log: ${log} (30-60 min)"

  : >"$images"
  start_pod_watch "$images"
  # Unlike make test-e2e, no --fail-fast: a verification run reports every spec.
  (
    cd "$REPO_ROOT"
    FUNC_BIN="$FUNC_BIN" E2E_OPERATOR_NAMESPACE="$OPERATOR_NS" DEFAULT_DEPLOYER="$E2E_DEPLOYER" \
    REGISTRY="$E2E_REGISTRY" REGISTRY_INSECURE=false FUNC_REMOTE=true FUNC_MANAGEMENT_DISABLED=true \
      "$ginkgo" -v --timeout="$E2E_TIMEOUT" --label-filter='!bundle' ${E2E_SKIP:+--skip="$E2E_SKIP"} \
        --flake-attempts=2 -p --output-dir="$RUN_LOG_DIR" --junit-report="$junit" ./test/e2e/
  ) >"$log" 2>&1 || rc=$?
  stop_pod_watch

  if [ -s "${RUN_LOG_DIR}/${junit}" ]; then
    record_suite_results "${RUN_LOG_DIR}/${junit}"
  else
    record c C1 fail "operator e2e suite ran" "JUnit report" "none (ginkgo exit ${rc}): $(tail -n 1 "$log")" "$log"
  fi
  check_suite_utils_images "$images"
  check_suite_foreign_images "$images"
  check_suite_deployer "$images"
  check_suite_images_listed "$images"
}

# C5: every image the suite's builds and deploys pulled is listed in the CSV
# relatedImages, except the function images the suite built and the images
# OpenShift Pipelines injects into task pods (they come with Pipelines).
function check_suite_images_listed() {
  local images="$1" image
  if [ -z "$CLUSTER_RELATED" ]; then
    record c C5 skip "build images listed in the CSV relatedImages" "" "" "the installed CSV was not read (stage b)"
    return 0
  fi
  local used
  used="$(awk -v own="${E2E_REGISTRY}/" 'index($3, own) != 1 {print $3}' "$images" 2>/dev/null \
    | grep -vE '^registry\.redhat\.io/openshift-pipelines/pipelines-' | sort -u || true)"
  if [ -z "$used" ]; then
    record c C5 skip "build images listed in the CSV relatedImages" "" "" "no build or deploy pods were recorded"
    return 0
  fi
  while read -r image; do
    check_listed C5 c "on-cluster builds" "$image" "on-cluster builds and deploys"
  done <<<"$used"
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------

function write_report() {
  local report="$1" stages="$2" expected="$3"
  jq -s --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg stages "$stages" --arg mode "$MODE" \
    --arg func_bin "$LOCAL_FUNC_BIN" --arg tarball "$TARBALL_SOURCE" --arg expected "$expected" \
    --arg cli "$CLI_ARTIFACTS_PINNED" --arg ref "$FUNCTIONS_REF" --arg bundle "$BUNDLE_PINNED" \
    --arg csv "$CSV_NAME" --arg operator "$OPERATOR_IMAGE" \
    --arg b_source "$CLUSTER_SOURCE" --arg b_csv "$CLUSTER_CSV" --arg b_operator "$CLUSTER_OPERATOR_IMAGE" \
    --arg b_related "$CLUSTER_RELATED" \
    --arg b_source_csv "$(jq -r '[.spec.install.spec.deployments[].spec.template.spec.containers[].env[]? | select(.name == "FUNC_BINARY_SOURCE") | .value][0] // empty' "$CLUSTER_CSV_FILE" 2>/dev/null || true)" \
    --arg b_source_dep "${CLUSTER_BINARY_SOURCE:-}" --arg check_published "$CHECK_PUBLISHED" \
    --arg c_deployer "$E2E_DEPLOYER" --arg c_registry "$E2E_REGISTRY" \
    --arg ns "$TEST_NAMESPACE" --arg repo "${GITHUB_OWNER:+${GITHUB_OWNER}/${D_NAME}}" --arg runtime "$RUNTIME" --arg binary_url "$EXP_BINARY_URL" \
    'def opt: if . == "" then null else . end;
     {
       tool: "verify-release.sh",
       timestamp: $timestamp,
       mode: $mode,
       stages: ($stages | split(",")),
       inputs: {
         expected_file: ($expected | opt),
         func_bin: ($func_bin | opt),
         func_tarball: ($tarball | opt),
         cli_artifacts_image: ($cli | opt),
         functions_ref: ($ref | opt),
         bundle_image: ($bundle | opt),
         csv: ($csv | opt),
         operator_image: ($operator | opt),
         stage_b: (if $b_source == "" then null else {cluster_image_source: $b_source, csv: ($b_csv | opt), operator_image: ($b_operator | opt), related_images: ($b_related | split("\n") | map(select(. != "")))} end),
         stage_c: (if $c_registry == "" then null else {deployer: $c_deployer, registry: $c_registry} end),
         stage_d: (if $ns == "" then null else {namespace: $ns, repository: ($repo | opt), runtime: $runtime, expected_binary_source: ($binary_url | opt)} end),
         func_binary_source: (if $b_source_csv == "" and $b_source_dep == "" then null
                               else {csv: ($b_source_csv | opt), deployment: ($b_source_dep | opt), check_published: ($check_published == "true")} end)
       },
       checks: .,
       summary: {
         pass: map(select(.status == "pass")) | length,
         fail: map(select(.status == "fail")) | length,
         warn: map(select(.status == "warn")) | length,
         skip: map(select(.status == "skip")) | length
       }
     }' "$RESULTS" >"$report"
}

# JUnit XML for CI dashboards: one testsuite per stage, one testcase per check.
# Warnings pass, with the details in system-out.
function write_junit() {
  local report="$1" out="$2"
  jq -r '
    def x: tostring | @html;
    def details: [("expected: " + .expected), ("actual: " + .actual), ("note: " + .note)]
      | map(select(test(": .+$"))) | join("\n");
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
    "<testsuites name=\"verify-release\" tests=\"\(.checks | length)\" failures=\"\(.summary.fail)\" skipped=\"\(.summary.skip)\">",
    (.checks | group_by(.stage)[] |
      "  <testsuite name=\"stage \(.[0].stage)\" tests=\"\(length)\" failures=\"\(map(select(.status == "fail")) | length)\" skipped=\"\(map(select(.status == "skip")) | length)\">",
      (.[] | (. + {expected: (.expected // ""), actual: (.actual // ""), note: (.note // "")}) |
        "    <testcase classname=\"verify-release.\(.stage)\" name=\"\(.id) \(.description | x)\">"
        + (if .status == "fail" then "<failure message=\"\(.description | x)\">\(details | x)</failure>"
           elif .status == "skip" then "<skipped message=\"\(.note | x)\"/>"
           elif .status == "warn" then "<system-out>WARNING\n\(details | x)</system-out>"
           else "" end)
        + "</testcase>"),
      "  </testsuite>"),
    "</testsuites>"' "$report" >"$out"
}

# On exit: clean up after an aborted Stage D (unless --keep), stop the
# port-forward, remove the work directory.
function on_exit() {
  local rc=$?
  set +o errexit
  local aborted=false
  # Only once the stages started: earlier errors are setup errors (exit 2).
  [ "$REPORT_DONE" = true ] || [ -z "$REPORT_PATH" ] || [ ! -f "$RESULTS" ] || aborted=true
  if [ "$aborted" = true ]; then
    echo "run aborted (exit ${rc}) in stage ${CURRENT_STAGE:-setup}" >&2
    record "${CURRENT_STAGE:-setup}" ABORT fail "run completed" "all requested stages ran" "aborted (exit ${rc})" \
      "an unexpected error stopped the run; the checks before it are valid, see the console log"
  fi
  if [ "$D_CLEANUP_PENDING" = true ]; then
    if [ "$KEEP" = true ]; then
      echo "Stage D resources kept: namespace ${TEST_NAMESPACE}, repository ${GITHUB_OWNER}/${D_NAME}" >&2
    else
      echo "run aborted: cleaning up Stage D resources" >&2
      stage_d_cleanup record || true
    fi
  fi
  [ "$aborted" = false ] || finish_report || true
  stop_pod_watch
  [ -z "$PF_PID" ] || kill "$PF_PID" 2>/dev/null || true
  [ -z "$SVC_PF_PID" ] || kill "$SVC_PF_PID" 2>/dev/null || true
  if [ "$KEEP" = true ]; then
    echo "work directory kept: ${WORKDIR}"
  else
    rm -rf "${WORKDIR}"
  fi
  exit "$rc"
}

CHECK_PUBLISHED=false URL_OVERRIDE=""
KEEP=false
REPORT_DONE=false CURRENT_STAGE="" REPORT_PATH="" REPORT_STAGES="" REPORT_EXPECTED="" JUNIT_PATH=""

function run() {
  local expected="" stages="a,d" report="./verify-release-report.json" func_bin="" url_override="" junit=""
  REGISTRY_AUTHFILE=""
  CLI_ARTIFACTS_IMAGE="$DEFAULT_CLI_ARTIFACTS_IMAGE"
  BUNDLE_IMAGE="$DEFAULT_BUNDLE_IMAGE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --mode) MODE="${2:?--mode needs a value}"; shift 2 ;;
      --expected) expected="${2:?--expected needs a value}"; shift 2 ;;
      --func-bin) func_bin="${2:?--func-bin needs a value}"; shift 2 ;;
      --stages) stages="${2:?--stages needs a value}"; shift 2 ;;
      --report) report="${2:?--report needs a value}"; shift 2 ;;
      --func-binary-url) url_override="${2:?--func-binary-url needs a value}"; shift 2 ;;
      --registry-authfile) REGISTRY_AUTHFILE="${2:?--registry-authfile needs a value}"; shift 2 ;;
      --cli-artifacts-image) CLI_ARTIFACTS_IMAGE="${2:?--cli-artifacts-image needs a value}"; shift 2 ;;
      --bundle-image) BUNDLE_IMAGE="${2:?--bundle-image needs a value}"; shift 2 ;;
      --github-token-file) GITHUB_TOKEN_FILE="${2:?--github-token-file needs a value}"; shift 2 ;;
      --github-owner) GITHUB_OWNER="${2:?--github-owner needs a value}"; shift 2 ;;
      --runtime) RUNTIME="${2:?--runtime needs a value}"; shift 2 ;;
      --namespace) TEST_NAMESPACE="${2:?--namespace needs a value}"; shift 2 ;;
      --timeout) RUN_TIMEOUT="${2:?--timeout needs a value}"; shift 2 ;;
      --e2e-deployer) E2E_DEPLOYER="${2:?--e2e-deployer needs a value}"; shift 2 ;;
      --e2e-skip) E2E_SKIP="${2?--e2e-skip needs a value}"; shift 2 ;;
      --e2e-timeout) E2E_TIMEOUT="${2:?--e2e-timeout needs a value}"; shift 2 ;;
      --junit) junit="${2:?--junit needs a value}"; shift 2 ;;
      --check-published) CHECK_PUBLISHED=true; shift ;;
      --keep) KEEP=true; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "run: unknown argument: $1" ;;
    esac
  done
  require_tools jq yq curl strings tar

  local stage
  for stage in ${stages//,/ }; do
    case "$stage" in a|b|c|d) ;; *) die "unknown stage '$stage' (valid: a, b, c, d)" ;; esac
  done
  # Stages c and d run against the installed operator: check it first (b), once.
  if [[ ",${stages}," =~ ,[cd], ]] && [[ ",${stages}," != *",b,"* ]]; then
    stages="$(sed -E 's/(^|,)([cd])(,|$)/\1b,\2\3/' <<<"$stages")"
  fi
  case "$MODE" in
    dev)
      [ -z "$REGISTRY_AUTHFILE" ] || echo "note: --registry-authfile is only used in staged mode" >&2 ;;
    staged|released)
      require_tools oc skopeo
      [ -n "$REGISTRY_AUTHFILE" ] || die "${MODE} mode needs --registry-authfile (registry.stage.redhat.io credentials: the staged artifacts are the reference)"
      [ -r "$REGISTRY_AUTHFILE" ] || die "registry auth file not readable: $REGISTRY_AUTHFILE" ;;
    *) die "unknown mode '$MODE' (valid: dev, staged, released)" ;;
  esac
  # After the release the published tarball is part of what is verified.
  [ "$MODE" != released ] || CHECK_PUBLISHED=true
  if [[ ",${stages}," == *",b,"* ]]; then
    require_tools oc
    oc whoami >/dev/null 2>&1 || die "stages b, c and d need a cluster: oc whoami failed (KUBECONFIG?)"
  fi
  if [[ ",${stages}," == *",c,"* ]]; then
    require_tools oc go make
    [[ "$E2E_TIMEOUT" =~ ^[0-9]+[smh]$ ]] || die "--e2e-timeout must be a duration such as 90m"
    case "$E2E_DEPLOYER" in raw|knative) ;; *) die "unknown e2e deployer '$E2E_DEPLOYER' (valid: raw, knative)" ;; esac
    oc whoami >/dev/null 2>&1 || die "stage c needs a cluster: oc whoami failed (KUBECONFIG?)"
  fi
  URL_OVERRIDE="$url_override"
  [ "${CHECK_PUBLISHED_TARBALL:-}" = "true" ] && CHECK_PUBLISHED=true
  if [ "$MODE" = dev ] && [ -z "$expected" ]; then
    require_tools oc skopeo
    oc whoami >/dev/null 2>&1 || die "dev mode without --expected reads the build from the cluster: oc whoami failed (KUBECONFIG?)"
  fi
  if [[ ",${stages}," == *",d,"* ]]; then
    require_tools oc
    [ -n "$GITHUB_TOKEN_FILE" ] || die "stage d needs --github-token-file (fine-grained PAT, see the header)"
    [ -r "$GITHUB_TOKEN_FILE" ] || die "GitHub token file not readable: $GITHUB_TOKEN_FILE"
    case "$RUNTIME" in node|quarkus) ;; *) die "unknown runtime '$RUNTIME' (valid: node, quarkus)" ;; esac
    [[ "$RUN_TIMEOUT" =~ ^[0-9]+$ ]] || die "--timeout must be a number of seconds"
    oc whoami >/dev/null 2>&1 || die "stage d needs a cluster: oc whoami failed (KUBECONFIG?)"
  fi

  LOCAL_FUNC_BIN=""
  if [ -n "$func_bin" ]; then
    LOCAL_FUNC_BIN="$(command -v "$func_bin" 2>/dev/null)" || die "func binary not found: $func_bin"
  fi

  WORKDIR="$(mktemp -d -t verify-release.XXXXXX)"
  RESULTS="${WORKDIR}/results.jsonl"
  : >"$RESULTS"
  trap on_exit EXIT
  trap 'exit 130' INT TERM

  if staged_like; then
    resolve_cli_artifacts
    local generated=false
    if [ -z "$expected" ]; then
      expected="${WORKDIR}/versions.yaml"
      gen_versions --functions-ref "$FUNCTIONS_REF" --release "staged ${FUNCTIONS_REF}" >"$expected"
      echo "expected values:     generated from openshift/functions@${FUNCTIONS_REF}/${CLI_DOCKERFILE}"
      generated=true
    fi
    load_expected "$expected"
    # The tarball under test comes from the CLI artifacts image; the URL is only
    # what D2 expects in the workflow. gen-versions guessed a GitHub release URL
    # for the commit, which a stage release does not have: without an explicit
    # URL, stage B derives the CGW URL from the installed version.
    [ "$generated" = false ] || EXP_BINARY_URL=""
    EXP_BINARY_URL="${url_override:-$EXP_BINARY_URL}"
  elif [ -n "$expected" ]; then
    load_expected "$expected"
    EXP_BINARY_URL="${url_override:-$EXP_BINARY_URL}"
    [ -n "$LOCAL_FUNC_BIN" ] || [ -n "$EXP_BINARY_URL" ] \
      || die "no func binary: pass --func-bin, or --expected with a func_binary_url (or --func-binary-url)"
  else
    # No --expected: verify the build the cluster runs.
    resolve_from_cluster
    expected="${WORKDIR}/versions.yaml"
    gen_versions --functions-ref "$FUNCTIONS_REF" --release "cluster ${FUNCTIONS_REF:0:7}" >"$expected"
    echo "expected values:     generated from openshift/functions@${FUNCTIONS_REF}/${CLI_DOCKERFILE}"
    load_expected "$expected"
    # gen-versions guessed a GitHub release URL for the commit; there is none.
    # Stage D's runner needs a public URL, which only --func-binary-url gives.
    EXP_BINARY_URL="$url_override"
  fi

  # The binary later stages run: an explicit --func-bin wins, otherwise the
  # one from the tarball.
  fetch_tarball
  FUNC_BIN="${LOCAL_FUNC_BIN:-$TARBALL_BIN}"
  echo "func under test:     ${FUNC_BIN:-<none: tarball ${TARBALL_STATE:-not configured}>}"

  REPORT_PATH="$report" REPORT_STAGES="$stages" REPORT_EXPECTED="$expected" JUNIT_PATH="$junit"
  for stage in ${stages//,/ }; do
    CURRENT_STAGE="$stage"
    case "$stage" in
      a)
        stage_a_image_consistency_check ;;
      b)
        stage_b_installed_operator_check ;;
      c)
        if [ "$CLUSTER_OK" = false ]; then
          record c C0 skip "operator e2e suite" "" "" "the installed operator failed stage B"; continue
        fi
        mkdir -p "${report%.json}-logs"
        RUN_LOG_DIR="$(cd "${report%.json}-logs" && pwd)"   # absolute: stage C runs ginkgo from the repo root
        stage_c_operator_e2e_check ;;
      d)
        if [ "$CLUSTER_OK" = false ]; then
          record d D0 skip "plugin flow" "" "" "the installed operator failed stage B"; continue
        fi
        mkdir -p "${report%.json}-logs"
        RUN_LOG_DIR="$(cd "${report%.json}-logs" && pwd)"   # absolute: stage C runs ginkgo from the repo root
        stage_d_plugin_flow_check
        [ "$PF_RESTARTS" -eq 0 ] || record d D0 warn "plugin backend port-forward stayed up" "no restart" \
          "restarted ${PF_RESTARTS} time(s)" "the results are valid; frequent restarts point at plugin pod restarts or network trouble"
        if [ "$KEEP" = true ] && [ "$D_CLEANUP_PENDING" = true ]; then
          record d D8 skip "cleanup" "" "" "--keep: namespace ${TEST_NAMESPACE}, repository ${GITHUB_OWNER}/${D_NAME} left in place"
        elif [ "$D_CLEANUP_PENDING" = true ]; then
          stage_d_cleanup record
        fi ;;
    esac
  done

  CURRENT_STAGE=""
  finish_report
  [ "$(jq '.summary.fail' "$REPORT_PATH")" -eq 0 ]
}

# Write the JSON report (and JUnit), print the summary. Called once: at the end
# of a run, or by on_exit when the run aborted, so the checks recorded so far
# are not lost.
function finish_report() {
  REPORT_DONE=true
  write_report "$REPORT_PATH" "$REPORT_STAGES" "$REPORT_EXPECTED"
  [ ! -d "$RUN_LOG_DIR" ] || echo "logs: ${RUN_LOG_DIR}"
  header_text "Summary"
  jq -r '.checks | group_by(.stage)[] | "stage \(.[0].stage): " +
    ([("pass", "fail", "warn", "skip") as $s | "\($s) \(map(select(.status == $s)) | length)"] | join("  "))' "$REPORT_PATH"
  jq -r '.summary | "total:   pass \(.pass)  fail \(.fail)  warn \(.warn)  skip \(.skip)"' "$REPORT_PATH"
  echo "report: ${REPORT_PATH}"
  if [ -n "$JUNIT_PATH" ]; then
    write_junit "$REPORT_PATH" "$JUNIT_PATH"
    echo "junit:  ${JUNIT_PATH}"
  fi
}

function usage() {
  sed -n '3,/^$/{s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"
}

case "${1:-}" in
  gen-versions) shift; gen_versions "$@" ;;
  run) shift; run "$@" ;;
  -h|--help|help) usage ;;
  "") usage; exit 2 ;;
  *) die "unknown subcommand: $1 (use gen-versions or run)" ;;
esac
