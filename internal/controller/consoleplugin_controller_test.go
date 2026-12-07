/*
Copyright 2025.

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

package controller

import (
	"context"
	"strconv"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	appsv1 "k8s.io/api/apps/v1"
	v1 "k8s.io/api/core/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/intstr"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"
)

var _ = Describe("ConsolePlugin Controller", func() {
	const (
		operatorNamespace = "test-consoleplugin-ns"
		testImage         = "quay.io/test/faas-console-plugin:latest"
		testAPIServerURL  = "https://api.test-cluster.example.com:6443"
		testClusterID     = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
		testBinarySource  = "https://example.com/func-linux-amd64.tar.gz"
		testBinarySubpath = "func"
	)

	var (
		reconciler *ConsolePluginReconciler
		ctx        context.Context
	)

	BeforeEach(func() {
		ctx = context.Background()

		ns := &v1.Namespace{
			ObjectMeta: metav1.ObjectMeta{Name: operatorNamespace},
		}
		err := k8sClient.Create(ctx, ns)
		if err != nil && !apierrors.IsAlreadyExists(err) {
			Expect(err).NotTo(HaveOccurred())
		}

		reconciler = &ConsolePluginReconciler{
			Client:             k8sClient,
			OperatorNamespace:  operatorNamespace,
			ConsolePluginImage: testImage,
			FuncBinarySource:   testBinarySource,
			FuncBinarySubpath:  testBinarySubpath,
		}

		// Create Infrastructure CR for API server URL
		infra := &unstructured.Unstructured{}
		infra.SetAPIVersion(infrastructureAPIVersion)
		infra.SetKind(infrastructureKind)
		infra.SetName(infrastructureName)
		infra.Object["status"] = map[string]interface{}{
			"apiServerURL": testAPIServerURL,
		}
		err = k8sClient.Create(ctx, infra)
		if err != nil && !apierrors.IsAlreadyExists(err) {
			Expect(err).NotTo(HaveOccurred())
		}

		// Create ClusterVersion CR for cluster ID
		cv := &unstructured.Unstructured{}
		cv.SetAPIVersion(clusterVersionAPIVersion)
		cv.SetKind(clusterVersionKind)
		cv.SetName(clusterVersionName)
		cv.Object["spec"] = map[string]interface{}{
			"clusterID": testClusterID,
		}
		err = k8sClient.Create(ctx, cv)
		if err != nil && !apierrors.IsAlreadyExists(err) {
			Expect(err).NotTo(HaveOccurred())
		}
	})

	AfterEach(func() {
		cm := &v1.ConfigMap{}
		err := k8sClient.Get(ctx, types.NamespacedName{
			Name:      controllerConfigName,
			Namespace: operatorNamespace,
		}, cm)
		if err == nil {
			_ = k8sClient.Delete(ctx, cm)
		}

		cp := &unstructured.Unstructured{}
		cp.SetAPIVersion(consolePluginAPIVersion)
		cp.SetKind(consolePluginKind)
		cp.SetName(consolePluginName)
		_ = k8sClient.Delete(ctx, cp)

		deploy := &appsv1.Deployment{}
		if k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, deploy) == nil {
			_ = k8sClient.Delete(ctx, deploy)
		}

		svc := &v1.Service{}
		if k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, svc) == nil {
			_ = k8sClient.Delete(ctx, svc)
		}

		sa := &v1.ServiceAccount{}
		if k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, sa) == nil {
			_ = k8sClient.Delete(ctx, sa)
		}
	})

	createConfigMap := func(data map[string]string) {
		cm := &v1.ConfigMap{
			ObjectMeta: metav1.ObjectMeta{
				Name:      controllerConfigName,
				Namespace: operatorNamespace,
			},
			Data: data,
		}
		Expect(k8sClient.Create(ctx, cm)).To(Succeed())
	}

	updateConfigMap := func(mutate func(data map[string]string)) {
		cm := &v1.ConfigMap{}
		Expect(k8sClient.Get(ctx, types.NamespacedName{Name: controllerConfigName, Namespace: operatorNamespace}, cm)).To(Succeed())
		if cm.Data == nil {
			cm.Data = map[string]string{}
		}
		mutate(cm.Data)
		Expect(k8sClient.Update(ctx, cm)).To(Succeed())
	}

	getConsolePlugin := func() (*unstructured.Unstructured, error) {
		cp := &unstructured.Unstructured{}
		cp.SetAPIVersion(consolePluginAPIVersion)
		cp.SetKind(consolePluginKind)
		err := k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName}, cp)
		return cp, err
	}

	getDeployment := func() (*appsv1.Deployment, error) {
		deploy := &appsv1.Deployment{}
		err := k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, deploy)
		return deploy, err
	}

	getService := func() (*v1.Service, error) {
		svc := &v1.Service{}
		err := k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, svc)
		return svc, err
	}

	getServiceAccount := func() (*v1.ServiceAccount, error) {
		sa := &v1.ServiceAccount{}
		err := k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, sa)
		return sa, err
	}

	getRole := func() (*rbacv1.Role, error) {
		role := &rbacv1.Role{}
		err := k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, role)
		return role, err
	}

	getRoleBinding := func() (*rbacv1.RoleBinding, error) {
		rb := &rbacv1.RoleBinding{}
		err := k8sClient.Get(ctx, types.NamespacedName{Name: consolePluginName, Namespace: operatorNamespace}, rb)
		return rb, err
	}

	doReconcile := func() (reconcile.Result, error) {
		return reconciler.Reconcile(ctx, reconcile.Request{
			NamespacedName: types.NamespacedName{Name: consolePluginName},
		})
	}

	Context("isConsolePluginEnabled", func() {
		It("should return false when key is missing from configmap", func() {
			createConfigMap(map[string]string{"autoUpdateMiddleware": "true"})
			enabled, err := reconciler.isConsolePluginEnabled(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(enabled).To(BeFalse())
		})

		It("should return true when consolePluginEnabled is true", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})
			enabled, err := reconciler.isConsolePluginEnabled(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(enabled).To(BeTrue())
		})

		It("should return false when consolePluginEnabled is false", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "false"})
			enabled, err := reconciler.isConsolePluginEnabled(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(enabled).To(BeFalse())
		})

		It("should return error when configmap does not exist", func() {
			_, err := reconciler.isConsolePluginEnabled(ctx)
			Expect(err).To(HaveOccurred())
		})

		It("should return error when value is not a valid bool", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "notabool"})
			_, err := reconciler.isConsolePluginEnabled(ctx)
			Expect(err).To(HaveOccurred())
		})
	})

	Context("getAPIServerURL", func() {
		It("should return the API server URL from Infrastructure CR", func() {
			url, err := reconciler.getAPIServerURL(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(url).To(Equal(testAPIServerURL))
		})
	})

	Context("getClusterID", func() {
		It("should return the cluster ID from ClusterVersion CR", func() {
			id, err := reconciler.getClusterID(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(id).To(Equal(testClusterID))
		})
	})

	Context("getGHApiURL", func() {
		It("should return ghApiUrl from ConfigMap when set", func() {
			createConfigMap(map[string]string{
				consolePluginConfigKey: "true",
				"ghApiUrl":             "https://github.example.com/api/v3",
			})
			url := reconciler.getGHApiURL(ctx)
			Expect(url).To(Equal("https://github.example.com/api/v3"))
		})

		It("should fall back to GH_API_URL env var when not in ConfigMap", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})
			GinkgoT().Setenv("GH_API_URL", "https://env-gh.example.com/api")
			url := reconciler.getGHApiURL(ctx)
			Expect(url).To(Equal("https://env-gh.example.com/api"))
		})

		It("should return empty string when not in ConfigMap and env var is unset", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})
			GinkgoT().Setenv("GH_API_URL", "")
			url := reconciler.getGHApiURL(ctx)
			Expect(url).To(BeEmpty())
		})

		It("should return empty string when ConfigMap does not exist", func() {
			GinkgoT().Setenv("GH_API_URL", "")
			url := reconciler.getGHApiURL(ctx)
			Expect(url).To(BeEmpty())
		})
	})

	Context("getWorkflowPollingInterval", func() {
		It("should return empty string when key is missing from configmap", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})
			interval, err := reconciler.getWorkflowPollingInterval(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(interval).To(BeEmpty())
		})

		It("should return empty string when value is empty", func() {
			createConfigMap(map[string]string{
				consolePluginConfigKey:           "true",
				workflowPollingIntervalConfigKey: "",
			})
			interval, err := reconciler.getWorkflowPollingInterval(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(interval).To(BeEmpty())
		})

		DescribeTable("should return a positive duration verbatim", func(value string) {
			createConfigMap(map[string]string{
				consolePluginConfigKey:           "true",
				workflowPollingIntervalConfigKey: value,
			})
			interval, err := reconciler.getWorkflowPollingInterval(ctx)
			Expect(err).NotTo(HaveOccurred())
			Expect(interval).To(Equal(value))
		},
			Entry("seconds", "10s"),
			Entry("seconds beyond a minute, not normalized", "90s"),
			Entry("minutes and seconds", "1m30s"),
			Entry("milliseconds", "500ms"),
		)

		DescribeTable("should return an error for a malformed, zero, or negative value", func(value string) {
			createConfigMap(map[string]string{
				consolePluginConfigKey:           "true",
				workflowPollingIntervalConfigKey: value,
			})
			_, err := reconciler.getWorkflowPollingInterval(ctx)
			Expect(err).To(MatchError(And(
				ContainSubstring(workflowPollingIntervalConfigKey),
				ContainSubstring(strconv.Quote(value)),
				ContainSubstring("must be a positive duration"),
			)))
		},
			Entry("malformed", "abc"),
			Entry("missing unit", "10"),
			Entry("days are not supported", "1d"),
			Entry("zero", "0s"),
			Entry("negative", "-1s"),
		)

		It("should return error when configmap does not exist", func() {
			_, err := reconciler.getWorkflowPollingInterval(ctx)
			Expect(err).To(HaveOccurred())
		})
	})

	Context("buildConsolePlugin", func() {
		It("should build a ConsolePlugin with correct structure", func() {
			cp := reconciler.buildConsolePlugin()
			Expect(cp.GetAPIVersion()).To(Equal(consolePluginAPIVersion))
			Expect(cp.GetKind()).To(Equal(consolePluginKind))
			Expect(cp.GetName()).To(Equal(consolePluginName))

			labels := cp.GetLabels()
			Expect(labels["app"]).To(Equal(consolePluginName))
			Expect(labels["app.kubernetes.io/managed-by"]).To(Equal("func-operator"))

			spec, ok := cp.Object["spec"].(map[string]interface{})
			Expect(ok).To(BeTrue())

			backend, ok := spec["backend"].(map[string]interface{})
			Expect(ok).To(BeTrue())
			Expect(backend["type"]).To(Equal("Service"))

			svc, ok := backend["service"].(map[string]interface{})
			Expect(ok).To(BeTrue())
			Expect(svc["name"]).To(Equal(consolePluginName))
			Expect(svc["namespace"]).To(Equal(operatorNamespace))
			Expect(svc["port"]).To(Equal(consolePluginPort))
		})

		It("should include authorization UserToken in proxy", func() {
			cp := reconciler.buildConsolePlugin()
			spec, ok := cp.Object["spec"].(map[string]interface{})
			Expect(ok).To(BeTrue())

			proxy, ok := spec["proxy"].([]interface{})
			Expect(ok).To(BeTrue())
			Expect(proxy).To(HaveLen(1))

			proxyEntry, ok := proxy[0].(map[string]interface{})
			Expect(ok).To(BeTrue())
			Expect(proxyEntry["alias"]).To(Equal("backend"))
			Expect(proxyEntry["authorization"]).To(Equal("UserToken"))
		})
	})

	Context("buildDeployment", func() {
		It("should build a Deployment with the correct image and args", func() {
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, "", "")
			Expect(deploy.Name).To(Equal(consolePluginName))
			Expect(deploy.Namespace).To(Equal(operatorNamespace))
			Expect(*deploy.Spec.Replicas).To(Equal(int32(2)))

			container := deploy.Spec.Template.Spec.Containers[0]
			Expect(container.Name).To(Equal(consolePluginName))
			Expect(container.Image).To(Equal(testImage))
			Expect(container.Args).To(ContainElement("--https-port=9443"))
			Expect(container.Args).To(ContainElement("--external-api-server-url=" + testAPIServerURL))
			Expect(container.Args).To(ContainElement("--cluster-id=" + testClusterID))
			Expect(container.Args).NotTo(ContainElement(ContainSubstring("--gh-api-url")))
			Expect(container.Args).NotTo(ContainElement(ContainSubstring("--workflow-polling-interval")))

			Expect(deploy.Spec.Template.Spec.ServiceAccountName).To(Equal(consolePluginName))
			Expect(deploy.Spec.Template.Spec.Volumes[0].Secret.SecretName).To(Equal(consolePluginCertSecret))
		})

		It("should include liveness and readiness probes", func() {
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, "", "")
			container := deploy.Spec.Template.Spec.Containers[0]

			expectedPort := intstr.FromInt32(consolePluginPortInt32)

			Expect(container.LivenessProbe).NotTo(BeNil())
			Expect(container.LivenessProbe.HTTPGet).NotTo(BeNil())
			Expect(container.LivenessProbe.HTTPGet.Path).To(Equal("/healthz"))
			Expect(container.LivenessProbe.HTTPGet.Port).To(Equal(expectedPort))
			Expect(container.LivenessProbe.HTTPGet.Scheme).To(Equal(v1.URISchemeHTTPS))
			Expect(container.LivenessProbe.InitialDelaySeconds).To(Equal(int32(5)))
			Expect(container.LivenessProbe.PeriodSeconds).To(Equal(int32(10)))

			Expect(container.ReadinessProbe).NotTo(BeNil())
			Expect(container.ReadinessProbe.HTTPGet).NotTo(BeNil())
			Expect(container.ReadinessProbe.HTTPGet.Path).To(Equal("/healthz"))
			Expect(container.ReadinessProbe.HTTPGet.Port).To(Equal(expectedPort))
			Expect(container.ReadinessProbe.HTTPGet.Scheme).To(Equal(v1.URISchemeHTTPS))
			Expect(container.ReadinessProbe.InitialDelaySeconds).To(Equal(int32(5)))
			Expect(container.ReadinessProbe.PeriodSeconds).To(Equal(int32(10)))
		})

		It("should include --gh-api-url arg when ghApiURL is provided", func() {
			ghURL := "https://github.example.com/api/v3"
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, ghURL, "")
			container := deploy.Spec.Template.Spec.Containers[0]
			Expect(container.Args).To(ContainElement("--gh-api-url=" + ghURL))
		})

		It("should not include --gh-api-url arg when ghApiURL is empty", func() {
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, "", "")
			container := deploy.Spec.Template.Spec.Containers[0]
			Expect(container.Args).NotTo(ContainElement(ContainSubstring("--gh-api-url")))
		})

		It("should include --workflow-polling-interval arg when workflowPollingInterval is provided", func() {
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, "", "1m30s")
			container := deploy.Spec.Template.Spec.Containers[0]
			Expect(container.Args).To(ContainElement("--workflow-polling-interval=1m30s"))
		})

		It("should not include --workflow-polling-interval arg when workflowPollingInterval is empty", func() {
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, "", "")
			container := deploy.Spec.Template.Spec.Containers[0]
			Expect(container.Args).NotTo(ContainElement(ContainSubstring("--workflow-polling-interval")))
		})

		It("should inject FUNC_BINARY_SOURCE and FUNC_BINARY_SUBPATH env vars when both are configured", func() {
			reconciler.FuncBinarySource = "https://mirror.openshift.com/pub/cgw/serverless-functions/1.0.0/func-linux-amd64.tar.gz"
			reconciler.FuncBinarySubpath = "dist/func"
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, "", "")
			container := deploy.Spec.Template.Spec.Containers[0]
			Expect(container.Env).To(ConsistOf(
				v1.EnvVar{Name: "FUNC_BINARY_SOURCE", Value: "https://mirror.openshift.com/pub/cgw/serverless-functions/1.0.0/func-linux-amd64.tar.gz"},
				v1.EnvVar{Name: "FUNC_BINARY_SUBPATH", Value: "dist/func"},
			))
		})

		It("should inject only FUNC_BINARY_SOURCE when no subpath is configured", func() {
			reconciler.FuncBinarySource = "https://example.com/func-linux-amd64"
			reconciler.FuncBinarySubpath = ""
			deploy := reconciler.buildDeployment(testAPIServerURL, testClusterID, "", "")
			container := deploy.Spec.Template.Spec.Containers[0]
			Expect(container.Env).To(ConsistOf(
				v1.EnvVar{Name: "FUNC_BINARY_SOURCE", Value: "https://example.com/func-linux-amd64"},
			))
		})
	})

	Context("buildService", func() {
		It("should build a Service with serving-cert annotation", func() {
			svc := reconciler.buildService()
			Expect(svc.Name).To(Equal(consolePluginName))
			Expect(svc.Namespace).To(Equal(operatorNamespace))
			Expect(svc.Annotations["service.alpha.openshift.io/serving-cert-secret-name"]).To(Equal(consolePluginCertSecret))
			Expect(svc.Spec.Ports[0].Port).To(Equal(consolePluginPortInt32))
			Expect(svc.Spec.Type).To(Equal(v1.ServiceTypeClusterIP))
		})
	})

	Context("buildServiceAccount", func() {
		It("should build a ServiceAccount with correct labels", func() {
			sa := reconciler.buildServiceAccount()
			Expect(sa.Name).To(Equal(consolePluginName))
			Expect(sa.Namespace).To(Equal(operatorNamespace))
			Expect(sa.Labels["app.kubernetes.io/managed-by"]).To(Equal("func-operator"))
		})
	})

	Context("buildRole", func() {
		// The console plugin stores one Secret per OpenShift user.
		It("should allow the plugin to manage its credential Secrets", func() {
			role := reconciler.buildRole()
			Expect(role.Name).To(Equal(consolePluginName))
			Expect(role.Namespace).To(Equal(operatorNamespace))
			Expect(role.Rules).To(HaveLen(1))

			rule := role.Rules[0]
			Expect(rule.APIGroups).To(Equal([]string{""}))
			Expect(rule.Resources).To(Equal([]string{"secrets"}))
			Expect(rule.Verbs).To(ConsistOf("create", "get", "update", "delete"))
		})

		// Namespaced on purpose: credentials never leave the namespace the
		// operator installed into.
		It("should not grant anything beyond secrets", func() {
			role := reconciler.buildRole()

			for _, rule := range role.Rules {
				Expect(rule.Resources).To(ConsistOf("secrets"))
			}
		})
	})

	Context("buildRoleBinding", func() {
		It("should bind the role to the plugin ServiceAccount", func() {
			rb := reconciler.buildRoleBinding()
			Expect(rb.Name).To(Equal(consolePluginName))
			Expect(rb.Namespace).To(Equal(operatorNamespace))
			Expect(rb.RoleRef.Kind).To(Equal("Role"))
			Expect(rb.RoleRef.Name).To(Equal(consolePluginName))

			Expect(rb.Subjects).To(HaveLen(1))
			Expect(rb.Subjects[0].Kind).To(Equal(rbacv1.ServiceAccountKind))
			Expect(rb.Subjects[0].Name).To(Equal(consolePluginName))
			Expect(rb.Subjects[0].Namespace).To(Equal(operatorNamespace))
		})
	})

	Context("Reconcile", func() {
		It("should create all resources when enabled", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})

			result, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(reconcile.Result{}))

			_, err = getConsolePlugin()
			Expect(err).NotTo(HaveOccurred())

			deploy, err := getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Image).To(Equal(testImage))
			Expect(deploy.Spec.Template.Spec.Containers[0].Args).To(ContainElement("--external-api-server-url=" + testAPIServerURL))
			Expect(deploy.Spec.Template.Spec.Containers[0].Env).To(ConsistOf(
				v1.EnvVar{Name: "FUNC_BINARY_SOURCE", Value: testBinarySource},
				v1.EnvVar{Name: "FUNC_BINARY_SUBPATH", Value: testBinarySubpath},
			))

			svc, err := getService()
			Expect(err).NotTo(HaveOccurred())
			Expect(svc.Annotations["service.alpha.openshift.io/serving-cert-secret-name"]).To(Equal(consolePluginCertSecret))

			_, err = getServiceAccount()
			Expect(err).NotTo(HaveOccurred())

			_, err = getRole()
			Expect(err).NotTo(HaveOccurred())

			_, err = getRoleBinding()
			Expect(err).NotTo(HaveOccurred())
		})

		It("should delete all resources when disabled", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})

			_, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())

			cm := &v1.ConfigMap{}
			Expect(k8sClient.Get(ctx, types.NamespacedName{
				Name:      controllerConfigName,
				Namespace: operatorNamespace,
			}, cm)).To(Succeed())
			cm.Data[consolePluginConfigKey] = "false"
			Expect(k8sClient.Update(ctx, cm)).To(Succeed())

			_, err = doReconcile()
			Expect(err).NotTo(HaveOccurred())

			_, err = getConsolePlugin()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())

			_, err = getDeployment()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())

			_, err = getService()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())

			_, err = getServiceAccount()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())

			_, err = getRole()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())

			_, err = getRoleBinding()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())
		})

		It("should fail reconciliation when the plugin is enabled but no binary source is configured", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})
			reconciler.FuncBinarySource = ""

			_, err := doReconcile()
			Expect(err).To(HaveOccurred())
			Expect(err.Error()).To(ContainSubstring("FUNC_BINARY_SOURCE"))

			_, err = getDeployment()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())
		})

		It("should not fail reconciliation when the plugin is disabled and no binary source is configured", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "false"})
			reconciler.FuncBinarySource = ""

			result, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(reconcile.Result{}))
		})

		It("should not error when deleting non-existent resources", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "false"})

			result, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(reconcile.Result{}))
		})

		It("should update existing resources when reconciled again", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})

			_, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())

			_, err = doReconcile()
			Expect(err).NotTo(HaveOccurred())

			cp, err := getConsolePlugin()
			Expect(err).NotTo(HaveOccurred())
			Expect(cp.GetName()).To(Equal(consolePluginName))

			deploy, err := getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Image).To(Equal(testImage))
		})

		It("should pass --gh-api-url to deployment when ghApiUrl is in ConfigMap", func() {
			createConfigMap(map[string]string{
				consolePluginConfigKey: "true",
				"ghApiUrl":             "https://gh.example.com/api/v3",
			})

			result, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(reconcile.Result{}))

			deploy, err := getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Args).To(ContainElement("--gh-api-url=https://gh.example.com/api/v3"))
		})

		It("should not pass --gh-api-url when ghApiUrl is not set", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})
			GinkgoT().Setenv("GH_API_URL", "")

			result, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(reconcile.Result{}))

			deploy, err := getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Args).NotTo(ContainElement(ContainSubstring("--gh-api-url")))
		})

		It("should pass --workflow-polling-interval verbatim when workflowPollingInterval is in ConfigMap", func() {
			createConfigMap(map[string]string{
				consolePluginConfigKey:           "true",
				workflowPollingIntervalConfigKey: "90s",
			})

			result, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(reconcile.Result{}))

			deploy, err := getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Args).To(ContainElement("--workflow-polling-interval=90s"))
		})

		DescribeTable("should not pass --workflow-polling-interval when workflowPollingInterval is unset",
			func(data map[string]string) {
				createConfigMap(data)

				_, err := doReconcile()
				Expect(err).NotTo(HaveOccurred())

				deploy, err := getDeployment()
				Expect(err).NotTo(HaveOccurred())
				Expect(deploy.Spec.Template.Spec.Containers[0].Args).NotTo(ContainElement(ContainSubstring("--workflow-polling-interval")))
			},
			Entry("key absent", map[string]string{consolePluginConfigKey: "true"}),
			Entry("key empty", map[string]string{consolePluginConfigKey: "true", workflowPollingIntervalConfigKey: ""}),
		)

		It("should update and remove --workflow-polling-interval when workflowPollingInterval changes", func() {
			createConfigMap(map[string]string{
				consolePluginConfigKey:           "true",
				workflowPollingIntervalConfigKey: "10s",
			})
			_, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())

			updateConfigMap(func(data map[string]string) { data[workflowPollingIntervalConfigKey] = "30s" })
			_, err = doReconcile()
			Expect(err).NotTo(HaveOccurred())

			deploy, err := getDeployment()
			Expect(err).NotTo(HaveOccurred())
			args := deploy.Spec.Template.Spec.Containers[0].Args
			Expect(args).To(ContainElement("--workflow-polling-interval=30s"))
			Expect(args).NotTo(ContainElement("--workflow-polling-interval=10s"))

			updateConfigMap(func(data map[string]string) { delete(data, workflowPollingIntervalConfigKey) })
			_, err = doReconcile()
			Expect(err).NotTo(HaveOccurred())

			deploy, err = getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Args).NotTo(ContainElement(ContainSubstring("--workflow-polling-interval")))
		})

		DescribeTable("should fail without changing the Deployment when workflowPollingInterval is invalid",
			func(value string) {
				createConfigMap(map[string]string{
					consolePluginConfigKey:           "true",
					workflowPollingIntervalConfigKey: "10s",
				})
				_, err := doReconcile()
				Expect(err).NotTo(HaveOccurred())
				before, err := getDeployment()
				Expect(err).NotTo(HaveOccurred())

				updateConfigMap(func(data map[string]string) { data[workflowPollingIntervalConfigKey] = value })
				_, err = doReconcile()
				Expect(err).To(MatchError(And(
					ContainSubstring(workflowPollingIntervalConfigKey),
					ContainSubstring(strconv.Quote(value)),
				)))

				after, err := getDeployment()
				Expect(err).NotTo(HaveOccurred())
				Expect(after.ResourceVersion).To(Equal(before.ResourceVersion))
				Expect(after.Spec.Template.Spec.Containers[0].Args).To(ContainElement("--workflow-polling-interval=10s"))
			},
			Entry("malformed", "abc"),
			Entry("zero", "0s"),
			Entry("negative", "-1s"),
		)

		It("should not create plugin resources when workflowPollingInterval is invalid on first reconcile", func() {
			createConfigMap(map[string]string{
				consolePluginConfigKey:           "true",
				workflowPollingIntervalConfigKey: "-1s",
			})

			_, err := doReconcile()
			Expect(err).To(HaveOccurred())

			_, err = getDeployment()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())
			_, err = getServiceAccount()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())
		})

		It("should delete plugin resources without validating workflowPollingInterval when the console plugin is disabled", func() {
			createConfigMap(map[string]string{consolePluginConfigKey: "true"})
			_, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())

			updateConfigMap(func(data map[string]string) {
				data[consolePluginConfigKey] = "false"
				data[workflowPollingIntervalConfigKey] = "abc"
			})
			_, err = doReconcile()
			Expect(err).NotTo(HaveOccurred())

			_, err = getDeployment()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())
		})

		It("should keep the pre-existing Deployment args when the ConfigMap has no workflowPollingInterval", func() {
			GinkgoT().Setenv("GH_API_URL", "")
			createConfigMap(map[string]string{
				"autoUpdateMiddleware": "true",
				consolePluginConfigKey: "true",
				"ghApiUrl":             "https://gh.example.com/api/v3",
			})
			expectedArgs := []string{
				"--https-port=9443",
				"--external-api-server-url=" + testAPIServerURL,
				"--cluster-id=" + testClusterID,
				"--gh-api-url=https://gh.example.com/api/v3",
			}

			_, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			deploy, err := getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Args).To(Equal(expectedArgs))

			_, err = doReconcile()
			Expect(err).NotTo(HaveOccurred())
			deploy, err = getDeployment()
			Expect(err).NotTo(HaveOccurred())
			Expect(deploy.Spec.Template.Spec.Containers[0].Args).To(Equal(expectedArgs))
		})

		It("should not create resources when key is absent", func() {
			createConfigMap(map[string]string{"autoUpdateMiddleware": "true"})

			result, err := doReconcile()
			Expect(err).NotTo(HaveOccurred())
			Expect(result).To(Equal(reconcile.Result{}))

			_, err = getConsolePlugin()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())

			_, err = getDeployment()
			Expect(apierrors.IsNotFound(err)).To(BeTrue())
		})
	})
})
