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
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	sourcesv1alpha1 "github.com/functions-dev/func-operator/api/sources/v1alpha1"
	"github.com/functions-dev/func-operator/test/utils"
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/rand"
)

// objectBucketSourceE2EEventMarker is the log marker emitted by the test
// function handler (see testHandlerSource) for every S3 object key it
// receives. The tests poll the function pod logs for
// "<marker> key=<objectKey>" to verify event delivery.
const objectBucketSourceE2EEventMarker = "OBS_E2E_EVENT"

// testHandlerSource is the Go function implementation deployed by the
// ObjectBucketSource e2e tests. It replaces the handler of a `func create -l
// go -t cloudevents` project: for every S3 notification CloudEvent it logs
// "<objectBucketSourceE2EEventMarker> key=<key> bucket=<bucket>
// event=<eventName>" for each contained record. It keeps the response
// contract of the default template so the generated function_test.go keeps
// passing.
const testHandlerSource = `package function

import (
	"encoding/json"
	"fmt"

	"github.com/cloudevents/sdk-go/v2/event"
)

// MyFunction is your function's implementation.
type MyFunction struct{}

// New constructs an instance of your function.
func New() *MyFunction {
	return &MyFunction{}
}

type s3Notification struct {
	Records []struct {
		EventName string ` + "`json:\"eventName\"`" + `
		S3        struct {
			Bucket struct {
				Name string ` + "`json:\"name\"`" + `
			} ` + "`json:\"bucket\"`" + `
			Object struct {
				Key string ` + "`json:\"key\"`" + `
			} ` + "`json:\"object\"`" + `
		} ` + "`json:\"s3\"`" + `
	} ` + "`json:\"Records\"`" + `
	// The func Kafka runtime wraps the original notification CloudEvent as
	// the data of a new one (kafkaMessageToEvent), in which case the S3
	// records are nested under "data".
	Data *struct {
		Records []struct {
			EventName string ` + "`json:\"eventName\"`" + `
			S3        struct {
				Bucket struct {
					Name string ` + "`json:\"name\"`" + `
				} ` + "`json:\"bucket\"`" + `
				Object struct {
					Key string ` + "`json:\"key\"`" + `
				} ` + "`json:\"object\"`" + `
				} ` + "`json:\"s3\"`" + `
			} ` + "`json:\"Records\"`" + `
	} ` + "`json:\"data\"`" + `
}

func (n *s3Notification) records() []struct {
	EventName string
	Key       string
	Bucket    string
} {
	if len(n.Records) == 0 && n.Data != nil {
		n.Records = n.Data.Records
	}
	records := make([]struct {
		EventName string
		Key       string
		Bucket    string
	}, 0, len(n.Records))
	for _, r := range n.Records {
		records = append(records, struct {
			EventName string
			Key       string
			Bucket    string
		}{r.EventName, r.S3.Object.Key, r.S3.Bucket.Name})
	}
	return records
}

// Handle logs every S3 object key in the received CloudEvent with an
// OBS_E2E_EVENT marker, which the e2e tests look for in the pod logs.
func (f *MyFunction) Handle(e event.Event) (*event.Event, error) {
	data := e.Data()
	var notification s3Notification
	if err := json.Unmarshal(data, &notification); err != nil {
		fmt.Printf("` + objectBucketSourceE2EEventMarker + ` error parsing event data: %v\n", err)
	}
	for _, record := range notification.records() {
		fmt.Printf("` + objectBucketSourceE2EEventMarker + ` key=%s bucket=%s event=%s\n",
			record.Key, record.Bucket, record.EventName)
	}

	ret := event.New()
	ret.SetType("function.response")
	ret.SetID("response-" + e.ID())
	ret.SetSource("function")
	if err := ret.SetData(event.ApplicationJSON, map[string]string{"message": "OK"}); err != nil {
		return nil, err
	}
	return &ret, nil
}
`

