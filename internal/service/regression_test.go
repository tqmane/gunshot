package service

import (
	"app/backend"
	"app/generated"
	"context"
	"crypto/sha1"
	"crypto/x509"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"google.golang.org/protobuf/proto"
)

func TestFailedJobCanBeReimported(t *testing.T) {
	e := newEngine(t, nil)
	first := importTest(t, e, "original")
	first.State = "failed"
	first.Error = "upload_failed_check_account_and_network"
	if err := e.save(); err != nil {
		t.Fatal(err)
	}
	reimported := importTest(t, e, "original")
	if reimported.ID == first.ID || reimported.State != "pending" {
		t.Fatalf("re-import of failed job was cancelled as duplicate: id=%s state=%s", reimported.ID, reimported.State)
	}
}

func TestStoppedEngineRejectsRequests(t *testing.T) {
	e := newEngine(t, nil)
	e.Close()
	var reply struct {
		OK bool `json:"ok"`
	}
	if err := json.Unmarshal(e.HandleJSON([]byte(`{"op":"ping"}`), "settings"), &reply); err != nil || reply.OK {
		t.Fatal("closed engine accepted request")
	}
}

func TestInitializeClosesEngineOnLoadConfigFailure(t *testing.T) {
	root := t.TempDir()
	// Make credentials.json a directory so backend.LoadConfig fails after Open succeeds.
	if err := os.MkdirAll(filepath.Join(root, "credentials.json"), 0700); err != nil {
		t.Fatal(err)
	}
	e, err := Initialize(root)
	if err == nil || e != nil {
		t.Fatal("Initialize succeeded with unreadable credentials.json directory")
	}
}

