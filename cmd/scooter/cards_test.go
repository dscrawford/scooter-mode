package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

var (
	approveOpt = map[string]any{"optionId": "approve", "name": "Approve", "kind": "allow_once"}
	denyOpt    = map[string]any{"optionId": "deny", "name": "Deny", "kind": "reject_once"}
)

var checklistData = map[string]any{
	"question": "Which files should I port?",
	"groups": []any{
		map[string]any{"label": "Lisp", "items": []any{
			map[string]any{"id": "a", "label": "scooter.el", "description": "entry point", "checked": true},
			map[string]any{"id": "b", "label": "scooter-list.el", "checked": false},
		}},
		map[string]any{"label": "", "items": []any{
			map[string]any{"id": "c", "label": "README.md", "checked": false},
		}},
	},
	"submit_label": "Send",
}

// approvalRun pauses a run on one approval contrib owns, with a request id
// apart from the interrupt's.
func approvalRun(contrib, kind, message string, data any, options ...map[string]any) func(f *fakeScooter, text string) {
	return func(f *fakeScooter, _ string) {
		f.emit(map[string]any{"type": "RUN_STARTED", "threadId": "c1", "runId": "r1"})
		f.emit(map[string]any{"type": "RUN_FINISHED", "threadId": "c1", "runId": "r1", "outcome": map[string]any{
			"type": "interrupt",
			"interrupts": []any{map[string]any{
				"id": "t9", "message": message,
				"metadata": map[string]any{"options": options, "kind": kind, "data": data, "contrib": contrib, "requestId": "req-1"},
			}},
		}})
	}
}

// permissionAsked returns the permission dialog's title, body and option ids.
func permissionAsked(t *testing.T, tc *testClient) (title, body string, options []string) {
	t.Helper()
	waitFor(t, func() bool { return tc.request("session/request_permission") != nil })
	var p struct {
		ToolCall struct {
			Title   string
			Content []struct{ Content struct{ Text string } }
		}
		Options []permissionOption
	}
	if err := json.Unmarshal(tc.request("session/request_permission"), &p); err != nil {
		t.Fatal(err)
	}
	if len(p.ToolCall.Content) == 1 {
		body = p.ToolCall.Content[0].Content.Text
	}
	for _, o := range p.Options {
		options = append(options, o.OptionID)
	}
	return p.ToolCall.Title, body, options
}

func noResume(t *testing.T, f *fakeScooter) {
	t.Helper()
	select {
	case r := <-f.resumes:
		t.Errorf("resumed: %+v", r)
	case <-time.After(150 * time.Millisecond):
	}
}

