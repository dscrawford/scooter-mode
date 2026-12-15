package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// The options and data permission_asks.py's card() sends for a blocked call.
var permAskOptions = []map[string]any{
	{"optionId": "approve-once", "name": "Allow once", "kind": "allow_once"},
	{"optionId": "approve", "name": "Allow for 1h", "kind": "allow_always"},
	{"optionId": "deny", "name": "Deny", "kind": "reject_once"},
}

var permAskData = map[string]any{
	"provider": "github", "what": "POST /repos/o/r/pulls", "once": true,
	"needs": []any{map[string]any{
		"capability": "pulls.write", "description": "Open and edit pull requests.",
		"scope": map[string]any{"repo": "o/r"}, "ttl": 3600, "approvers": []any{}, "self_approve": true,
	}},
}

const askMessage = "The agent needs approval for POST /repos/o/r/pulls on github:\n" +
	"- github:pulls.write (Open and edit pull requests) at repo = \"o/r\", for up to 1h\n\n" +
	"Why: open the fix's PR"

// permissionRun pauses a run on one permissions.ask card.
func permissionRun(message string, data any, options []map[string]any) func(f *fakeScooter, text string) {
	return func(f *fakeScooter, _ string) {
		f.emit(map[string]any{"type": "RUN_STARTED", "threadId": "c1", "runId": "r1"})
		f.emit(map[string]any{"type": "RUN_FINISHED", "threadId": "c1", "runId": "r1", "outcome": map[string]any{
			"type": "interrupt",
			"interrupts": []any{map[string]any{
				"id": "ask-1", "toolCallId": "t9", "message": message, "reason": "confirmation",
				"metadata": map[string]any{"options": options, "kind": kindPermissionAsk, "data": data,
					"contrib": "permissions", "requestId": "ask-1"},
			}},
		}})
	}
}

// permissionDialog is the session/request_permission the client got.
type permissionDialog struct {
	ToolCall struct {
		Title   string
		Content []struct{ Content struct{ Text string } }
	}
	Options []permissionOption
}

func dialogOf(t *testing.T, tc *testClient) permissionDialog {
	t.Helper()
	var p permissionDialog
	if err := json.Unmarshal(tc.request("session/request_permission"), &p); err != nil {
		t.Fatal(err)
	}
	if len(p.ToolCall.Content) != 1 {
		t.Fatalf("toolCall = %+v", p.ToolCall)
	}
	return p
}

func TestPermissionAskAnswersEachChoice(t *testing.T) {
	for _, choice := range []string{"approve-once", "approve", "deny"} {
		t.Run(choice, func(t *testing.T) {
			f, srv := newFake(t)
			f.onMessage = permissionRun(askMessage, permAskData, permAskOptions)
			tc := startBridge(t, srv.URL, agentOptions{})
			tc.choose = choice
			startPrompt(t, tc, withForms)
			if r := nextResume(t, f); r.InterruptID != "ask-1" || r.Status != "resolved" || r.Payload.OptionID != choice || r.Payload.Result != nil {
				t.Errorf("resume = %+v", r)
			}
			p := dialogOf(t, tc)
			// agent-shell draws a button per option, by kind; all three must reach it.
			var want []permissionOption
			raw, _ := json.Marshal(permAskOptions)
			_ = json.Unmarshal(raw, &want)
			if got := p.Options; len(got) != 3 || got[0] != want[0] || got[1] != want[1] || got[2] != want[2] {
				t.Errorf("options = %s, want %s", got, want)
			}
			if p.ToolCall.Title != "github needs approval for POST /repos/o/r/pulls" {
				t.Errorf("title = %q", p.ToolCall.Title)
			}
			body := p.ToolCall.Content[0].Content.Text
			for _, s := range []string{
				"- `github:pulls.write`: Open and edit pull requests\n  at `repo = \"o/r\"`",
				"Allowing lasts 1h, in this conversation only.",
				"Allow once lets only this one retry through.",
				"Why: open the fix's PR",
			} {
				if !strings.Contains(body, s) {
					t.Errorf("body lacks %q:\n%s", s, body)
				}
			}
			if strings.Contains(body, "```json") || strings.Contains(body, "Asked ahead") {
				t.Errorf("body:\n%s", body)
			}
		})
	}
}

