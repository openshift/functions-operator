package notificationserver

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/IBM/sarama"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/util/retry"
	"sigs.k8s.io/controller-runtime/pkg/client"

	sourcesv1alpha1 "github.com/functions-dev/func-operator/api/sources/v1alpha1"
	ceDispatch "github.com/functions-dev/func-operator/internal/objectbucketsource/cloudevents"
	"github.com/functions-dev/func-operator/internal/objectbucketsource/eventmatch"
)

type notificationHandler struct {
	client        client.Client
	kafkaProducer sarama.SyncProducer
}

type notificationPayload struct {
	Records []json.RawMessage `json:"Records"`
}

type recordHeader struct {
	Event     string   `json:"Event,omitempty"`
	EventName string   `json:"eventName,omitempty"`
	Bucket    string   `json:"Bucket,omitempty"`
	S3        *s3Field `json:"s3,omitempty"`
}

type s3Field struct {
	Bucket s3Bucket `json:"bucket"`
}

type s3Bucket struct {
	Name string `json:"name"`
}

var obcGVK = schema.GroupVersionKind{
	Group:   "objectbucket.io",
	Version: "v1alpha1",
	Kind:    "ObjectBucketClaim",
}

type parsedRecord struct {
	raw    json.RawMessage
	header recordHeader
}

func (h *notificationHandler) handleNotification(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	body, err := io.ReadAll(r.Body)
	if err != nil {
		log.Error(err, "reading request body")
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}
	defer func() { _ = r.Body.Close() }()

	if err := h.processNotification(r.Context(), body); err != nil {
		log.Error(err, "processing notification")
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}

	w.WriteHeader(http.StatusOK)
}

func (h *notificationHandler) processNotification(ctx context.Context, body []byte) error {
	var payload notificationPayload
	if err := json.Unmarshal(body, &payload); err != nil {
		return fmt.Errorf("parsing notification payload: %w", err)
	}

	var dataRecords []parsedRecord
	for _, rawRecord := range payload.Records {
		var header recordHeader
		if err := json.Unmarshal(rawRecord, &header); err != nil {
			log.Error(err, "parsing record header")
			continue
		}

		if header.Event == "s3:TestEvent" {
			h.handleTestEvent(ctx, header.Bucket)
		} else if header.EventName != "" && header.S3 != nil {
			dataRecords = append(dataRecords, parsedRecord{raw: rawRecord, header: header})
		}
	}

	if len(dataRecords) > 0 {
		h.dispatchDataEvents(ctx, dataRecords)
	}

	return nil
}

func (h *notificationHandler) handleTestEvent(ctx context.Context, bucketName string) {
	sources, err := h.findSourcesForBucket(ctx, bucketName)
	if err != nil {
		log.Error(err, "finding sources for test event", "bucket", bucketName)
		return
	}

	for i := range sources {
		source := &sources[i]
		if err := retry.RetryOnConflict(retry.DefaultRetry, func() error {
			if err := h.client.Get(ctx, client.ObjectKeyFromObject(source), source); err != nil {
				return err
			}
			meta.SetStatusCondition(&source.Status.Conditions, metav1.Condition{
				Type:               sourcesv1alpha1.ConditionTestEventReceived,
				Status:             metav1.ConditionTrue,
				Reason:             "TestEventReceived",
				Message:            "Received test event from NooBaa",
				ObservedGeneration: source.Generation,
			})
			return h.client.Status().Update(ctx, source)
		}); err != nil {
			log.Error(err, "updating TestEventReceived condition", "source", source.Name, "namespace", source.Namespace)
		} else {
			log.Info("set TestEventReceived=True", "source", source.Name, "namespace", source.Namespace)
		}
	}
}

