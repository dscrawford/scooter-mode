package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

type configOption struct {
	ID           string
	CurrentValue string
	Options      []struct{ Value, Name string }
}

func TestModelPickerSendsThePickOverAgui(t *testing.T) {
	f, srv := newFake(t)
	f.model = "opus"
	f.onMessage = func(f *fakeScooter, text string) {
		run(f, text,
			map[string]any{"type": "TEXT_MESSAGE_START", "messageId": "a1", "role": "assistant"},
			map[string]any{"type": "TEXT_MESSAGE_CONTENT", "messageId": "a1", "delta": "ok"},
		)
	}
	tc := startBridge(t, srv.URL, agentOptions{})
	var ns struct {
		SessionID     string
		ConfigOptions []configOption
	}
	tc.call(t, "session/new", map[string]any{"cwd": "/tmp"}, &ns)
	if len(ns.ConfigOptions) != 1 || ns.ConfigOptions[0].ID != "model" || ns.ConfigOptions[0].CurrentValue != "opus" {
		t.Fatalf("configOptions = %+v", ns.ConfigOptions)
	}
	if o := ns.ConfigOptions[0].Options; len(o) != 3 || o[0].Name != "Default (sonnet)" || o[0].Value != "default" || o[2].Value != "opus" {
		t.Errorf("options = %+v", o)
	}

	// No pick yet: the prompt keeps the queue endpoint.
	time.Sleep(100 * time.Millisecond)
	var res struct{ StopReason string }
	tc.call(t, "session/prompt", map[string]any{"sessionId": ns.SessionID, "prompt": []any{map[string]any{"type": "text", "text": "one"}}}, &res)
	if got := <-f.messages; got != "one" {
		t.Errorf("message = %q", got)
	}

	var set struct{ ConfigOptions []configOption }
	tc.call(t, "session/set_config_option", map[string]any{"sessionId": ns.SessionID, "configId": "model", "value": "sonnet"}, &set)
	if set.ConfigOptions[0].CurrentValue != "sonnet" {
		t.Errorf("after set: %+v", set.ConfigOptions)
	}
	tc.call(t, "session/prompt", map[string]any{"sessionId": ns.SessionID, "prompt": []any{map[string]any{"type": "text", "text": "two"}}}, &res)
	if res.StopReason != "end_turn" {
		t.Errorf("stopReason = %q", res.StopReason)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.prompts) != 1 || f.prompts[0].model != "sonnet" || string(f.prompts[0].content) != `"two"` {
		t.Errorf("agui prompts = %+v", f.prompts)
	}
}

func TestUnknownConfigOptionIsRefused(t *testing.T) {
	_, srv := newFake(t)
	tc := startBridge(t, srv.URL, agentOptions{})
	var ns struct{ SessionID string }
	tc.call(t, "session/new", map[string]any{"cwd": "/tmp"}, &ns)
	err := tc.rpc.request(context.Background(), "session/set_config_option", map[string]any{"sessionId": ns.SessionID, "configId": "mode", "value": "x"}, nil)
	if err == nil || !strings.Contains(err.Error(), "unknown config option") {
		t.Errorf("err = %v", err)
	}
}

func TestAguiRunErrorBeforeStartEndsThePrompt(t *testing.T) {
	f, srv := newFake(t)
	f.aguiError = "quota exceeded"
	tc := startBridge(t, srv.URL, agentOptions{})
	var ns struct{ SessionID string }
	tc.call(t, "session/new", map[string]any{"cwd": "/tmp"}, &ns)
	tc.call(t, "session/set_model", map[string]any{"sessionId": ns.SessionID, "modelId": "opus"}, nil)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	err := tc.rpc.request(ctx, "session/prompt", map[string]any{"sessionId": ns.SessionID, "prompt": []any{map[string]any{"type": "text", "text": "x"}}}, nil)
	if err == nil || !strings.Contains(err.Error(), "quota exceeded") {
		t.Errorf("err = %v", err)
	}
}

// pickerOption is a model option whose entries are provider groups.
type pickerOption struct {
	ID           string
	CurrentValue string
	Options      []struct {
		Group, Name string
		Options     []struct{ Value, Name, Description string }
	}
}

// entry finds value's name and description across the groups.
func (o pickerOption) entry(value string) (name, desc string) {
	for _, g := range o.Options {
		for _, v := range g.Options {
			if v.Value == value {
				return v.Name, v.Description
			}
		}
	}
	return "", ""
}

func providerFake(t *testing.T, byoc bool) (*fakeScooter, *testClient, string) {
	f, srv := newFake(t)
	f.modelRoute = true
	f.byoc = &byoc
	f.catalog = map[string]any{
		"default": "claude-opus-5-5", "defaultProvider": "goose",
		"available": []string{"claude-opus-5-5", "gpt-5.4", "claude-sonnet-4.6"},
		"providers": map[string][]string{
			"claude-opus-5-5":   {"byoc", "goose"},
			"gpt-5.4":           {"copilot"},
			"claude-sonnet-4.6": {"byoc"},
		},
		"hints": map[string]string{"gpt-5.4": "fast"},
	}
	tc := startBridge(t, srv.URL, agentOptions{})
	var ns struct{ SessionID string }
	tc.call(t, "session/new", map[string]any{"cwd": "/tmp"}, &ns)
	return f, tc, ns.SessionID
}

