package notificationserver

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	sourcesv1alpha1 "github.com/functions-dev/func-operator/api/sources/v1alpha1"
)

func obcObject(namespace, name, bucketName, phase string) *unstructured.Unstructured {
	u := &unstructured.Unstructured{Object: map[string]interface{}{
		"apiVersion": "objectbucket.io/v1alpha1",
		"kind":       "ObjectBucketClaim",
		"metadata": map[string]interface{}{
			"name":      name,
			"namespace": namespace,
		},
	}}
	if bucketName != "" {
		_ = unstructured.SetNestedField(u.Object, bucketName, "spec", "bucketName")
	}
	if phase != "" {
		_ = unstructured.SetNestedField(u.Object, phase, "status", "phase")
	}
	return u
}

func sourceObject(namespace, name, obcName, sinkURI string, events ...string) *sourcesv1alpha1.ObjectBucketSource {
	return &sourcesv1alpha1.ObjectBucketSource{
		TypeMeta: metav1.TypeMeta{
			APIVersion: "sources.functions.dev/v1alpha1",
			Kind:       "ObjectBucketSource",
		},
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: namespace,
		},
		Spec: sourcesv1alpha1.ObjectBucketSourceSpec{
			ObjectBucketClaim: sourcesv1alpha1.OBCReference{Name: obcName},
			Events:            events,
			Sink:              sourcesv1alpha1.SinkSpec{URI: sinkURI},
		},
	}
}

func s3Record(bucketName string) parsedRecord {
	const eventName = "ObjectCreated:Put"
	raw, err := json.Marshal(map[string]interface{}{
		"eventName": eventName,
		"s3": map[string]interface{}{
			"bucket": map[string]interface{}{
				"name": bucketName,
			},
		},
	})
	if err != nil {
		panic(err)
	}
	return parsedRecord{raw: raw, header: recordHeader{EventName: eventName, S3: &s3Field{Bucket: s3Bucket{Name: bucketName}}}}
}

func newTestClient(t *testing.T, objects ...client.Object) client.Client {
	t.Helper()
	scheme := runtime.NewScheme()
	if err := sourcesv1alpha1.AddToScheme(scheme); err != nil {
		t.Fatal(err)
	}
	return fake.NewClientBuilder().WithScheme(scheme).WithObjects(objects...).Build()
}

// TestDispatchDataEventsUsesResolvedBucketName verifies that events are matched
// against the OBC's actual spec.bucketName (which may differ from the claim
// name) and dispatched with that bucket name as the CloudEvent source.
func TestDispatchDataEventsUsesResolvedBucketName(t *testing.T) {
	var received []json.RawMessage
	sink := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("reading sink request body: %v", err)
		}
		received = append(received, body)
		w.WriteHeader(http.StatusOK)
	}))
	defer sink.Close()

	c := newTestClient(t,
		obcObject("ns1", "my-claim", "actual-bucket-name", "Bound"),
		sourceObject("ns1", "src1", "my-claim", sink.URL, "s3:ObjectCreated:*"),
	)

	h := &notificationHandler{client: c}
	h.dispatchDataEvents(context.Background(), []parsedRecord{s3Record("actual-bucket-name")})

	if len(received) != 1 {
		t.Fatalf("expected 1 dispatched event, got %d", len(received))
	}
	var ce map[string]any
	if err := json.Unmarshal(received[0], &ce); err != nil {
		t.Fatalf("parsing dispatched cloudevent: %v", err)
	}
	if got, ok := ce["source"].(string); !ok || got != "noobaa/actual-bucket-name" {
		t.Errorf("expected cloudevent source noobaa/actual-bucket-name, got %v", ce["source"])
	}
}