func TestFailedNativeAccountConnectPreservesExistingBearerAndDoesNotBlockQueries(t *testing.T) {
	e := relayEngine(t, nil)
	blockValidation := make(chan struct{})
	releaseValidation := make(chan struct{})
	var mu sync.Mutex
	failNext := false

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		shouldFail := failNext
		mu.Unlock()
		if shouldFail {
			close(blockValidation)
			<-releaseValidation
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		if r.Header.Get("Authorization") != "Bearer valid-bearer-a" {
			t.Error("unexpected bearer")
		}
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()

	previous := http.DefaultTransport
	transport := previous.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	transport.TLSClientConfig.ServerName = "127.0.0.1"
	transport.TLSClientConfig.RootCAs = x509.NewCertPool()
	transport.TLSClientConfig.RootCAs.AddCert(server.Certificate())
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	http.DefaultTransport = transport
	defer func() { http.DefaultTransport = previous; transport.CloseIdleConnections() }()

	relayRequest(t, e, "googlephotos", Request{Op: "account_native", Account: "a@example.com", NativeID: "id-a", Secret: "valid-bearer-a"}, true)

	mu.Lock()
	failNext = true
	mu.Unlock()

	done := make(chan struct{})
	go func() {
		defer close(done)
		relayRequest(t, e, "googlephotos", Request{Op: "account_native", Account: "b@example.com", NativeID: "id-b", Secret: "invalid-bearer-b"}, false)
	}()

	select {
	case <-blockValidation:
	case <-time.After(3 * time.Second):
		t.Fatal("account_native did not reach validation")
	}

	// While account_native is blocked in network/SSO validation, HandleJSON queries must not deadlock.
	queryDone := make(chan struct{})
	go func() {
		defer close(queryDone)
		var reply struct{ OK bool }
		if err := json.Unmarshal(e.HandleJSON([]byte(`{"op":"options"}`), "settings"), &reply); err != nil || !reply.OK {
			t.Error("options query failed during account_native")
		}
	}()
	select {
	case <-queryDone:
	case <-time.After(1 * time.Second):
		t.Fatal("Engine.mu held across account_native validation (main-thread deadlock risk)")
	}

	close(releaseValidation)
	<-done

	if tok, err := e.nativeRelay.get("id-a"); err != nil || tok != "valid-bearer-a" {
		t.Fatalf("failed connect for another account wiped existing bearer: tok=%q err=%v", tok, err)
	}
	_ = backend.GunshotNativeAccountID("a@example.com")
}

func TestRAWJPEGRetrySkipsAlreadyCommittedFirstPhoto(t *testing.T) {
	var mu sync.Mutex
	var committed []string
	pauseOnDNG := true
	dngPutting := make(chan struct{})

	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var reply proto.Message
		switch {
		case strings.HasSuffix(r.URL.Path, "/5084965799730810217"):
			reply = &generated.RemoteMatches{}
		case r.Method == http.MethodPost && r.URL.Path == "/data/upload/uploadmedia/interactive":
			w.Header().Set("X-GUploader-UploadID", "fixture-upload")
			reply = &generated.CommitToken{}
		case r.Method == http.MethodPut:
			mu.Lock()
			pause := len(body) == 17 && pauseOnDNG
			if pause {
				pauseOnDNG = false
			}
			mu.Unlock()
			if pause {
				close(dngPutting)
				<-r.Context().Done()
				return
			}
			hash := sha1.Sum(body)
			reply = &generated.CommitToken{Field1: 2, Field2: hash[:]}
		case strings.HasSuffix(r.URL.Path, "/16538846908252377752"):
			var commit generated.CommitUpload
			if err := proto.Unmarshal(body, &commit); err != nil {
				t.Error(err)
			}
			name := commit.GetField1().GetFileName()
			mu.Lock()
			committed = append(committed, name)
			mu.Unlock()
			reply = &generated.CreateMediaItemsResponse{
				Item: []*generated.CreateMediaItemResponseItem{
					{ResultItem: &generated.CreateMediaItemResult{MediaKey: name + "-key"}},
				},
			}
		default:
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		data, _ := proto.Marshal(reply)
		_, _ = w.Write(data)
	}))
	defer server.Close()

	previous := http.DefaultTransport
	transport := previous.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.TLSClientConfig = server.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	transport.TLSClientConfig.ServerName = "127.0.0.1"
	transport.TLSClientConfig.RootCAs = x509.NewCertPool()
	transport.TLSClientConfig.RootCAs.AddCert(server.Certificate())
	transport.DialContext = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
	}
	http.DefaultTransport = transport
	defer func() { http.DefaultTransport = previous; transport.CloseIdleConnections() }()

	e := relayEngine(t, upload)
	relayRequest(t, e, "googlephotos", Request{Op: "account_native", Account: "a@example.com", NativeID: "id-a", Secret: "valid-bearer"}, true)

	// Import a 2-resource RAW+JPEG job.
	res := []Resource{{Name: "preview.JPG", Size: 11}, {Name: "original.DNG", Size: 17}}
	v, err := e.begin(Request{Account: "a@example.com", Quality: "original", Resources: res}, "googlephotos")
	if err != nil {
		t.Fatal(err)
	}
	j := e.find(v.(map[string]any)["id"].(string))
	if err := e.appendChunk(j, Request{Index: 0, Offset: 0, Data: []byte(strings.Repeat("j", 11))}); err != nil {
		t.Fatal(err)
	}
	if err := e.appendChunk(j, Request{Index: 1, Offset: 0, Data: []byte(strings.Repeat("r", 17))}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.seal(j); err != nil {
		t.Fatal(err)
	}

	e.HandleJSON([]byte(`{"op":"conditions","online":true,"wifi":true}`), "daemon")
	e.Tick()
	select {
	case <-dngPutting:
	case <-time.After(3 * time.Second):
		t.Fatal("did not reach DNG upload")
	}
	// Simulate network/background interruption after preview.JPG committed.
	e.HandleJSON([]byte(`{"op":"conditions","online":false,"wifi":true}`), "daemon")
	waitIdle(t, e)

	if j.State != "pending" || j.CompletedResources != 1 || j.MediaKey != "preview.JPG-key" {
		t.Fatalf("expected retryable pending state after first file commit, got state=%s completed=%d key=%s err=%s",
			j.State, j.CompletedResources, j.MediaKey, j.Error)
	}

	// Reopen from disk to prove CompletedResources=1 survives restart too, then retry DNG only.
	reopened, err := Open(e.root, upload)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	reopened.EnableNativeRelay()
	relayRequest(t, reopened, "googlephotos", Request{Op: "native_bearer", Account: "a@example.com", NativeID: "id-a", Secret: "valid-bearer"}, true)

	rj := reopened.find(j.ID)
	rj.Next = 0
	reopened.HandleJSON([]byte(`{"op":"conditions","online":true,"wifi":true}`), "daemon")
	reopened.Tick()
	waitIdle(t, reopened)

	if rj.State != "completed" || rj.MediaKey != "preview.JPG-key" || rj.Uploaded != 28 || rj.CompletedResources != 2 {
		t.Fatalf("expected completed RAW+JPEG job with primary key preserved, got %+v", rj)
	}
	mu.Lock()
	defer mu.Unlock()
	if got := strings.Join(committed, ","); got != "preview.JPG,original.DNG" {
		t.Fatalf("expected each resource committed once, got %q", got)
	}
}
