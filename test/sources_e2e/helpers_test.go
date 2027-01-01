/*
Copyright 2026.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package sources_e2e

import (
	"encoding/base64"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	. "github.com/onsi/ginkgo/v2" // nolint:revive,staticcheck
	. "github.com/onsi/gomega"    // nolint:revive,staticcheck
	"k8s.io/apimachinery/pkg/util/rand"

	"github.com/functions-dev/func-operator/test/utils"
)

const (
	// funcE2EImagesNamespace is the namespace hosting function images pushed
	// by the e2e tests when running against the OpenShift image registry.
	funcE2EImagesNamespace = "func-e2e-images"
	// funcE2ERegistrySA is the service account granted push access to
	// funcE2EImagesNamespace.
	funcE2ERegistrySA = "func-e2e-pusher"
	// registryPullSecretName is the name of the docker-registry secret created
	// in each test namespace so deployed functions can pull their images.
	registryPullSecretName = "func-e2e-registry-creds"
	// imageRegistryNamespace is the namespace of the OpenShift image registry.
	imageRegistryNamespace = "openshift-image-registry"
	// registryTokenDuration is how long the push service account token issued
	// by setupFunctionRegistry remains valid.
	registryTokenDuration = "24h"

	// noobaaStorageClassName is the NooBaa storage class backing the
	// ObjectBucketClaims created by the e2e tests. It must match the
	// NOOBAA_ADAPTER_STORAGECLASS_PATTERN configured on the
	// objectbucket-notifications-adapter.
	noobaaStorageClassName = "openshift-storage.noobaa.io"

	// Kafka-related defaults for the e2e test cluster: a Strimzi Kafka cluster
	// named "my-cluster" running in the "kafka" namespace, with SASL/SCRAM-SHA-512
	// enabled on port 9095 (see hack/noobaa-kafka-connection-setup.sh). The
	// ObjectBucket notifications flow through the "mcg-adapter-notifications"
	// topic on the same cluster.
	// kafkaNamespace is the namespace of the Strimzi Kafka cluster the e2e
	// tests create their KafkaTopics and KafkaUsers in.
	kafkaNamespace = "kafka"
	// kafkaClusterName is the name of the Strimzi Kafka cluster.
	kafkaClusterName = "my-cluster"
	// kafkaBootstrapServers is the SASL bootstrap address of the Kafka cluster.
	kafkaBootstrapServers = "my-cluster-kafka-bootstrap.kafka.svc:9095"
)

var (
	setupOpenShiftRegistryOnce sync.Once
	setupOpenShiftRegistryErr  error

	// openShiftRegistryHost and openShiftRegistryToken are set when the
	// OpenShift image registry setup ran; they are used to create pull
	// secrets in the test namespaces.
	openShiftRegistryHost  string
	openShiftRegistryToken string
)

// setupFunctionRegistry ensures `func deploy` has a registry to push to.
//
// When the REGISTRY environment variable is set (e.g. the local Kind registry
// used by the test/e2e suite), it is a no-op. Otherwise it assumes the current
// kubeconfig points at an OpenShift cluster with the integrated image
// registry: it discovers the registry's default route, creates a namespace and
// service account for pushes, logs podman in with the service account token,
// and exports REGISTRY and REGISTRY_INSECURE so that utils.RunFuncDeploy pushes
// there (images are served over the route's TLS with a cluster-internal CA,
// hence insecure mode).
func setupFunctionRegistry() error {
	setupOpenShiftRegistryOnce.Do(func() {
		setupOpenShiftRegistryErr = setupOpenShiftRegistry()
	})
	return setupOpenShiftRegistryErr
}

func setupOpenShiftRegistry() error {
	if os.Getenv("REGISTRY") != "" {
		// Registry pre-configured externally (e.g. Kind registry); nothing to do.
		return nil
	}

	out, err := utils.RunCmd("kubectl", "get", "route", "default-route",
		"-n", imageRegistryNamespace, "-o", "jsonpath={.spec.host}")
	if err != nil {
		return fmt.Errorf("getting the OpenShift image registry default route: %w", err)
	}
	host := strings.TrimSpace(out)
	if host == "" {
		return fmt.Errorf("the OpenShift image registry default route is empty")
	}

	// Namespace, service account and role binding for image pushes.
	manifest := fmt.Sprintf(`apiVersion: v1
kind: Namespace
metadata:
  name: %[1]s
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: %[2]s
  namespace: %[1]s
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: func-e2e-images-image-builder
  namespace: %[1]s
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: system:image-builder
subjects:
  - kind: ServiceAccount
    name: %[2]s
    namespace: %[1]s
`, funcE2EImagesNamespace, funcE2ERegistrySA)

	if _, err := applyKubectlManifest(manifest); err != nil {
		return fmt.Errorf("creating registry namespace, service account and role binding: %w", err)
	}

	// Token used both for podman push (via podman login) and for image pulls
	// (via the docker-registry secrets created by createRegistryPullSecret).
	tokenOut, err := utils.RunCmd("kubectl", "create", "token", funcE2ERegistrySA,
		"-n", funcE2EImagesNamespace, "--duration="+registryTokenDuration)
	if err != nil {
		return fmt.Errorf("creating registry service account token: %w", err)
	}
	token := strings.TrimSpace(tokenOut)
	if token == "" {
		return fmt.Errorf("registry service account token is empty")
	}

	// Log podman in so `func deploy` (pack builder) can push images. The token
	// is passed via stdin (--password-stdin) so it never appears in the
	// logged command line (utils.Run prints "running: <command>").
	cmd := exec.Command("podman", "login",
		"--username", funcE2ERegistrySA,
		"--password-stdin",
		"--tls-verify=false",
		host)
	cmd.Stdin = strings.NewReader(token)
	if _, err := utils.Run(cmd); err != nil {
		return fmt.Errorf("podman login to the image registry: %w", err)
	}

	// Point func deploy at the registry.
	if err := os.Setenv("REGISTRY", host+"/"+funcE2EImagesNamespace); err != nil {
		return err
	}
	if err := os.Setenv("REGISTRY_INSECURE", "true"); err != nil {
		return err
	}

	openShiftRegistryHost = host
	openShiftRegistryToken = token
	return nil
}

// createRegistryPullSecret creates a docker-registry secret named
// registryPullSecretName in the given namespace, allowing function pods to
// pull the images pushed by the e2e tests. It is a no-op when the registry
// was configured externally via REGISTRY (e.g. the local Kind registry, which
// does not require pull secrets).
func createRegistryPullSecret(namespace string) error {
	if openShiftRegistryHost == "" {
		return nil
	}

	// Build the .dockerconfigjson and pass it via a temp file, so the token
	// never appears in the logged command line (utils.Run prints
	// "running: <command>").
	auth := base64.StdEncoding.EncodeToString(
		[]byte(funcE2ERegistrySA + ":" + openShiftRegistryToken))
	dockerConfig := fmt.Sprintf(`{"auths":{"%s":{"username":"%s","auth":"%s"}}}`,
		openShiftRegistryHost, funcE2ERegistrySA, auth)

	configFile, err := os.CreateTemp("", "registry-pull-secret-*.json")
	if err != nil {
		return fmt.Errorf("creating temp docker config file: %w", err)
	}
	defer os.Remove(configFile.Name())
	defer configFile.Close()
	if _, err := configFile.WriteString(dockerConfig); err != nil {
		return fmt.Errorf("writing temp docker config file: %w", err)
	}

	_, err = utils.RunCmd("kubectl", "create", "secret", "docker-registry", registryPullSecretName,
		"-n", namespace,
		"--from-file=.dockerconfigjson="+configFile.Name())
	if err != nil {
		return fmt.Errorf("creating registry pull secret in %s: %w", namespace, err)
	}
	return nil
}

// createObjectBucketClaim creates an ObjectBucketClaim backed by NooBaa in the
// given namespace. The OBC's name is also the name of the ConfigMap and Secret
// that provide the bucket credentials once the claim is bound.
func createObjectBucketClaim(namespace, name string) error {
	manifest := fmt.Sprintf(`apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata:
  name: %[1]s
  namespace: %[2]s
spec:
  generateBucketName: %[1]s
  storageClassName: %[3]s
`, name, namespace, noobaaStorageClassName)

	if _, err := applyKubectlManifest(manifest); err != nil {
		return fmt.Errorf("creating ObjectBucketClaim %s/%s: %w", namespace, name, err)
	}
	return nil
}

// waitForObjectBucketClaim waits until the ObjectBucketClaim is bound, i.e.
// until its ConfigMap and Secret are available. Note that the OBC exposes
// Bound as status.phase (it has no conditions), so the wait uses a jsonpath.
func waitForObjectBucketClaim(namespace, name string) error {
	if _, err := utils.RunCmd("kubectl", "wait", "--for=jsonpath={.status.phase}=Bound",
		"objectbucketclaim/"+name, "-n", namespace, "--timeout=600s"); err != nil {
		return fmt.Errorf("waiting for ObjectBucketClaim %s/%s to be bound: %w", namespace, name, err)
	}
	return nil
}

// deleteObjectBucketClaim deletes an ObjectBucketClaim created by
// createObjectBucketClaim.
func deleteObjectBucketClaim(namespace, name string) error {
	if _, err := deleteKubectl("objectbucketclaim", name, namespace); err != nil {
		return fmt.Errorf("deleting ObjectBucketClaim %s/%s: %w", namespace, name, err)
	}
	return nil
}

// uploadObjectToBucket uploads a small test object with the given key to the
// bucket, by POSTing it to the uploader function (see deployUploader) via its
// externally exposed OpenShift Route (see exposeServiceRoute).
func uploadObjectToBucket(routeHost, key string) error {
	uploadURL := fmt.Sprintf("http://%s/?key=%s", routeHost, url.QueryEscape(key))

	// The function pod and the Route may still be settling when this is
	// called right after deploy; retry until the upload is confirmed.
	var lastErr error
	for attempt := 0; attempt < 30; attempt++ {
		if attempt > 0 {
			time.Sleep(10 * time.Second)
		}
		lastErr = postUpload(uploadURL, key)
		if lastErr == nil {
			return nil
		}
	}
	return lastErr
}

func postUpload(uploadURL, key string) error {
	req, err := http.NewRequest(http.MethodPost, uploadURL,
		strings.NewReader("objectbucketsource e2e"))
	if err != nil {
		return err
	}

	client := &http.Client{Timeout: 60 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("posting to uploader %s: %w", uploadURL, err)
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return fmt.Errorf("reading uploader response from %s: %w", uploadURL, err)
	}
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("uploader %s returned status %d: %s", uploadURL, resp.StatusCode, body)
	}
	if !strings.Contains(string(body), key) {
		return fmt.Errorf("uploader %s did not confirm the upload of %s: %s", uploadURL, key, body)
	}
	return nil
}

// exposeServiceRoute exposes the given service (in the given namespace) as
// an OpenShift Route and returns the route's external host name. The Route
// is deleted along with its namespace, so no explicit cleanup is needed.
func exposeServiceRoute(namespace, serviceName string) (string, error) {
	if _, err := utils.RunCmd("oc", "expose", "svc", serviceName, "-n", namespace); err != nil {
		if !strings.Contains(err.Error(), "AlreadyExists") {
			return "", fmt.Errorf("exposing service %s/%s as a route: %w", namespace, serviceName, err)
		}
	}

	host, err := utils.RunCmd("oc", "get", "route", serviceName, "-n", namespace,
		"-o", "jsonpath={.spec.host}")
	if err != nil {
		return "", fmt.Errorf("getting route %s/%s: %w", namespace, serviceName, err)
	}
	host = strings.TrimSpace(host)
	if host == "" {
		return "", fmt.Errorf("route %s/%s has no host", namespace, serviceName)
	}
	return host, nil
}

// deployUploader creates and deploys the python http function used to upload
// test objects into the bucket claimed by the ObjectBucketClaim obcName.
// The function's env is wired to the OBC's ConfigMap (BUCKET_HOST, BUCKET_PORT,
// BUCKET_NAME) and Secret (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY) via
// func.yaml env references, so it must be deployed after the claim is bound.
// It returns the function (and service) name.
func deployUploader(namespace, obcName string) string {
	functionName := "obs-uploader-" + strings.ToLower(randString(6))

	dir, err := os.MkdirTemp("", "obs-e2e-uploader-*")
	Expect(err).NotTo(HaveOccurred())
	utils.DeferCleanupOnSuccess(os.RemoveAll, dir)

	functionDir := filepath.Join(dir, functionName)
	_, err = utils.RunFunc("create", "-l", "python", "-t", "http", functionDir)
	Expect(err).NotTo(HaveOccurred())

	Expect(os.WriteFile(filepath.Join(functionDir, "function", "func.py"),
		[]byte(uploaderFunctionSource), 0o600)).To(Succeed())
	Expect(os.WriteFile(filepath.Join(functionDir, "pyproject.toml"),
		[]byte(uploaderPyproject), 0o600)).To(Succeed())

	// Append the e2e deployment configuration to the func.yaml created by
	// `func create` (do not overwrite it).
	funcYAML := fmt.Sprintf(`
# e2e test deployment configuration
deployer: raw
deploy:
  imagePullSecret: %[1]s
run:
  envs:
    - name: BUCKET_HOST
      value: "{{ configMap:%[2]s:BUCKET_HOST }}"
    - name: BUCKET_PORT
      value: "{{ configMap:%[2]s:BUCKET_PORT }}"
    - name: BUCKET_NAME
      value: "{{ configMap:%[2]s:BUCKET_NAME }}"
    - name: AWS_ACCESS_KEY_ID
      value: "{{ secret:%[2]s:AWS_ACCESS_KEY_ID }}"
    - name: AWS_SECRET_ACCESS_KEY
      value: "{{ secret:%[2]s:AWS_SECRET_ACCESS_KEY }}"
    - name: AWS_CA_BUNDLE
      value: /var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt
`, registryPullSecretName, obcName)
	funcYAMLPath := filepath.Join(functionDir, "func.yaml")
	existing, err := os.ReadFile(funcYAMLPath)
	Expect(err).NotTo(HaveOccurred())
	Expect(os.WriteFile(funcYAMLPath,
		append(existing, []byte(funcYAML)...), 0o600)).To(Succeed())

	By(fmt.Sprintf("Deploying uploader function %s into namespace %s", functionName, namespace))
	out, err := utils.RunFuncDeploy(functionDir,
		utils.WithNamespace(namespace),
		utils.WithDeployer("raw"))
	Expect(err).NotTo(HaveOccurred(), out)
	_, _ = fmt.Fprint(GinkgoWriter, out)

	return functionName
}

// uploaderFunctionSource is the implementation of the python http function
// deployed by deployUploader. It PUTs the raw POST body (addressed by the
// "key" query parameter) to the NooBaa bucket via boto3, using the bucket
// credentials and endpoint from its environment (see deployUploader). The
// TLS CA for the NooBaa endpoint is the cluster service CA, wired through
// AWS_CA_BUNDLE.
const uploaderFunctionSource = `import json
import logging
import urllib.parse

import boto3


def new():
    return Function()


class Function:
    def __init__(self):
        self.s3 = None
        self.bucket = None

    def start(self, cfg):
        self.bucket = cfg.get("BUCKET_NAME", "")
        host = cfg.get("BUCKET_HOST", "")
        port = cfg.get("BUCKET_PORT", "443")
        endpoint = f"https://{host}:{port}" if host else None
        # boto3 reads AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY from the
        # environment automatically; AWS_CA_BUNDLE provides the TLS CA for
        # the NooBaa endpoint.
        self.s3 = boto3.client("s3", endpoint_url=endpoint)
        logging.info("S3 uploader configured (bucket=%s, endpoint=%s)",
                     self.bucket, endpoint)

    async def handle(self, scope, receive, send):
        if scope.get("method") != "POST":
            await self._send(send, 405, {"error": "POST required"})
            return

        query = scope.get("query_string", b"").decode()
        key = dict(urllib.parse.parse_qsl(query)).get("key", "")

        body = b""
        while True:
            message = await receive()
            body += message.get("body", b"")
            if not message.get("more_body", False):
                break

        if not key or not body:
            await self._send(send, 400, {"error": "missing key or body"})
            return

        self.s3.put_object(Bucket=self.bucket, Key=key, Body=body,
                           ContentType="text/plain")
        logging.info("uploaded s3://%s/%s (%d bytes)", self.bucket, key, len(body))
        await self._send(send, 200,
                         {"bucket": self.bucket, "key": key, "bytes": len(body)})

    @staticmethod
    async def _send(send, status, payload):
        data = json.dumps(payload).encode()
        await send({"type": "http.response.start", "status": status,
                    "headers": [[b"content-type", b"application/json"]]})
        await send({"type": "http.response.body", "body": data})

    def alive(self):
        return True, "Alive"

    def ready(self):
        return True, "Ready"
`

// uploaderPyproject is the pyproject.toml of the uploader function: the
// python http template's file with the boto3 dependency added.
const uploaderPyproject = `[project]
name = "function"
description = ""
version = "0.1.0"
requires-python = ">=3.10"
readme = "README.md"
license = "MIT"
dependencies = [
  "boto3",
  "httpx",
  "pytest",
  "pytest-asyncio"
]
authors = [
  { name="Your Name", email="you@example.com"},
]

[build-system]
requires = ["hatchling"]
build-backend = "hatchling.build"

[tool.pytest.ini_options]
asyncio_mode = "strict"
asyncio_default_fixture_loop_scope = "function"
`

// createKafkaTopic creates a Strimzi KafkaTopic on the e2e Kafka cluster.
func createKafkaTopic(name string) error {
	manifest := fmt.Sprintf(`apiVersion: kafka.strimzi.io/v1
kind: KafkaTopic
metadata:
  name: %[1]s
  namespace: %[2]s
  labels:
    strimzi.io/cluster: %[3]s
spec:
  partitions: 3
  replicas: 3
  config:
    retention.ms: 86400000
`, name, kafkaNamespace, kafkaClusterName)

	if _, err := applyKubectlManifest(manifest); err != nil {
		return fmt.Errorf("creating KafkaTopic %s: %w", name, err)
	}
	return nil
}

// deleteKafkaTopic deletes a Strimzi KafkaTopic created by createKafkaTopic.
func deleteKafkaTopic(name string) error {
	if _, err := deleteKubectl("kafkatopic", name, kafkaNamespace); err != nil {
		return fmt.Errorf("deleting KafkaTopic %s: %w", name, err)
	}
	return nil
}

// createKafkaUser creates a Strimzi KafkaUser with SCRAM-SHA-512
// authentication and ACLs allowing it to consume the given topic within the
// given consumer group.
func createKafkaUser(name, topic, consumerGroup string) error {
	manifest := fmt.Sprintf(`apiVersion: kafka.strimzi.io/v1
kind: KafkaUser
metadata:
  name: %[1]s
  namespace: %[2]s
  labels:
    strimzi.io/cluster: %[3]s
spec:
  authentication:
    type: scram-sha-512
  authorization:
    type: simple
    acls:
      - resource:
          type: topic
          name: %[4]s
          patternType: literal
        operations: [Read, Describe]
        host: "*"
      - resource:
          type: group
          name: %[5]s
          patternType: literal
        operations: [Read]
        host: "*"
`, name, kafkaNamespace, kafkaClusterName, topic, consumerGroup)

	if _, err := applyKubectlManifest(manifest); err != nil {
		return fmt.Errorf("creating KafkaUser %s: %w", name, err)
	}
	return nil
}

// deleteKafkaUser deletes a Strimzi KafkaUser created by createKafkaUser.
func deleteKafkaUser(name string) error {
	if _, err := deleteKubectl("kafkauser", name, kafkaNamespace); err != nil {
		return fmt.Errorf("deleting KafkaUser %s: %w", name, err)
	}
	return nil
}

// waitForKafkaTopicReady waits until the given KafkaTopic is ready.
func waitForKafkaTopicReady(name string) error {
	if _, err := utils.RunCmd("kubectl", "wait", "--for=condition=Ready",
		"kafkatopic/"+name, "-n", kafkaNamespace, "--timeout=600s"); err != nil {
		return fmt.Errorf("waiting for KafkaTopic %s: %w", name, err)
	}
	return nil
}

// waitForKafkaUserReady waits until the given KafkaUser is ready and its
// secret has been created.
func waitForKafkaUserReady(name string) error {
	if _, err := utils.RunCmd("kubectl", "wait", "--for=condition=Ready",
		"kafkauser/"+name, "-n", kafkaNamespace, "--timeout=600s"); err != nil {
		return fmt.Errorf("waiting for KafkaUser %s: %w", name, err)
	}
	return nil
}

// copyKafkaUserSecret copies the credentials of the given Strimzi KafkaUser
// into a secret named secretName in the target namespace, using the keys
// expected by the func Kafka runtime secret references ("user" and
// "password"). Strimzi only stores the password in the user's secret; the
// username equals the KafkaUser's name.
func copyKafkaUserSecret(kafkaUser, targetNamespace, secretName string) error {
	passwordB64, err := utils.RunCmd("kubectl", "get", "secret", kafkaUser,
		"-n", kafkaNamespace, "-o", "jsonpath={.data.password}")
	if err != nil {
		return fmt.Errorf("getting KafkaUser secret for %s: %w", kafkaUser, err)
	}
	password, err := base64Decode(strings.TrimSpace(passwordB64))
	if err != nil {
		return fmt.Errorf("decoding KafkaUser secret for %s: %w", kafkaUser, err)
	}

	// The password is passed via a temp file so it never appears in the
	// logged command line (utils.Run prints "running: <command>").
	passwordFile, err := os.CreateTemp("", "kafka-user-*.pass")
	if err != nil {
		return fmt.Errorf("creating temp password file: %w", err)
	}
	defer os.Remove(passwordFile.Name())
	defer passwordFile.Close()
	if _, err := passwordFile.WriteString(password); err != nil {
		return fmt.Errorf("writing temp password file: %w", err)
	}

	if _, err := utils.RunCmd("kubectl", "create", "secret", "generic", secretName,
		"-n", targetNamespace,
		"--from-literal=user="+kafkaUser,
		"--from-file=password="+passwordFile.Name()); err != nil {
		return fmt.Errorf("creating Kafka credentials secret %s/%s: %w", targetNamespace, secretName, err)
	}
	return nil
}

// createTestNamespace creates a random test namespace and registers its
// cleanup on success.
func createTestNamespace() string {
	namespace, err := utils.GetTestNamespace()
	Expect(err).NotTo(HaveOccurred())
	utils.DeferCleanupOnSuccess(func() {
		cleanupNamespaces(namespace)
	})
	return namespace
}

// cleanupNamespaces deletes the given namespaces.
func cleanupNamespaces(namespaces ...string) {
	By("Cleaning up namespaces")
	for _, ns := range namespaces {
		_, err := utils.RunCmd("kubectl", "delete", "namespace", ns, "--ignore-not-found")
		Expect(err).NotTo(HaveOccurred())
	}
}

// applyKubectlManifest applies the given YAML manifest via
// `kubectl apply -f -`.
func applyKubectlManifest(manifest string) (string, error) {
	c := exec.Command("kubectl", "apply", "-f", "-")
	c.Stdin = strings.NewReader(manifest)
	return utils.Run(c)
}

func deleteKubectl(resource, name, namespace string) (string, error) {
	cmd := exec.Command("kubectl", "delete", resource, name, "-n", namespace, "--ignore-not-found")
	return utils.Run(cmd)
}

func randString(n int) string {
	return rand.String(n)
}

func base64Decode(s string) (string, error) {
	decoded, err := base64.StdEncoding.DecodeString(s)
	return string(decoded), err
}