func TestAskAheadCardSaysSo(t *testing.T) {
	data := map[string]any{"provider": "k8s", "what": "use k8s:write", "once": false, "needs": []any{map[string]any{
		"capability": "write", "description": "", "scope": map[string]any{"namespace": []any{"dev", "ci-*"}, "cluster": "home"}, "ttl": 86400,
	}}}
	in := interrupt{Message: "The agent asks ahead for:\n- k8s:write (write) at cluster = \"home\", namespace = [\"dev\", \"ci-*\"], for up to 30m\n\nWhy: roll the dev deploys"}
	in.Metadata.Kind = kindPermissionAsk
	in.Metadata.Data, _ = json.Marshal(data)
	in.Metadata.Options = []permissionOption{{"approve", "Allow for 30m", "allow_always"}, {"deny", "Deny", "reject_once"}}
	title, body := describe(in, "")
	if title != "Ask ahead: k8s:write" {
		t.Errorf("title = %q", title)
	}
	for _, s := range []string{"_Asked ahead: the agent is not blocked", "- `k8s:write`\n  at `cluster = \"home\", namespace = [\"dev\",\"ci-*\"]`", "Allowing lasts 30m", "Why: roll the dev deploys"} {
		if !strings.Contains(body, s) {
			t.Errorf("body lacks %q:\n%s", s, body)
		}
	}
	if strings.Contains(body, "Allow once") || strings.Contains(body, "for up to 1d") {
		t.Errorf("body:\n%s", body)
	}
}

func TestPermissionAskWithSeveralDurations(t *testing.T) {
	data := map[string]any{"provider": "aws", "what": "s3:PutObject", "needs": []any{
		map[string]any{"capability": "read", "scope": map[string]any{}, "ttl": 7200},
		map[string]any{"capability": "write", "scope": map[string]any{}, "ttl": 90},
	}}
	in := interrupt{Message: "The agent needs approval for s3:PutObject on aws:\n- …"}
	in.Metadata.Kind = kindPermissionAsk
	in.Metadata.Data, _ = json.Marshal(data)
	in.Metadata.Options = []permissionOption{{"approve", "Allow for the times above", "allow_always"}}
	_, body := describe(in, "")
	for _, s := range []string{"- `aws:read`\n  at `everywhere`, for up to 2h", "- `aws:write`\n  at `everywhere`, for up to 90s", "Allowing lasts the times above"} {
		if !strings.Contains(body, s) {
			t.Errorf("body lacks %q:\n%s", s, body)
		}
	}
}

func TestGenericCardShowsFields(t *testing.T) {
	in := interrupt{Message: "Share a secret?\nThe agent wants db for ci."}
	in.Metadata.Kind = "secrets.share"
	in.Metadata.Data = json.RawMessage(`{"to":"ci","secret":"db","rules":{"ttl":60},"note":"` + strings.Repeat("x", 400) + `"}`)
	title, body := describe(in, "https://s.example/chat/c1")
	if title != "Share a secret?" {
		t.Errorf("title = %q", title)
	}
	for _, s := range []string{"The agent wants db for ci.\n\n**Details**\n- note: ", "…\n- rules: `{\"ttl\":60}`\n- secret: db\n- to: ci", "No Emacs card for `secrets.share` requests; the web UI shows it in full: https://s.example/chat/c1."} {
		if !strings.Contains(body, s) {
			t.Errorf("body lacks %q:\n%s", s, body)
		}
	}
	if strings.Contains(body, "```") {
		t.Errorf("raw JSON block:\n%s", body)
	}
	// Data that isn't an object still shows, inline.
	in.Metadata.Data = json.RawMessage(`[1,2]`)
	if _, body := describe(in, ""); !strings.Contains(body, "**Details**: `[1,2]`") {
		t.Errorf("list data:\n%s", body)
	}
	// A permission ask the bridge can't read falls back to the generic card.
	in.Metadata.Kind = kindPermissionAsk
	in.Metadata.Data = json.RawMessage(`{"provider":"github"}`)
	if title, body := describe(in, ""); title != "Share a secret?" || !strings.Contains(body, "- provider: github") {
		t.Errorf("malformed ask = %q, %q", title, body)
	}
}