func TestPickerGroupsByProviderAndNamesTheRealDefault(t *testing.T) {
	_, tc, id := providerFake(t, false)
	var res struct{ ConfigOptions []pickerOption }
	tc.call(t, "session/load", map[string]any{"sessionId": id, "cwd": "/tmp"}, &res)
	o := res.ConfigOptions[0]
	if o.CurrentValue != "default" {
		t.Errorf("current = %q", o.CurrentValue)
	}
	var groups []string
	for _, g := range o.Options {
		groups = append(groups, g.Name)
	}
	if strings.Join(groups, ",") != "Default,goose,BYO Claude,GitHub Copilot" {
		t.Errorf("groups = %v", groups)
	}
	if name, _ := o.entry("default"); name != "Default (claude-opus-5-5, goose)" {
		t.Errorf("default = %q", name)
	}
	if name, desc := o.entry("byoc:claude-sonnet-4.6"); name != "claude-sonnet-4.6 (unavailable)" || desc != "BYO Claude isn't connected" {
		t.Errorf("byoc entry = %q, %q", name, desc)
	}
	if name, desc := o.entry("copilot:gpt-5.4"); name != "gpt-5.4" || desc != "fast" {
		t.Errorf("copilot entry = %q, %q", name, desc)
	}
}

func TestPickingAModelSavesItWithoutAPrompt(t *testing.T) {
	f, tc, id := providerFake(t, true)
	var set struct{ ConfigOptions []pickerOption }
	tc.call(t, "session/set_config_option", map[string]any{"sessionId": id, "configId": "model", "value": "copilot:gpt-5.4"}, &set)
	if got := set.ConfigOptions[0].CurrentValue; got != "copilot:gpt-5.4" {
		t.Errorf("current = %q", got)
	}
	f.mu.Lock()
	patches, prompts := f.patches, len(f.prompts)
	f.mu.Unlock()
	if len(patches) != 1 || patches[0] != "copilot:gpt-5.4" || prompts != 0 {
		t.Errorf("patches = %v, prompts = %d", patches, prompts)
	}
	select {
	case m := <-f.messages:
		t.Errorf("a message was sent: %q", m)
	default:
	}

	// Saved, so the next prompt needs no header.
	f.onMessage = func(f *fakeScooter, text string) { run(f, text) }
	var res struct{ StopReason string }
	tc.call(t, "session/prompt", map[string]any{"sessionId": id, "prompt": []any{map[string]any{"type": "text", "text": "hi"}}}, &res)
	if got := <-f.messages; got != "hi" {
		t.Errorf("message = %q", got)
	}
	// A bare id from set_model lands under the provider offering it.
	tc.call(t, "session/set_model", map[string]any{"sessionId": id, "modelId": "claude-opus-5-5"}, nil)
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.patches) != 2 || f.patches[1] != "goose:claude-opus-5-5" {
		t.Errorf("patches = %v", f.patches)
	}
}

func TestPickerRefusesUnavailableAndRefusedModels(t *testing.T) {
	f, tc, id := providerFake(t, false)
	err := tc.rpc.request(context.Background(), "session/set_config_option", map[string]any{"sessionId": id, "configId": "model", "value": "byoc:claude-sonnet-4.6"}, nil)
	if err == nil || !strings.Contains(err.Error(), "BYO Claude isn't connected") {
		t.Errorf("err = %v", err)
	}
	f.mu.Lock()
	f.catalog["available"] = append(f.catalog["available"].([]string), "none")
	f.catalog["providers"].(map[string][]string)["none"] = []string{"byoc"}
	f.byoc = new(bool)
	*f.byoc = true
	f.mu.Unlock()
	err = tc.rpc.request(context.Background(), "session/set_config_option", map[string]any{"sessionId": id, "configId": "model", "value": "byoc:none"}, nil)
	if err == nil || !strings.Contains(err.Error(), "unknown model: none") {
		t.Errorf("err = %v", err)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.patches) != 0 {
		t.Errorf("patches = %v", f.patches)
	}
}

func TestPickerFollowsAChangedDefault(t *testing.T) {
	f, tc, id := providerFake(t, true)
	f.onMessage = func(f *fakeScooter, text string) { run(f, text) }
	f.mu.Lock()
	f.catalog["default"], f.catalog["defaultProvider"] = "gpt-5.4", "copilot"
	f.mu.Unlock()
	var res struct{ StopReason string }
	tc.call(t, "session/prompt", map[string]any{"sessionId": id, "prompt": []any{map[string]any{"type": "text", "text": "hi"}}}, &res)
	waitFor(t, func() bool { return tc.find("config_option_update") != nil })
	b, _ := json.Marshal(tc.find("config_option_update")["configOptions"])
	if !strings.Contains(string(b), "Default (gpt-5.4, GitHub Copilot)") {
		t.Errorf("update = %s", b)
	}
}
