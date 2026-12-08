# Release verification (OpenShift Serverless Functions)

`hack/openshift/verify-release.sh` checks that a Serverless Functions release candidate is consistent and
works end to end: the `func` CLI, the operator, the console plugin and the GitHub Actions flow the plugin
generates. It runs against a cluster someone else prepared (by hand, Jenkins or Prow) and writes a JSON report,
optionally JUnit XML.

`hack/openshift/install-release.sh` prepares such a cluster: it installs the operator through OLM, the way a
user gets it, from the Konflux catalog (`dev`) or the staged bundle (`staged`).

All options are documented in the scripts themselves: `verify-release.sh --help`, and the header of
`install-release.sh`.

## What is verified

| Stage | What | Cluster | Time |
|---|---|---|---|
| **A** | The images baked into the `func` CLI (utils, kafka adapter, S2I builders) are the release ones, exist where they should, and the tarball has the expected layout | no | ~1 min |
| **B** | The installed operator: the cluster pulls release images from the expected source, the operator CSV succeeded, the `func` inside the running operator embeds the same images as the CLI | yes | seconds |
| **C** | The operator e2e suite (`test/e2e`) against the installed operator, with the candidate `func` as the client and all builds on-cluster (Tekton) | yes | ~5 min (+ Gitea/Pipelines install on first run) |
| **D** | The plugin flow through its REST API (the calls the console UI makes): store a GitHub token, create a function, let the generated GitHub Actions workflow build and deploy it, change the source, check it redeploys, clean up | yes | ~6–10 min |

Stages run in this order. Stage B runs automatically before C and D, and C/D are skipped if the operator is not
installed as expected. The default is `--stages a,d`; stage C is opt-in because it installs Gitea and OpenShift
Pipelines on the cluster.

## Modes: where the release artifacts come from

| Mode | Use | Expected values | CLI under test | Cluster install |
|---|---|---|---|---|
| `dev`, no `--expected` | daily verification of a Konflux build | generated from the openshift/functions commit the **running operator's `func`** was built from | Konflux `functions-func-cli-artifacts:<commit>` | `install-release.sh` |
| `dev --expected <file>` | verify a named release (e.g. a GitHub pre-release) | the file (`gen-versions --functions-ref <tag>`) | downloaded from the file's `func_binary_url` | `install-release.sh` |
| `staged` | verify what a stage release put on `registry.stage.redhat.io` | generated from the staged CLI artifacts image's `vcs-ref` | staged `functions-func-cli-artifacts-rhel9:2.0` | `install-release.sh --mode staged` |

Which build does `dev` mode without `--expected` verify? Exactly the one installed on the cluster. The script
reads the operator image the cluster runs and derives everything else from it: the commit, the expected images
and the CLI tarball. It never looks for the newest Konflux build while testing, so a build that appears in the
meantime doesn't change what is verified. The newest build is picked in one place only: `install-release.sh`
without `--catalog-image` installs the newest catalog on the first run and keeps the cluster on it afterwards.

With `--expected`, stage B (B3) fails if the cluster runs a different build than the file describes. That is
intended: the CLI and the operator must come from one build.

A cluster is installed for one mode only. `install-release.sh` redirects the release image names
(`registry.redhat.io/openshift-serverless-tech-preview/*`) to Konflux (`dev`) or to `registry.stage.redhat.io`
(`staged`), and refuses a cluster that already has the other redirect: with both, a pull could come from either.

## Prerequisites

- `bash`, `curl`, `jq`, `yq` (mikefarah v4), `strings` (binutils), `tar`, `skopeo`
- for stages B–D: `oc` logged in as cluster-admin (`KUBECONFIG`), OpenShift 4.22
- for stage C: `go`, `make`; the cluster must reach `ttl.sh` (the suite pushes images there)
- for stage D: a fine-grained GitHub token in a file, for a **test account** (the stage creates and deletes a
  repository per run). Permissions: Administration, Contents, Workflows, Secrets, Variables (read/write),
  Actions (read)