func TestDatabricksGrantShowsAccess(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = approvalRun("databricks", kindDatabricks,
		"Allow this conversation read-write (anything, including SQL and job runs) access to Databricks `prod` for 4 hours?\n\nIt tried: `POST /api/2.0/sql/statements`",
		map[string]any{"workspace": "prod", "level": "read-write", "method": "POST", "path": "/api/2.0/sql/statements"},
		approveOpt, denyOpt)
	tc := startBridge(t, srv.URL, agentOptions{})
	tc.choose = "approve"
	startPrompt(t, tc, withForms)
	if r := nextResume(t, f); r.InterruptID != "t9" || r.Payload.OptionID != "approve" {
		t.Errorf("resume = %+v", r)
	}
	title, body, opts := permissionAsked(t, tc)
	if title != "Databricks read-write access to prod" || strings.Join(opts, ",") != "approve,deny" {
		t.Errorf("title %q, options %v", title, opts)
	}
	for _, s := range []string{"**Workspace:** `prod`", "any method, including SQL and job runs", "**For:** 4 hours", "**It tried:** `POST /api/2.0/sql/statements`"} {
		if !strings.Contains(body, s) {
			t.Errorf("body lacks %q:\n%s", s, body)
		}
	}
	if strings.Contains(body, "```json") {
		t.Errorf("fell back to raw data:\n%s", body)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if strings.Join(f.checks, " ") != "/conversations/c1/approvals/databricks/req-1/can-approve" {
		t.Errorf("checks = %v", f.checks)
	}
}

func TestDatabricksReadNeedsNoTry(t *testing.T) {
	in := interrupt{Message: "Allow read?"}
	in.Metadata.Kind = kindDatabricks
	in.Metadata.Data = json.RawMessage(`{"workspace":"dev","level":"read","method":"","path":""}`)
	title, body := describe(in, "")
	if title != "Databricks read access to dev" || !strings.Contains(body, "GET and HEAD only") || strings.Contains(body, "tried") || strings.Contains(body, "For:") {
		t.Errorf("read grant = %q, %q", title, body)
	}
}

func TestHandoffShowsBrief(t *testing.T) {
	in := interrupt{Message: "The agent wants to hand off"}
	in.Metadata.Kind = kindHandoff
	in.Metadata.Data = json.RawMessage(`{"brief":"Port the tests.","title":"Tests","model":"","folder":"Work"}`)
	title, body := describe(in, "")
	if title != "Hand off to a new conversation: Tests" {
		t.Errorf("title = %q", title)
	}
	for _, s := range []string{"**Model:** the default", "**Folder:** Work", "Port the tests."} {
		if !strings.Contains(body, s) {
			t.Errorf("body lacks %q:\n%s", s, body)
		}
	}
}

func TestChecklistAnsweredThroughForm(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = approvalRun("ask-user", kindChecklist, "Which files should I port?", checklistData,
		map[string]any{"optionId": "submit", "name": "Send", "kind": "allow_once"})
	tc := startBridge(t, srv.URL, agentOptions{})
	// Ticks out of order and an id the list lacks.
	tc.form = map[string]any{"action": "accept", "content": map[string]any{
		"group_1": []any{"c"}, "group_0": []any{"zz", "a"}, "note": "  skip tests ",
	}}
	startPrompt(t, tc, withForms)
	r := nextResume(t, f)
	got, _ := json.Marshal(r.Payload.Result)
	if r.Payload.OptionID != "submit" || string(got) != `{"chosen":["a","c"],"note":"skip tests"}` {
		t.Errorf("resume = %+v, result %s", r, got)
	}
	var p struct {
		Message         string
		RequestedSchema struct{ Properties json.RawMessage }
	}
	if err := json.Unmarshal(tc.request("elicitation/create"), &p); err != nil {
		t.Fatal(err)
	}
	props := string(p.RequestedSchema.Properties)
	if p.Message != "Which files should I port?" {
		t.Errorf("message = %q", p.Message)
	}
	for _, s := range []string{`"group_0":{"default":["a"]`, `"title":"Lisp"`, `"title":"More items"`, `"description":"entry point"`, `"note":`} {
		if !strings.Contains(props, s) {
			t.Errorf("schema lacks %s: %s", s, props)
		}
	}
	if strings.Contains(props, `"title":"Which files`) {
		t.Errorf("unnamed group repeats the question: %s", props)
	}
	if i, j := strings.Index(props, `"group_1"`), strings.Index(props, `"note"`); i < 0 || j < i {
		t.Errorf("note not last: %s", props)
	}
}

func TestDeclinedChecklistDismisses(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = approvalRun("ask-user", kindChecklist, "Which?", checklistData,
		map[string]any{"optionId": "submit", "name": "Send", "kind": "allow_once"})
	tc := startBridge(t, srv.URL, agentOptions{})
	tc.form = map[string]any{"action": "cancel"}
	startPrompt(t, tc, withForms)
	if r := nextResume(t, f); r.Status != "cancelled" {
		t.Errorf("resume = %+v", r)
	}
}

func TestChecklistWithoutFormsPointsAtWebUI(t *testing.T) {
	f, srv := newFake(t)
	f.onMessage = approvalRun("ask-user", kindChecklist, "Which files should I port?", checklistData,
		map[string]any{"optionId": "submit", "name": "Send", "kind": "allow_once"})
	tc := startBridge(t, srv.URL, agentOptions{})
	startPrompt(t, tc, nil)
	waitFor(t, func() bool { return strings.Contains(tc.text("agent_message_chunk"), "/chat/c1") })
	if !strings.Contains(tc.text("agent_message_chunk"), "Which files should I port?") || tc.request("session/request_permission") != nil {
		t.Errorf("note = %q", tc.text("agent_message_chunk"))
	}
}

func TestWebOnlyCardsPointAtWebUI(t *testing.T) {
	for _, kind := range []string{"tour.highlight", "settings.show"} {
		t.Run(kind, func(t *testing.T) {
			f, srv := newFake(t)
			f.onMessage = approvalRun("tour", kind, "The agent is pointing at the sidebar.\n\nYour boards live here.",
				map[string]any{"anchor": "sidebar"}, map[string]any{"optionId": "ack", "name": "Got it", "kind": "allow_once"})
			tc := startBridge(t, srv.URL, agentOptions{})
			startPrompt(t, tc, withForms)
			waitFor(t, func() bool { return strings.Contains(tc.text("agent_message_chunk"), "/chat/c1") })
			got := tc.text("agent_message_chunk")
			if !strings.Contains(got, "> Your boards live here.") || strings.Contains(got, "```json") {
				t.Errorf("note = %q", got)
			}
			if tc.request("session/request_permission") != nil || tc.request("elicitation/create") != nil {
				t.Error("asked in the shell")
			}
			noResume(t, f)
		})
	}
}

func TestBlockedApproverSeesWhyAndCanOnlyDeny(t *testing.T) {
	f, srv := newFake(t)
	f.canApprove = map[string]any{"canApprove": false, "pending": true, "reason": "not_eligible"}
	f.onMessage = approvalRun("databricks", kindDatabricks, "Allow?",
		map[string]any{"workspace": "prod", "level": "read"}, approveOpt, denyOpt)
	tc := startBridge(t, srv.URL, agentOptions{})
	tc.choose = "deny"
	startPrompt(t, tc, withForms)
	if r := nextResume(t, f); r.Payload.OptionID != "deny" {
		t.Errorf("resume = %+v", r)
	}
	_, body, opts := permissionAsked(t, tc)
	if strings.Join(opts, ",") != "deny" || !strings.Contains(body, "**You can't approve this: it needs the conversation's owner or someone with the role it asks for.**") {
		t.Errorf("options %v, body:\n%s", opts, body)
	}
}

func TestAlreadyApprovedWithOnlyApproveIsANote(t *testing.T) {
	f, srv := newFake(t)
	f.canApprove = map[string]any{"canApprove": false, "pending": true, "reason": "already_approved"}
	f.onMessage = approvalRun("echo", "", "Echo hello?", nil, approveOpt)
	tc := startBridge(t, srv.URL, agentOptions{})
	startPrompt(t, tc, withForms)
	waitFor(t, func() bool { return strings.Contains(tc.text("agent_message_chunk"), "waiting on other approvers") })
	if !strings.Contains(tc.text("agent_message_chunk"), "Echo hello?") || tc.request("session/request_permission") != nil {
		t.Errorf("note = %q", tc.text("agent_message_chunk"))
	}
	noResume(t, f)
}

func TestBlockedChecklistIsANote(t *testing.T) {
	f, srv := newFake(t)
	f.canApprove = map[string]any{"canApprove": false}
	f.onMessage = approvalRun("ask-user", kindChecklist, "Which files?", checklistData,
		map[string]any{"optionId": "submit", "name": "Send", "kind": "allow_once"})
	tc := startBridge(t, srv.URL, agentOptions{})
	tc.form = map[string]any{"action": "accept", "content": map[string]any{}}
	startPrompt(t, tc, withForms)
	waitFor(t, func() bool { return strings.Contains(tc.text("agent_message_chunk"), "You can't approve this") })
	if tc.request("elicitation/create") != nil {
		t.Error("asked a checklist the user may not answer")
	}
	noResume(t, f)
}

func TestGoneRequestIsNotAsked(t *testing.T) {
	f, srv := newFake(t)
	f.canApprove = map[string]any{"canApprove": false, "pending": false, "reason": "not_pending"}
	f.onMessage = approvalRun("databricks", kindDatabricks, "Allow?",
		map[string]any{"workspace": "prod", "level": "read"}, approveOpt, denyOpt)
	tc := startBridge(t, srv.URL, agentOptions{})
	startPrompt(t, tc, withForms)
	waitFor(t, func() bool { f.mu.Lock(); defer f.mu.Unlock(); return len(f.checks) == 1 })
	time.Sleep(100 * time.Millisecond)
	if tc.request("session/request_permission") != nil || tc.text("agent_message_chunk") != "" {
		t.Errorf("showed a request Scooter no longer has: %q", tc.text("agent_message_chunk"))
	}
}

func TestFailedCheckStillAsks(t *testing.T) {
	f, srv := newFake(t)
	f.canApprove = map[string]any{"reason": "error"}
	f.onMessage = approvalRun("databricks", kindDatabricks, "Allow?",
		map[string]any{"workspace": "prod", "level": "read"}, approveOpt, denyOpt)
	tc := startBridge(t, srv.URL, agentOptions{})
	tc.choose = "approve"
	startPrompt(t, tc, withForms)
	if r := nextResume(t, f); r.Payload.OptionID != "approve" {
		t.Errorf("resume = %+v", r)
	}
	_, body, opts := permissionAsked(t, tc)
	if strings.Join(opts, ",") != "approve,deny" || !strings.Contains(body, "couldn't check") {
		t.Errorf("options %v, body:\n%s", opts, body)
	}
}
