# Contributing to func-operator

Thank you for your interest in contributing to func-operator! This guide will help you get started.

## How to Contribute

### Reporting Issues

If you find a bug or have a feature request, please [open an issue](https://github.com/functions-dev/func-operator/issues/new) on GitHub.

### Submitting Pull Requests

1. Fork the repository and create your branch from `main`.
2. Make your changes, ensuring they follow the guidelines below.
3. Run tests and linting locally before pushing.
4. Open a pull request against `main`.

All CI checks must pass before a pull request can be merged.

### Backporting Changes

To backport a merged PR to a release branch, comment `/cherry-pick release-X.Y` on the PR. This automatically creates a new PR with the cherry-picked changes against the target branch.

## Further Reading

- [Architecture Overview](docs/architecture.md) - system components, reconciliation flow, CRD lifecycle
- [Release Process](docs/release.md) - branching model, versioning, automated tag management
- [Gitea Integration](docs/development/gitea-integration.md) - e2e test infrastructure details

## Development

### Prerequisites

- Go (see `go.mod` for the required version)
- Docker
- [Kind](https://kind.sigs.k8s.io/) (for local development)
- kubectl

### Local Development Cluster

For local development, you can use the provided script to set up a Kind cluster with all prerequisites:

```bash
./hack/create-kind-cluster.sh
```

This script will:
- Create a local Kind cluster with multiple worker nodes
- Set up a local container registry on `localhost:5001`
- Install Tekton Pipelines
- Install Knative Serving with Kourier
- Configure the cluster to use the local registry

**Note:** The local registry uses HTTPS with a self-signed certificate. When running E2E tests locally, you need to set `REGISTRY_INSECURE=true` so the operator accepts the self-signed certificate (see [E2E Tests](#e2e-tests)).

### Build and Install the Operator

```bash
make docker-build IMG=<your-registry>/func-operator:latest
make deploy IMG=<your-registry>/func-operator:latest
```

### Debugging

For debugging the operator with [Delve](https://github.com/go-delve/delve), use the debug targets:

```bash
# Build the debug image (includes Delve debugger and debug symbols)
make docker-build-debugger IMAGE_TAG_BASE=<your-registry>/func-operator

# Push the debug image
make docker-push-debugger IMAGE_TAG_BASE=<your-registry>/func-operator

# Deploy the operator in debug mode
make deploy-debugger IMAGE_TAG_BASE=<your-registry>/func-operator
```

The debug deployment runs the operator under Delve in headless mode, listening on port 40000. To connect your debugger:

```bash
# Port-forward to access the debugger
kubectl port-forward -n func-operator-system deployment/func-operator-controller-manager 40000:40000

# Connect with Delve CLI
dlv connect localhost:40000
```

You can also connect using your IDE's remote debugging features (VS Code, GoLand, etc.) by configuring it to connect to `localhost:40000`.

## Code Generation

After modifying API types or interfaces, regenerate the derived code:

```bash
make update-codegen
```

This runs three sub-targets:
- `generate` - DeepCopy and DeepCopyInto methods
- `manifests` - CRDs, ClusterRoles, and webhook configurations
- `gen-mocks` - Mock implementations via [mockery](https://github.com/vektra/mockery)

## Go Modules

`api/` is a separate Go module (`github.com/functions-dev/func-operator/api`), so other projects such as knative/func can import the CRD types without pulling in the operator's dependencies.

- The root `go.mod` requires it and points it at the local folder with `replace github.com/functions-dev/func-operator/api => ./api`, so the operator always builds against the types in the same commit.
- `./...` from the repository root does not include `api/`. The `fmt`, `vet`, `test` and `lint` make targets run a second time inside `api/`; do the same when running Go commands by hand, e.g. `cd api && go mod tidy`.
- Other projects use released versions of the module, tagged with an `api/` prefix (e.g. `api/v0.4.0`).
- `api/go.mod` keeps its `k8s.io` versions low on purpose (now v0.36.0). Go treats them as the minimum for every project that imports the module, so a newer version here forces knative/func to upgrade Kubernetes too. Dependabot does not update `api/`: raise its versions by hand, only when the types need a newer Kubernetes API. The operator itself builds with the versions in the root `go.mod`.
- The root `go.mod` follows the Kubernetes version of the knative stack (knative.dev/pkg, serving, eventing, func), now v0.36.5 with controller-runtime v0.24. Dependabot takes only patch updates for `k8s.io/*` and controller-runtime: raise the minor version by hand once knative has moved.

## Testing

### Unit Tests

```bash
make test
```

### E2E Tests

E2E tests require a Kind cluster with Gitea (an in-cluster Git server providing complete test isolation):

```bash
make create-kind-cluster  # Sets up cluster with Gitea
REGISTRY_INSECURE=true make test-e2e
```

The `REGISTRY_INSECURE=true` flag is required because the local Kind registry uses a self-signed TLS certificate.

See [Gitea Integration](docs/development/gitea-integration.md) for details on the test infrastructure.

### Sources E2E Tests (ObjectBucketSource)

The sources e2e suite (see `test/sources_e2e`) covers the ObjectBucketSource
end to end: it creates ObjectBucketClaims backed by NooBaa, deploys test
functions with the `func` CLI (HTTP/cloudevents and Kafka-triggered), wires
them up as sinks, and verifies that S3 object uploads reach the functions as
CloudEvents.

Unlike the main e2e suite it targets an OpenShift cluster and does not require
Gitea. Prerequisites on the target cluster (the one the current kubeconfig
points at):

- The func-operator and the objectbucket-notifications-adapter installed in
  Kafka mode, with NooBaa/Kafka connected according to
  [hack/noobaa-kafka-connection-setup.sh](hack/noobaa-kafka-connection-setup.sh)
- OpenShift Data Foundation (NooBaa) installed
- A Strimzi Kafka cluster `my-cluster` running in the `kafka` namespace with
  SASL/SCRAM-SHA-512 on port 9095 (the tests create their own KafkaTopics and
  KafkaUsers there)
- The `func` CLI and the `oc` CLI on the `PATH`, and `podman` available for
  image pushes (the tests upload test objects through an uploader function
  exposed via an OpenShift Route)

Run it with (adjust `E2E_OPERATOR_NAMESPACE` to the namespace the operator and
adapter run in):

```bash
E2E_OPERATOR_NAMESPACE=openshift-serverless-functions go test ./test/sources_e2e -ginkgo.v
```

When the `REGISTRY` environment variable is unset, the tests automatically
use the OpenShift integrated image registry: they create the `func-e2e-images`
namespace with a push service account, log `podman` in, and create
per-test-namespace pull secrets. All test deployments live in random test
namespaces that are cleaned up on success.

### Bundle Tests

```bash
REGISTRY_INSECURE=true make test-e2e-bundle
```

## Linting

```bash
# Run linter
make lint

# Run linter with auto-fix
make lint-fix
```