// kafkaFuncConfig captures the Kafka wiring of a test function deployed via
// the func Kafka runtime (run.kafka in func.yaml).
type kafkaFuncConfig struct {
	// Topic is the Kafka topic the function consumes.
	Topic string
	// ConsumerGroup is the function's Kafka consumer group.
	ConsumerGroup string
	// CredentialsSecret is the name of a secret (in the function namespace)
	// with "user" and "password" keys holding the SASL/SCRAM credentials.
	CredentialsSecret string
}

// createAndDeployFunction creates a Go cloudevents function in a temporary
// directory using the func CLI, replaces its handler with testHandlerSource,
// appends extra func.yaml configuration (image pull secret, and the run.kafka
// block when kafka is non-nil), and deploys it into the given namespace with
// `func deploy`. It returns the function name.
//
// The raw deployer is used so the function pods stay running (no
// scale-to-zero), which keeps their logs available for verification.
func createAndDeployFunction(namespace string, kafka *kafkaFuncConfig) string {
	functionName := "obs-fn-" + strings.ToLower(rand.String(6))

	dir, err := os.MkdirTemp("", "obs-e2e-*")
	Expect(err).NotTo(HaveOccurred())
	utils.DeferCleanupOnSuccess(os.RemoveAll, dir)

	functionDir := filepath.Join(dir, functionName)
	_, err = utils.RunFunc("create", "-l", "go", "-t", "cloudevents", functionDir)
	Expect(err).NotTo(HaveOccurred())

	handler := []byte(testHandlerSource)
	Expect(os.WriteFile(filepath.Join(functionDir, "function.go"), handler, 0o600)).To(Succeed())

	// Append the e2e deployment configuration to the func.yaml created by
	// `func create` (do not overwrite it).
	funcYAMLPath := filepath.Join(functionDir, "func.yaml")
	existing, err := os.ReadFile(funcYAMLPath)
	Expect(err).NotTo(HaveOccurred())

	var funcYAML strings.Builder
	funcYAML.Write(existing)
	funcYAML.WriteString("\n# e2e test deployment configuration\n")
	fmt.Fprintf(&funcYAML, "deploy:\n  imagePullSecret: %s\n", registryPullSecretName)
	if kafka != nil {
		funcYAML.WriteString(`
deployer: raw
scale:
  min: 1
  max: 1
run:
  kafka:
    brokers: "` + kafkaBootstrapServers + `"
    topic: "` + kafka.Topic + `"
    consumerGroup: "` + kafka.ConsumerGroup + `"
    securityProtocol: "SASL_PLAINTEXT"
    sasl:
      mechanism: "SCRAM-SHA-512"
      user: "{{ secret:` + kafka.CredentialsSecret + `:user }}"
      password: "{{ secret:` + kafka.CredentialsSecret + `:password }}"
`)
	}
	Expect(os.WriteFile(funcYAMLPath, []byte(funcYAML.String()), 0o600)).To(Succeed())

	By(fmt.Sprintf("Deploying function %s into namespace %s", functionName, namespace))
	out, err := utils.RunFuncDeploy(functionDir,
		utils.WithNamespace(namespace),
		utils.WithDeployer("raw"))
	Expect(err).NotTo(HaveOccurred(), out)
	_, _ = fmt.Fprint(GinkgoWriter, out)

	return functionName
}

// createObjectBucketSource creates an ObjectBucketSource for the given OBC
// and sink URI, registering cleanup, and returns its name.
func createObjectBucketSource(namespace, obcName, sinkURI string) string {
	source := &sourcesv1alpha1.ObjectBucketSource{
		ObjectMeta: metav1.ObjectMeta{
			GenerateName: "obs-e2e-source-",
			Namespace:    namespace,
		},
		Spec: sourcesv1alpha1.ObjectBucketSourceSpec{
			ObjectBucketClaim: sourcesv1alpha1.OBCReference{
				Name: obcName,
			},
			Events: []string{"s3:ObjectCreated:*"},
			Sink: sourcesv1alpha1.SinkSpec{
				URI: sinkURI,
			},
		},
	}
	Expect(k8sClient.Create(ctx, source)).To(Succeed())

	utils.DeferCleanupOnSuccess(func() {
		_ = k8sClient.Delete(context.Background(), source)
	})

	return source.Name
}

