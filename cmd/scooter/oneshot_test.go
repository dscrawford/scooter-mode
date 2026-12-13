package main

import (
	"context"
	"strings"
	"testing"
	"time"
)

func TestDeletedConversationStopsFollowing(t *testing.T) {
	f, srv := newFake(t)
	tc := startBridge(t, srv.URL, agentOptions{})
	tc.call(t, "session/resume", map[string]any{"sessionId": "c1"}, nil)
	waitFor(t, func() bool { f.mu.Lock(); defer f.mu.Unlock(); return len(f.subs) == 1 })
	reply(f, "last words")
	waitFor(t, func() bool { return tc.text("agent_message_chunk") == "last words" })
	f.remove()
	waitFor(t, func() bool { return tc.find("scooter_conversation_deleted") != nil })
	k := tc.kinds()
	if k[len(k)-1] != "scooter_conversation_deleted" {
		t.Errorf("kinds = %v", k)
	}
	// No reconnect loop: one try after the drop, then nothing.
	time.Sleep(1500 * time.Millisecond)
	f.mu.Lock()
	opens := f.streamOpens
	f.mu.Unlock()
	if opens != 2 {
		t.Errorf("%d stream opens", opens)
	}
}

func TestPromptToADeletedConversationSaysSo(t *testing.T) {
	f, srv := newFake(t)
	tc := startBridge(t, srv.URL, agentOptions{})
	tc.call(t, "session/resume", map[string]any{"sessionId": "c1"}, nil)
	f.remove()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	err := tc.rpc.request(ctx, "session/prompt", map[string]any{
		"sessionId": "c1", "prompt": []any{map[string]any{"type": "text", "text": "hello?"}},
	}, nil)
	if err == nil || !strings.Contains(err.Error(), "was deleted") {
		t.Errorf("err = %v", err)
	}
}
