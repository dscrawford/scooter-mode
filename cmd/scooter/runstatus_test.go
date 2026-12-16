package main

import (
	"context"
	"strings"
	"testing"
	"time"
)

const setupStalled = "The agent session wasn't ready within 300s : the sandbox pod has not been Ready for 5m (pod Pending (ContainerCreating); FailedAttachVolume x10). Nothing was sent to the agent; the run will be retried."

func runStarted(f *fakeScooter, runID string) {
	f.emit(map[string]any{"type": "RUN_STARTED", "threadId": "c1", "runId": runID})
}

func setupTimeout(f *fakeScooter) {
	f.emit(map[string]any{"type": "RUN_ERROR", "message": setupStalled, "code": "setup_timeout"})
}

// statuses lists the scooter_run_status updates sent, as "status" or
// "status:detail".
func (tc *testClient) statuses() []string {
	tc.mu.Lock()
	defer tc.mu.Unlock()
	var out []string
	for _, u := range tc.updates {
		if u["sessionUpdate"] != "scooter_run_status" {
			continue
		}
		s := u["status"].(string)
		switch {
		case u["label"] != nil:
			s += ":" + u["label"].(string)
		case u["attempt"] != nil:
			s += ":" + u["code"].(string)
		}
		out = append(out, s)
	}
	return out
}

// prompt sends text and returns the stop reason, or the error.
func (tc *testClient) prompt(t *testing.T, text string) (string, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var res struct{ StopReason string }
	err := tc.rpc.request(ctx, "session/prompt", map[string]any{"sessionId": "c1", "prompt": []any{map[string]any{"type": "text", "text": text}}}, &res)
	return res.StopReason, err
}

func newPromptSession(t *testing.T, f *fakeScooter, url string) *testClient {
	t.Helper()
	tc := startBridge(t, url, agentOptions{})
	tc.call(t, "session/new", map[string]any{"cwd": "/tmp"}, nil)
	time.Sleep(100 * time.Millisecond) // let the follower connect
	return tc
}

func shortGrace(t *testing.T) {
	old := retryGrace
	retryGrace = 200 * time.Millisecond
	t.Cleanup(func() { retryGrace = old })
}

func TestStalledSetupRetriesInTheSameTurn(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = func(f *fakeScooter, text string) {
		runStarted(f, "r1")
		setupTimeout(f)
		// Scooter backs off before the retry, longer than nothing.
		time.Sleep(50 * time.Millisecond)
		f.emit(map[string]any{"type": "RUN_RETRYING", "threadId": "c1", "attempt": 1, "max": 3, "delayMs": 1000})
		time.Sleep(500 * time.Millisecond) // past the grace
		run(f, text, map[string]any{"type": "TEXT_MESSAGE_START", "messageId": "a1", "role": "assistant"},
			map[string]any{"type": "TEXT_MESSAGE_CONTENT", "messageId": "a1", "delta": "ready"})
	}
	shortGrace(t)
	tc := newPromptSession(t, f, srv.URL)
	stop, err := tc.prompt(t, "hi")
	if err != nil || stop != "end_turn" {
		t.Fatalf("prompt = %q, %v; want end_turn", stop, err)
	}
	want := []string{"starting", "stalled:Setup stalled", "retrying:setup_timeout", "starting", ""}
	if got := tc.statuses(); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Errorf("statuses = %q, want %q", got, want)
	}
	msg := tc.text("agent_message_chunk")
	if !strings.Contains(msg, "> **Setup stalled:** "+setupStalled) || strings.Contains(msg, "Run failed") {
		t.Errorf("message = %q", msg)
	}
	if th := tc.text("agent_thought_chunk"); !strings.Contains(th, "[retrying 1/3 after setup_timeout]") {
		t.Errorf("thought = %q", th)
	}
}

func TestStalledSetupFailsOnceRetriesRunOut(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = func(f *fakeScooter, _ string) {
		runStarted(f, "r1")
		setupTimeout(f)
	}
	shortGrace(t)
	tc := newPromptSession(t, f, srv.URL)
	start := time.Now()
	_, err := tc.prompt(t, "hi")
	if err == nil || !strings.Contains(err.Error(), "FailedAttachVolume") {
		t.Fatalf("err = %v, want the stall reason", err)
	}
	if time.Since(start) < retryGrace {
		t.Error("ended before Scooter could retry")
	}
}

