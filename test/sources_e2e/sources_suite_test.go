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

// Package sources_e2e contains the end-to-end tests for the ObjectBucketSource
// and related source kinds. Unlike test/e2e (which targets the local Kind
// cluster with Gitea), this suite targets an OpenShift cluster with OpenShift
// Data Foundation (NooBaa), the objectbucket-notifications-adapter in Kafka
// mode, and a Strimzi Kafka cluster; see CONTRIBUTING.md for prerequisites.
package sources_e2e

import (
	"context"
	"fmt"
	"os"
	"testing"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/tools/clientcmd"
	"sigs.k8s.io/controller-runtime/pkg/client"

	sourcesv1alpha1 "github.com/functions-dev/func-operator/api/sources/v1alpha1"
)

var (
	k8sClient client.Client
	ctx       context.Context
)

// operatorNamespace is the namespace the func-operator and the
// objectbucket-notifications-adapter run in: set E2E_OPERATOR_NAMESPACE when
// they are not installed via `make deploy` (func-operator-system).
var operatorNamespace = operatorNamespaceFromEnv()

func operatorNamespaceFromEnv() string {
	if ns := os.Getenv("E2E_OPERATOR_NAMESPACE"); ns != "" {
		return ns
	}
	return "func-operator-system"
}

// TestSourcesE2E runs the end-to-end test suite for the source kinds. It
// executes against the cluster the current kubeconfig points at, which must
// have the operator, the objectbucket-notifications-adapter (in Kafka mode),
// NooBaa and Strimzi Kafka installed (see hack/noobaa-kafka-connection-setup.sh
// and CONTRIBUTING.md).
func TestSourcesE2E(t *testing.T) {
	RegisterFailHandler(Fail)
	_, _ = fmt.Fprintf(GinkgoWriter, "Starting func-operator sources integration test suite\n")
	RunSpecs(t, "sources e2e suite")
}

var _ = BeforeSuite(func() {
	ctx = context.Background()

	// Set global timeout for Eventually assertions
	// Must be set here (not in Describe blocks) to avoid race conditions in parallel execution
	SetDefaultEventuallyTimeout(10 * time.Minute)
	SetDefaultEventuallyPollingInterval(1 * time.Second)

	// Register the ObjectBucketSource API scheme
	err := sourcesv1alpha1.AddToScheme(scheme.Scheme)
	Expect(err).NotTo(HaveOccurred())

	// Load kubeconfig and create client
	loadingRules := clientcmd.NewDefaultClientConfigLoadingRules()
	configOverrides := &clientcmd.ConfigOverrides{}
	kubeConfig := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(loadingRules, configOverrides)

	cfg, err := kubeConfig.ClientConfig()
	Expect(err).NotTo(HaveOccurred())

	k8sClient, err = client.New(cfg, client.Options{Scheme: scheme.Scheme})
	Expect(err).NotTo(HaveOccurred())
	Expect(k8sClient).NotTo(BeNil())
})