- for staged mode: a plain `auth.json` with `registry.stage.redhat.io` credentials
  (`skopeo login --authfile <file> registry.stage.redhat.io`; credential helpers are not read).
  `install-release.sh --mode staged` adds them to the cluster's global pull secret and needs `operator-sdk`
  (fetched with `make operator-sdk` if missing)

Secrets are only passed as files (or `KUBECONFIG`). They are never printed, and never appear on a command line
(the script passes them to `curl` on stdin).

## Typical runs

Prepare a cluster once (10–20 min). Re-running changes nothing; the catalog stays the one picked first:

```bash
hack/openshift/install-release.sh                      # latest Konflux catalog for OCP 4.22
hack/openshift/install-release.sh --catalog-image <ref>  # a specific catalog build
```

An existing install may be any build, so CI should pass `--fail-if-installed`: the script then stops, changing
nothing, if it finds any part of a Serverless Functions install (and lists it). Without the flag, a re-run
completes an install that stopped halfway. To test an install that is already there, skip `install-release.sh`
and run `verify-release.sh`: stage B checks the installed operator.

Verify the build the cluster runs, all stages:

```bash
hack/openshift/verify-release.sh run --stages a,c,d \
  --func-binary-url <public URL of a func-linux-amd64.tar.gz> \
  --github-token-file <file> \
  --report report.json --junit report.xml
```

Stage D needs `--func-binary-url` here: the GitHub runner downloads `func` from a public URL, and Konflux builds
have none. Until the productized tarball is published on mirror.openshift.com, use a GitHub pre-release, e.g.
`https://github.com/openshift/functions/releases/download/v2.0.1-pre1/func-linux-amd64.tar.gz`.

Verify a named release:

```bash
hack/openshift/verify-release.sh gen-versions --functions-ref v2.0.1-pre1 > pre1.yaml
hack/openshift/verify-release.sh run --expected pre1.yaml --stages a,d --github-token-file <file>
```

Verify what is staged, without a cluster (stage A only):

```bash
hack/openshift/verify-release.sh run --mode staged --registry-authfile <auth.json> --stages a
```

Verify what is staged, all stages, on a cluster without a dev install:

```bash
hack/openshift/install-release.sh --mode staged --registry-authfile <auth.json>
hack/openshift/verify-release.sh run --mode staged --registry-authfile <auth.json> --stages a,c,d \
  --github-token-file <file> --report report.json --junit report.xml
```

In staged mode the CLI under test always comes from the staged CLI artifacts image. D2 expects the generated
workflow to download `func` from the release's CGW URL,
`https://mirror.openshift.com/pub/cgw/serverless-functions/<installed version>/func-linux-amd64.tar.gz`
(`--func-binary-url` overrides it). That URL answers 404 until the release publishes the tarball (SRVOCF-1265), so
a workflow that uses it fails in D3, and D3 says why.