// objectBucketSourceConditionTrue returns a Gomega function asserting that
// the ObjectBucketSource has the given condition with status True.
func objectBucketSourceConditionTrue(name, namespace, conditionType string) func(g Gomega) {
	return func(g Gomega) {
		source := &sourcesv1alpha1.ObjectBucketSource{}
		err := k8sClient.Get(ctx, types.NamespacedName{Name: name, Namespace: namespace}, source)
		g.Expect(err).NotTo(HaveOccurred())

		for _, cond := range source.Status.Conditions {
			if cond.Type == conditionType {
				g.Expect(cond.Status).To(Equal(metav1.ConditionTrue),
					"condition %s: %s", conditionType, cond.Message)
				return
			}
		}
		g.Expect(false).To(BeTrue(), conditionType+" condition not found")
	}
}

// functionLogsContain returns a Gomega function asserting that the logs of
// the function's user container contain the given substring.
func functionLogsContain(namespace, functionName, substring string) func(g Gomega) {
	return func(g Gomega) {
		logs, err := utils.RunCmd("kubectl", "logs",
			"deployment/"+functionName, "-n", namespace, "-c", "user-container")
		g.Expect(err).NotTo(HaveOccurred())
		g.Expect(logs).To(ContainSubstring(substring))
	}
}

// waitForObjectBucketSourceReady waits for all conditions that must hold
// before the bucket actually delivers notifications to the sink: the OBC
// credentials are available, the bucket notification is configured, and the
// adapter has received NooBaa's test event through the Kafka notification
// topic.
func waitForObjectBucketSourceReady(name, namespace string) {
	Eventually(objectBucketSourceConditionTrue(name, namespace,
		sourcesv1alpha1.ConditionOBCCredentialsAvailable)).Should(Succeed())
	Eventually(objectBucketSourceConditionTrue(name, namespace,
		sourcesv1alpha1.ConditionBucketNotificationSet)).Should(Succeed())
	Eventually(objectBucketSourceConditionTrue(name, namespace,
		sourcesv1alpha1.ConditionTestEventReceived)).Should(Succeed())
}

// logObjectBucketSourceFailure dumps the ObjectBucketSource and the
// controller/adapter logs when the current spec fails.
func logObjectBucketSourceFailure(sourceName, sourceNamespace string) {
	specReport := CurrentSpecReport()
	if !specReport.Failed() {
		return
	}

	By("Fetching ObjectBucketSource on failure")
	if sourceName != "" {
		out, err := utils.RunCmd("kubectl", "get", "objectbucketsource", sourceName,
			"-n", sourceNamespace, "-o", "yaml")
		if err == nil {
			_, _ = fmt.Fprintf(GinkgoWriter, "ObjectBucketSource:\n%s", out)
		}
	}

	for _, deployment := range []string{
		"func-operator-controller-manager",
		"objectbucket-notifications-adapter-manager",
	} {
		out, err := utils.RunCmd("kubectl", "logs", "deployment/"+deployment,
			"-n", operatorNamespace, "--tail", "50")
		if err == nil {
			_, _ = fmt.Fprintf(GinkgoWriter, "%s logs:\n%s", deployment, out)
		}
	}
}