func TestStalledSetupEndsOnSandboxNotReady(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = func(f *fakeScooter, _ string) {
		runStarted(f, "r1")
		setupTimeout(f)
		f.emit(map[string]any{"type": "RUN_ERROR", "code": "sandbox_not_ready",
			"message": "The sandbox is not ready: pod Pending (Unschedulable). The run was not retried; send the message again once the sandbox is up, or restart it."})
	}
	tc := newPromptSession(t, f, srv.URL) // the default grace: this must not wait it out
	start := time.Now()
	_, err := tc.prompt(t, "hi")
	if err == nil || !strings.Contains(err.Error(), "was not retried") {
		t.Fatalf("err = %v", err)
	}
	if time.Since(start) >= retryGrace {
		t.Error("waited out the grace after a final error")
	}
	if got := tc.statuses(); got[len(got)-1] != "" {
		t.Errorf("statuses = %q, want cleared", got)
	}
}

func TestStopWhileStalledCancels(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = func(f *fakeScooter, _ string) {
		runStarted(f, "r1")
		setupTimeout(f)
	}
	tc := newPromptSession(t, f, srv.URL)
	go func() {
		waitFor(t, func() bool { return strings.Contains(tc.text("agent_message_chunk"), "Setup stalled") })
		tc.rpc.notify("session/cancel", map[string]any{"sessionId": "c1"})
	}()
	stop, err := tc.prompt(t, "hi")
	if err != nil || stop != "cancelled" {
		t.Fatalf("prompt = %q, %v; want cancelled", stop, err)
	}
}

func TestPreemptedRunIsNotTheEndOfTheTurn(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = func(f *fakeScooter, text string) {
		runStarted(f, "r1")
		// A background job's notice preempts the run.
		f.emit(map[string]any{"type": "QUEUE_UPDATED", "items": []any{map[string]any{"text": "job done"}}})
		f.emit(map[string]any{"type": "RUN_FINISHED", "threadId": "c1", "runId": "r1", "cancelled": true})
		f.emit(map[string]any{"type": "QUEUE_UPDATED", "items": []any{}})
		run(f, text)
	}
	tc := newPromptSession(t, f, srv.URL)
	stop, err := tc.prompt(t, "hi")
	if err != nil || stop != "end_turn" {
		t.Fatalf("prompt = %q, %v; want end_turn", stop, err)
	}
}

func TestInterruptedRunStops(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = func(f *fakeScooter, text string) {
		runStarted(f, "r1")
		f.emit(map[string]any{"type": "RUN_FINISHED", "threadId": "c1", "runId": "r1", "interrupted": true})
	}
	tc := newPromptSession(t, f, srv.URL)
	stop, err := tc.prompt(t, "hi")
	if err != nil || stop != "cancelled" {
		t.Fatalf("prompt = %q, %v; want cancelled", stop, err)
	}
	if !strings.Contains(tc.text("agent_message_chunk"), "Stopped:") {
		t.Errorf("transcript = %q", tc.text("agent_message_chunk"))
	}
	if got := tc.statuses(); len(got) == 0 || got[len(got)-1] != "" {
		t.Errorf("statuses = %v, want cleared", got)
	}
}

func TestTimedOutCommandFails(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = func(f *fakeScooter, text string) {
		run(f, text,
			map[string]any{"type": "TOOL_CALL_START", "toolCallId": "t1", "toolCallName": "bash"},
			map[string]any{"type": "TOOL_CALL_END", "toolCallId": "t1"},
			map[string]any{"type": "TOOL_CALL_RESULT", "toolCallId": "t1", "messageId": "m",
				"content": "command timed out after 300s and was terminated — narrow it (e.g. scope the path, avoid scanning /nix/store or /) or run it in the background"},
			map[string]any{"type": "TOOL_CALL_START", "toolCallId": "t2", "toolCallName": "bash"},
			map[string]any{"type": "TOOL_CALL_END", "toolCallId": "t2"},
			map[string]any{"type": "TOOL_CALL_RESULT", "toolCallId": "t2", "messageId": "m2", "content": "ok"},
		)
	}
	tc := newPromptSession(t, f, srv.URL)
	if _, err := tc.prompt(t, "hi"); err != nil {
		t.Fatal(err)
	}
	got := map[string]string{}
	tc.mu.Lock()
	for _, u := range tc.updates {
		if u["sessionUpdate"] == "tool_call_update" && u["status"] != nil {
			got[u["toolCallId"].(string)] = u["status"].(string)
		}
	}
	tc.mu.Unlock()
	if got["t1"] != "failed" || got["t2"] != "completed" {
		t.Errorf("statuses = %v", got)
	}
}