Other useful options: `--runtime quarkus` (stage D), `--e2e-deployer knative` (stage C), `--keep` (keep the work
directory and stage D's repository and namespace for debugging).

## Checks

| ID | Check | A failure means |
|---|---|---|
| A1 | `func version -o json` reports the expected utils image | the CLI was built with other image pins than the release ref |
| A2 | the expected utils and kafka digests are embedded, exactly one of each | same, or a stale second digest |
| A3 | the S2I builder images are embedded | the CLI would build with other builders on GitHub runners |
| A4 | the tarball was obtained and has `func` at the archive root | download/extract failed, or `functions-dev/action` cannot install it |
| A5 | (dev) every embedded digest exists in the Konflux registry | an image the CLI needs was never built |
| A6 | (staged) every embedded and bundle image exists on stage | the stage release is incomplete |
| A7 | (staged) the bundle's operator `func` embeds the same images | operator and CLI come from different builds |
| B1 | the cluster pulls release images from the mode's source | the cluster was installed for another mode (or mixes Konflux and stage mirrors) |
| B2 | the operator CSV succeeded | the operator is not installed or not healthy |
| B3 | the running operator's `func` embeds the expected images | operator and CLI come from different builds |
| B4 | the operator's deployments and the console plugin run images listed in the installed CSV's `relatedImages`; the plugin runs the CSV's `CONSOLE_PLUGIN_IMAGE` | the cluster runs an image the CSV does not declare |
| B5 | every image the operator's `func` references (utils, kafka adapter, Tekton task images, S2I builders) is listed in `relatedImages` | a disconnected install would not mirror it (`oc-mirror` copies exactly that list) |
| B6 | (staged) the installed CSV is the staged bundle's: same name and images | the cluster was installed from another bundle |
| C0 | Gitea and OpenShift Pipelines present (installed if missing) | the suite cannot run |
| C1 | one result per e2e spec | a product or suite failure; see the logs |
| C2 | on-cluster builds used the release utils image | the client or operator `func` carries another utils image |
| C3 | (warning) on-cluster builds pull only Red Hat images | something is pulled from outside Red Hat registries (disconnected clusters break) |
| C4 | functions ran with the requested deployer | the deployer setting did not reach the deployment |
| C5 | every image builds and deploys pulled is listed in `relatedImages` (besides the suite's function images and the images OpenShift Pipelines injects) | a disconnected install would not mirror it |
| D0 | plugin reachable, GitHub token valid; warning if the plugin port-forward was restarted | setup problem; a warning alone does not invalidate the results |
| D1 | token stored, function created through the plugin | plugin backend or GitHub problem |
| D2 | the generated workflow uses s2i and downloads `func` from the release tarball URL | the plugin generates the wrong workflow, or the operator configures another URL |
| D3 | the first workflow run succeeds; the function answers | build or deploy through GitHub Actions is broken; or the tarball URL is not published yet (the note says so) |
| D5 | a source change rebuilds and redeploys (new revision, image, response) | the update path is broken |
| D6 | the in-cluster dialer used the release utils image | the workflow's `func` carries another utils image |
| D7 | no "failed to sync Function CR" in the run logs | the operator gets no Function CR for plugin-deployed functions |
| D8 | cleanup: stored token, repository, namespace | leftovers; RBAC problems can hide here |
| D9 | env vars (plain and secret-backed) in the spec and in the running function | env var handling is broken |

Failures caused by an open ticket name the ticket in their note. As of TP1 development, these fail by design
until the tickets land: **D2, D6** (SRVOCF-1246: the workflow still installs the upstream `func`), **D7**
(SRVOCF-1145), and **B5, C5** for the images not yet in `relatedImages` (SRVOCF-1268).

Until functions-dev/func-operator#319 reaches this repository (through the upstream sync), the e2e suite looks
for the operator in `func-operator-system`: in **C1** the two `Manager` specs ("should run successfully", "with
curl-metrics-pod should ensure the metrics endpoint is serving metrics") fail against an operator installed in
`openshift-operators`, and `--e2e-deployer knative` deploys raw functions with the productized `func` (**C4**
fails).

## Output

- console: one line per check (`PASS`/`FAIL`/`WARN`/`SKIP`, ID, description; expected/actual/note on failures),
  a summary per stage
- `--report <file>` (JSON): inputs (mode, pinned images, commit, CSV, operator image, stage C/D settings),
  every check, summary
- `--junit <file>`: one test suite per stage, one test case per check (warnings pass, with details in
  system-out)
- `<report>-logs/`: the e2e suite log and JUnit, recorded pod images, Gitea/Pipelines install log, GitHub
  Actions run logs

Exit code: `0` no check failed, `1` at least one failed, `2` usage or setup error.

## Related scripts

- `hack/openshift/prepare-ocp-cluster.sh` and `run-e2e-tests.sh`: the e2e suite for development (operator
  deployed from source); stage C reuses the cluster preparation.