var _ = Describe("ObjectBucketSource", func() {
	var functionNamespace string

	BeforeEach(func() {
		// Ensure func deploy has a registry to push to (no-op when REGISTRY is
		// pre-configured, e.g. the local Kind registry).
		Expect(setupFunctionRegistry()).To(Succeed())

		functionNamespace = createTestNamespace()

		// Let function pods pull the images pushed by the tests.
		Expect(createRegistryPullSecret(functionNamespace)).To(Succeed())
	})

	Context("with an http/cloudevents function as sink", func() {
		It("should dispatch bucket events to the function", func() {
			functionName := createAndDeployFunction(functionNamespace, nil)

			obcName := functionName + "-bucket"
			Expect(createObjectBucketClaim(functionNamespace, obcName)).To(Succeed())
			utils.DeferCleanupOnSuccess(func() {
				Expect(deleteObjectBucketClaim(functionNamespace, obcName)).To(Succeed())
			})
			Expect(waitForObjectBucketClaim(functionNamespace, obcName)).To(Succeed())

			// Uploads happen through the uploader function, exposed
			// externally via an OpenShift Route.
			uploaderName := deployUploader(functionNamespace, obcName)
			uploaderHost, err := exposeServiceRoute(functionNamespace, uploaderName)
			Expect(err).NotTo(HaveOccurred())

			sinkURI := fmt.Sprintf("http://%s.%s.svc.cluster.local:80",
				functionName, functionNamespace)
			sourceName := createObjectBucketSource(functionNamespace, obcName, sinkURI)
			DeferCleanup(logObjectBucketSourceFailure, sourceName, functionNamespace)

			waitForObjectBucketSourceReady(sourceName, functionNamespace)

			By("Uploading an object to the bucket")
			objectKey := fmt.Sprintf("e2e-object-%s.txt", rand.String(8))
			Expect(uploadObjectToBucket(uploaderHost, objectKey)).To(Succeed())

			By("Waiting for the function to receive the notification")
			Eventually(functionLogsContain(functionNamespace, functionName,
				fmt.Sprintf("%s key=%s", objectBucketSourceE2EEventMarker, objectKey))).
				WithTimeout(5 * time.Minute).Should(Succeed())
		})
	})

	Context("with a kafka function as sink", func() {
		It("should dispatch bucket events to the kafka topic consumed by the function", func() {
			suffix := strings.ToLower(rand.String(6))
			topic := "obs-e2e-topic-" + suffix
			kafkaUser := "obs-e2e-user-" + suffix
			consumerGroup := "obs-e2e-group-" + suffix

			Expect(createKafkaTopic(topic)).To(Succeed())
			utils.DeferCleanupOnSuccess(func() {
				Expect(deleteKafkaTopic(topic)).To(Succeed())
			})
			Expect(createKafkaUser(kafkaUser, topic, consumerGroup)).To(Succeed())
			utils.DeferCleanupOnSuccess(func() {
				Expect(deleteKafkaUser(kafkaUser)).To(Succeed())
			})
			Expect(waitForKafkaTopicReady(topic)).To(Succeed())
			Expect(waitForKafkaUserReady(kafkaUser)).To(Succeed())

			// The func Kafka runtime reads the SASL credentials from a secret
			// in the function namespace.
			Expect(copyKafkaUserSecret(kafkaUser, functionNamespace, kafkaUser)).To(Succeed())

			functionName := createAndDeployFunction(functionNamespace, &kafkaFuncConfig{
				Topic:             topic,
				ConsumerGroup:     consumerGroup,
				CredentialsSecret: kafkaUser,
			})

			obcName := functionName + "-bucket"
			Expect(createObjectBucketClaim(functionNamespace, obcName)).To(Succeed())
			utils.DeferCleanupOnSuccess(func() {
				Expect(deleteObjectBucketClaim(functionNamespace, obcName)).To(Succeed())
			})
			Expect(waitForObjectBucketClaim(functionNamespace, obcName)).To(Succeed())

			// Uploads happen through the uploader function, exposed
			// externally via an OpenShift Route.
			uploaderName := deployUploader(functionNamespace, obcName)
			uploaderHost, err := exposeServiceRoute(functionNamespace, uploaderName)
			Expect(err).NotTo(HaveOccurred())

			sourceName := createObjectBucketSource(functionNamespace, obcName, "kafka:"+topic)
			DeferCleanup(logObjectBucketSourceFailure, sourceName, functionNamespace)

			waitForObjectBucketSourceReady(sourceName, functionNamespace)

			By("Uploading an object to the bucket")
			objectKey := fmt.Sprintf("e2e-object-%s.txt", rand.String(8))
			Expect(uploadObjectToBucket(uploaderHost, objectKey)).To(Succeed())

			By("Waiting for the kafka function to receive the notification")
			Eventually(functionLogsContain(functionNamespace, functionName,
				fmt.Sprintf("%s key=%s", objectBucketSourceE2EEventMarker, objectKey))).
				WithTimeout(5 * time.Minute).Should(Succeed())
		})
	})
})