// TestDispatchDataEventsSkipsUnboundClaims verifies that no events are
// dispatched for sources whose ObjectBucketClaim is not Bound or has no
// bucket name, even if the record's bucket name equals the claim name.
func TestDispatchDataEventsSkipsUnboundClaims(t *testing.T) {
	var requests int
	sink := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		w.WriteHeader(http.StatusOK)
	}))
	defer sink.Close()

	c := newTestClient(t,
		// Pending claim whose name matches the bucket name.
		obcObject("ns1", "claim-pending", "claim-pending", "Pending"),
		sourceObject("ns1", "src-pending", "claim-pending", sink.URL, "s3:ObjectCreated:*"),

		// Bound claim with an empty bucket name.
		obcObject("ns1", "claim-empty-bucket", "", "Bound"),
		sourceObject("ns1", "src-empty-bucket", "claim-empty-bucket", sink.URL, "s3:ObjectCreated:*"),

		// Source whose OBC does not exist at all.
		sourceObject("ns1", "src-missing-obc", "no-such-claim", sink.URL, "s3:ObjectCreated:*"),
	)

	h := &notificationHandler{client: c}
	h.dispatchDataEvents(context.Background(), []parsedRecord{
		s3Record("claim-pending"),
		s3Record("claim-empty-bucket"),
		s3Record("no-such-claim"),
	})

	if requests != 0 {
		t.Errorf("expected no dispatched events, got %d", requests)
	}
}

// TestDispatchDataEventsPreventsCrossNamespaceTheft verifies that a source
// cannot receive events for a bucket owned by an identically named
// ObjectBucketClaim in another namespace.
func TestDispatchDataEventsPreventsCrossNamespaceTheft(t *testing.T) {
	var requests int
	attackerSink := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		w.WriteHeader(http.StatusOK)
	}))
	defer attackerSink.Close()

	ownerSink := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer ownerSink.Close()

	// The genuine owner: a Bound claim named "c1" in ns-owner, owning bucket "b1".
	// The attacker: a source in ns-attacker referencing a claim also named "c1",
	// which is not Bound (or would otherwise not resolve to "b1").
	c := newTestClient(t,
		obcObject("ns-owner", "c1", "b1", "Bound"),
		obcObject("ns-attacker", "c1", "b1", "Pending"),
		sourceObject("ns-owner", "owner-src", "c1", ownerSink.URL, "s3:ObjectCreated:*"),
		sourceObject("ns-attacker", "attacker-src", "c1", attackerSink.URL, "s3:ObjectCreated:*"),
	)

	h := &notificationHandler{client: c}
	h.dispatchDataEvents(context.Background(), []parsedRecord{s3Record("b1")})

	if requests != 0 {
		t.Errorf("expected no events dispatched to attacker sink, got %d", requests)
	}
}

func TestFindSourcesForBucket(t *testing.T) {
	c := newTestClient(t,
		obcObject("ns1", "claim-1", "bucket-1", "Bound"),
		obcObject("ns2", "claim-2", "bucket-2", "Pending"),
		sourceObject("ns1", "src-1", "claim-1", "http://sink1"),
		sourceObject("ns2", "src-2", "claim-2", "http://sink2"),
	)

	h := &notificationHandler{client: c}

	matched, err := h.findSourcesForBucket(context.Background(), "bucket-1")
	if err != nil {
		t.Fatal(err)
	}
	if len(matched) != 1 || matched[0].Name != "src-1" {
		t.Fatalf("expected only src-1 to match, got %+v", matched)
	}

	// A test event for bucket-2 must not match src-2: its claim is not Bound,
	// even though an event could carry the claim's bucket name.
	matched, err = h.findSourcesForBucket(context.Background(), "bucket-2")
	if err != nil {
		t.Fatal(err)
	}
	if len(matched) != 0 {
		t.Fatalf("expected no matches for pending claim, got %+v", matched)
	}
}

func TestBoundBucketNameByOBC(t *testing.T) {
	c := newTestClient(t,
		obcObject("ns1", "bound", "bucket-bound", "Bound"),
		obcObject("ns1", "pending", "bucket-pending", "Pending"),
		obcObject("ns1", "no-bucket-name", "", "Bound"),
	)

	h := &notificationHandler{client: c}
	got, err := h.boundBucketNameByOBC(context.Background())
	if err != nil {
		t.Fatal(err)
	}

	want := map[types.NamespacedName]string{
		{Namespace: "ns1", Name: "bound"}: "bucket-bound",
	}
	if len(got) != len(want) {
		t.Fatalf("expected %d entries, got %d: %+v", len(want), len(got), got)
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("key %v: expected %q, got %q", k, v, got[k])
		}
	}
}