// boundBucketNameByOBC returns, for every ObjectBucketClaim in the cluster that
// is Bound and has a non-empty spec.bucketName, the mapping from the claim's
// ObjectKey to the actual bucket name. Only claims in this map are eligible to
// receive notifications: matching on the claim name instead would let anyone
// create an ObjectBucketClaim named after a bucket they do not own and steal
// events intended for the genuine owner.
func (h *notificationHandler) boundBucketNameByOBC(ctx context.Context) (map[types.NamespacedName]string, error) {
	var obcList unstructured.UnstructuredList
	obcList.SetGroupVersionKind(obcGVK.GroupVersion().WithKind("ObjectBucketClaimList"))
	if err := h.client.List(ctx, &obcList); err != nil {
		return nil, fmt.Errorf("listing ObjectBucketClaims: %w", err)
	}

	buckets := make(map[types.NamespacedName]string, len(obcList.Items))
	for _, item := range obcList.Items {
		bucketName, found, err := unstructured.NestedString(item.Object, "spec", "bucketName")
		if err != nil || !found || bucketName == "" {
			continue
		}
		phase, _, _ := unstructured.NestedString(item.Object, "status", "phase")
		if phase != "Bound" {
			continue
		}
		buckets[types.NamespacedName{Namespace: item.GetNamespace(), Name: item.GetName()}] = bucketName
	}
	return buckets, nil
}

func (h *notificationHandler) dispatchDataEvents(ctx context.Context, records []parsedRecord) {
	bucketByOBC, err := h.boundBucketNameByOBC(ctx)
	if err != nil {
		log.Error(err, "resolving bucket names for data events")
		return
	}

	var allSources sourcesv1alpha1.ObjectBucketSourceList
	if err := h.client.List(ctx, &allSources); err != nil {
		log.Error(err, "listing sources for data events")
		return
	}

	for _, source := range allSources.Items {
		obcKey := types.NamespacedName{
			Namespace: source.Namespace,
			Name:      source.Spec.ObjectBucketClaim.Name,
		}
		bucketName, bound := bucketByOBC[obcKey]
		if !bound {
			// The ObjectBucketClaim does not exist, is not Bound, or has no
			// bucket name assigned yet; do not dispatch events for it.
			continue
		}

		var matchedRecords []json.RawMessage
		for _, rec := range records {
			if rec.header.S3.Bucket.Name != bucketName {
				continue
			}
			for _, pattern := range source.Spec.Events {
				if eventmatch.MatchEvent(pattern, rec.header.EventName) {
					matchedRecords = append(matchedRecords, rec.raw)
					break
				}
			}
		}

		if len(matchedRecords) == 0 {
			continue
		}

		sinkURI := source.Spec.Sink.URI
		if strings.HasPrefix(sinkURI, "kafka:") {
			topic := strings.TrimPrefix(sinkURI, "kafka:")
			if h.kafkaProducer == nil {
				log.Error(fmt.Errorf("no kafka brokers configured"), "cannot dispatch to kafka", "topic", topic, "bucket", bucketName)
				continue
			}
			if err := ceDispatch.DispatchEventToKafka(ctx, h.kafkaProducer, topic, bucketName, matchedRecords); err != nil {
				log.Error(err, "dispatching event to kafka", "topic", topic, "bucket", bucketName)
			} else {
				log.Info("dispatched event to kafka", "topic", topic, "bucket", bucketName, "records", len(matchedRecords))
			}
		} else {
			if err := ceDispatch.DispatchEvent(ctx, sinkURI, bucketName, matchedRecords); err != nil {
				log.Error(err, "dispatching event", "target", sinkURI, "bucket", bucketName)
			} else {
				log.Info("dispatched event", "target", sinkURI, "bucket", bucketName, "records", len(matchedRecords))
			}
		}
	}
}

func (h *notificationHandler) findSourcesForBucket(ctx context.Context, bucketName string) ([]sourcesv1alpha1.ObjectBucketSource, error) {
	bucketByOBC, err := h.boundBucketNameByOBC(ctx)
	if err != nil {
		return nil, err
	}

	var allSources sourcesv1alpha1.ObjectBucketSourceList
	if err := h.client.List(ctx, &allSources); err != nil {
		return nil, err
	}

	var matched []sourcesv1alpha1.ObjectBucketSource
	for _, s := range allSources.Items {
		obcKey := types.NamespacedName{
			Namespace: s.Namespace,
			Name:      s.Spec.ObjectBucketClaim.Name,
		}
		if resolved, bound := bucketByOBC[obcKey]; bound && resolved == bucketName {
			matched = append(matched, s)
		}
	}
	return matched, nil
}
