package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"regexp"
	"strings"
)

// Request kinds Scooter's contribs attach to an interrupt's metadata.
const (
	kindQuestions  = "ask-user.questions"
	kindAWS        = "aws.permissions"
	kindCommits    = "commits.identity"
	kindChecklist  = "ask-user.checklist"
	kindDatabricks = "databricks.grant"
	kindHandoff    = "handoff.spawn"
)

// webOnly are kinds whose card works the web UI itself (a settings tab, a
// coachmark), so the shell points there instead of asking.
var webOnly = map[string]bool{"settings.show": true, "tour.highlight": true}

// question is one of Claude's AskUserQuestion questions.
type question struct {
	Question    string `json:"question"`
	Header      string `json:"header"`
	MultiSelect bool   `json:"multiSelect"`
	Options     []struct {
		Label       string `json:"label"`
		Description string `json:"description"`
		Preview     string `json:"preview"`
	} `json:"options"`
}

// questionsOf returns the request's answerable questions, or nil.
func questionsOf(data json.RawMessage) []question {
	var d struct {
		Questions []question `json:"questions"`
	}
	if json.Unmarshal(data, &d) != nil {
		return nil
	}
	var qs []question
	for _, q := range d.Questions {
		if q.Question != "" && len(q.Options) > 0 {
			qs = append(qs, q)
		}
	}
	return qs
}

func fieldKey(i int) string { return fmt.Sprintf("question_%d", i) }

// questionSchema asks the questions as an ACP form, one select each.
func questionSchema(qs []question) map[string]any {
	props := orderedProps{}
	var required []string
	for i, q := range qs {
		var opts []any
		for _, o := range q.Options {
			opt := map[string]any{"const": o.Label, "title": o.Label}
			if o.Description != "" {
				opt["description"] = o.Description
			}
			if o.Preview != "" {
				// agent-shell reads previews only under Claude's key.
				opt["_meta"] = map[string]any{"_claude/askUserQuestionOption": map[string]any{"preview": o.Preview}}
			}
			opts = append(opts, opt)
		}
		field := map[string]any{"type": "string", "title": q.Question, "oneOf": opts}
		if q.MultiSelect {
			field = map[string]any{"type": "array", "title": q.Question, "items": map[string]any{"anyOf": opts}}
		}
		// The header is the heading, as the web UI's chip.
		if q.Header != "" {
			field["title"], field["description"] = q.Header, q.Question
		}
		key := fieldKey(i)
		props = append(props, prop{key, field})
		// The marker folds this into the select as an "Other" choice.
		props = append(props, prop{key + "_custom", map[string]any{
			"type":  "string",
			"title": "Other",
			"_meta": map[string]any{"_askUserQuestionCustomAnswer": map[string]any{"questionId": key}},
		}})
		required = append(required, key)
	}
	return map[string]any{"type": "object", "properties": props, "required": required}
}

// formAnswers maps a form's content to AskUserQuestion's answers, by question.
func formAnswers(qs []question, content map[string]any) (map[string]string, bool) {
	answers := map[string]string{}
	for i, q := range qs {
		key := fieldKey(i)
		var a string
		if s, ok := content[key+"_custom"].(string); ok && strings.TrimSpace(s) != "" {
			a = strings.TrimSpace(s)
		} else {
			switch v := content[key].(type) {
			case string:
				a = v
			case []any:
				var picks []string
				for _, p := range v {
					if s, ok := p.(string); ok {
						picks = append(picks, s)
					}
				}
				a = strings.Join(picks, ", ")
			}
		}
		if a == "" {
			return nil, false
		}
		answers[q.Question] = a
	}
	return answers, true
}

// questionsText is the questions as markdown, for clients without forms.
func questionsText(qs []question) string {
	var b strings.Builder
	for _, q := range qs {
		fmt.Fprintf(&b, "\n\n**%s**", q.Question)
		for _, o := range q.Options {
			fmt.Fprintf(&b, "\n- %s", o.Label)
			if o.Description != "" {
				fmt.Fprintf(&b, ": %s", o.Description)
			}
		}
	}
	return b.String()
}

// grant is the AWS broker's approval_data.
type grant struct {
	Account           string          `json:"account"`
	Risk              string          `json:"risk"`
	Justification     string          `json:"justification"`
	Summary           string          `json:"summary"`
	PolicyDocument    json.RawMessage `json:"policy_document"`
	ManagedPolicyArns []string        `json:"managed_policy_arns"`
	WriteActions      []string        `json:"write_actions"`
	ParentRequestID   string          `json:"parent_request_id"`
	Obligations       []struct {
		Rules      []string `json:"rules"`
		Parts      []string `json:"parts"`
		ApprovedBy string   `json:"approved_by"`
	} `json:"obligations"`
}

// statement is one IAM policy statement, its string-or-list fields as lists.
type statement struct {
	Effect    string
	Actions   []string
	Resources []string
	Condition json.RawMessage
}

// stringList reads IAM's string-or-list fields.
func stringList(raw json.RawMessage) []string {
	var one string
	if json.Unmarshal(raw, &one) == nil {
		return []string{one}
	}
	var many []string
	_ = json.Unmarshal(raw, &many)
	return many
}

func statementsOf(policy json.RawMessage) []statement {
	var doc struct {
		Statement json.RawMessage
	}
	if json.Unmarshal(policy, &doc) != nil || len(doc.Statement) == 0 {
		return nil
	}
	var raws []json.RawMessage
	// IAM allows one statement object in place of the list.
	if json.Unmarshal(doc.Statement, &raws) != nil {
		raws = []json.RawMessage{doc.Statement}
	}
	var out []statement
	for _, r := range raws {
		var s struct {
			Effect    string
			Action    json.RawMessage
			Resource  json.RawMessage
			Condition json.RawMessage
		}
		if json.Unmarshal(r, &s) != nil {
			continue
		}
		if s.Effect == "" {
			s.Effect = "Allow"
		}
		out = append(out, statement{s.Effect, stringList(s.Action), stringList(s.Resource), s.Condition})
	}
	return out
}

// awsText renders a grant as markdown, as the web UI's detail card does.
func awsText(data json.RawMessage) (title, body string) {
	var g grant
	if json.Unmarshal(data, &g) != nil || g.Account == "" || g.Risk == "" {
		return "", ""
	}
	title = fmt.Sprintf("AWS access to %s (%s risk)", g.Account, g.Risk)
	if g.ParentRequestID != "" {
		title += ", extending " + g.ParentRequestID
	}
	var b strings.Builder
	if g.Summary != "" {
		fmt.Fprintf(&b, "\n\n%s", g.Summary)
	}
	if g.Justification != "" {
		fmt.Fprintf(&b, "\n\nReason: %s", g.Justification)
	}
	writes := map[string]bool{}
	for _, a := range g.WriteActions {
		writes[a] = true
	}
	if len(g.WriteActions) > 0 {
		fmt.Fprintf(&b, "\n\n**Can change things:** `%s`", strings.Join(g.WriteActions, "`, `"))
	}
	if stmts := statementsOf(g.PolicyDocument); len(stmts) > 0 {
		b.WriteString("\n\n**Policy**")
		for _, s := range stmts {
			fmt.Fprintf(&b, "\n\n%s on `%s`", s.Effect, strings.Join(s.Resources, "`, `"))
			for _, a := range s.Actions {
				fmt.Fprintf(&b, "\n- `%s`", a)
				if writes[a] {
					b.WriteString(" (write)")
				}
			}
			if len(s.Condition) > 0 && string(s.Condition) != "null" {
				fmt.Fprintf(&b, "\n- when `%s`", s.Condition)
			}
		}
	}
	if len(g.ManagedPolicyArns) > 0 {
		b.WriteString("\n\n**Managed policies**")
		for _, arn := range g.ManagedPolicyArns {
			fmt.Fprintf(&b, "\n- `%s`", arn)
		}
	}
	if len(g.Obligations) > 0 {
		b.WriteString("\n\n**Approvals needed**")
		for _, o := range g.Obligations {
			status := "waiting"
			if o.ApprovedBy != "" {
				status = "approved by " + o.ApprovedBy
			}
			fmt.Fprintf(&b, "\n- %s: %s", strings.Join(o.Rules, ", "), status)
		}
	}
	return title, strings.TrimSpace(b.String())
}

// describe returns a permission dialog's title and markdown body; a kind
// with no card here shows its raw data and points at approveURL.
func describe(in interrupt, approveURL string) (title, body string) {
	switch in.Metadata.Kind {
	case "":
		return in.Message, ""
	case kindAWS:
		if title, body := awsText(in.Metadata.Data); title != "" {
			return title, body
		}
	case kindCommits:
		if title, body := commitsText(in.Metadata.Data); title != "" {
			return title, body
		}
	case kindDatabricks:
		if title, body := databricksText(in.Metadata.Data, in.Message); title != "" {
			return title, body
		}
	case kindHandoff:
		if title, body := handoffText(in.Metadata.Data); title != "" {
			return title, body
		}
	}
	return in.Message, rawCard(in.Metadata.Kind, in.Metadata.Data, approveURL)
}

// commitsText renders a commit identity proposal.
func commitsText(data json.RawMessage) (title, body string) {
	var p struct{ Name, Email string }
	if json.Unmarshal(data, &p) != nil || p.Name == "" || p.Email == "" {
		return "", ""
	}
	return "Use this commit identity?", fmt.Sprintf("`%s <%s>`\n\nApproving withdraws other agents' proposals.", p.Name, p.Email)
}

// grantSpan finds how long a grant lasts in its card's message.
var grantSpan = regexp.MustCompile(` for ([0-9.]+ hours?)\?`)

// databricksText renders a request for workspace access; msg names how long.
func databricksText(data json.RawMessage, msg string) (title, body string) {
	var a struct{ Workspace, Level, Method, Path string }
	if json.Unmarshal(data, &a) != nil || a.Workspace == "" || a.Level == "" {
		return "", ""
	}
	covers := "GET and HEAD only"
	if a.Level != "read" {
		covers = "any method, including SQL and job runs"
	}
	title = fmt.Sprintf("Databricks %s access to %s", a.Level, a.Workspace)
	body = fmt.Sprintf("**Workspace:** `%s`\n\n**Access:** %s: %s", a.Workspace, a.Level, covers)
	if m := grantSpan.FindStringSubmatch(msg); m != nil {
		body += "\n\n**For:** " + m[1] + ", this conversation only"
	}
	if a.Path != "" {
		body += fmt.Sprintf("\n\n**It tried:** `%s %s`", a.Method, a.Path)
	}
	return title, body
}

// handoffText renders a request to start a new conversation from a brief.
func handoffText(data json.RawMessage) (title, body string) {
	var s struct {
		Brief, Title, Model string
		Folder              *string
	}
	if json.Unmarshal(data, &s) != nil || s.Brief == "" {
		return "", ""
	}
	title = "Hand off to a new conversation"
	if s.Title != "" {
		title += ": " + s.Title
	}
	model := s.Model
	if model == "" {
		model = "the default"
	}
	body = "**Model:** " + model
	if s.Folder != nil && *s.Folder != "" {
		body += "\n\n**Folder:** " + *s.Folder
	}
	return title, body + "\n\n**Brief**\n\n" + s.Brief
}

// checklist is ask_checklist's long list to tick from.
type checklist struct {
	Question string `json:"question"`
	Groups   []struct {
		Label string `json:"label"`
		Items []struct {
			ID          string `json:"id"`
			Label       string `json:"label"`
			Description string `json:"description"`
			Checked     bool   `json:"checked"`
		} `json:"items"`
	} `json:"groups"`
}

// checklistOf returns the request's checklist, or nil.
func checklistOf(data json.RawMessage) *checklist {
	var c checklist
	if json.Unmarshal(data, &c) != nil || len(c.Groups) == 0 {
		return nil
	}
	return &c
}

func groupKey(i int) string { return fmt.Sprintf("group_%d", i) }

// checklistNote is the form's free-text field, as the web card's note.
const checklistNote = "note"

// checklistSchema asks the checklist as a form: a multi-select per group,
// ticked as the agent left them, then the note.
func checklistSchema(c *checklist) map[string]any {
	props := orderedProps{}
	for i, g := range c.Groups {
		var opts []any
		ticked := []string{}
		for _, it := range g.Items {
			opt := map[string]any{"const": it.ID, "title": it.Label}
			if it.Description != "" {
				opt["description"] = it.Description
			}
			opts = append(opts, opt)
			if it.Checked {
				ticked = append(ticked, it.ID)
			}
		}
		// agent-shell heads an untitled field with its key, so an unnamed group gets a plain one.
		title := g.Label
		if title == "" && i == 0 {
			title = "Items"
		} else if title == "" {
			title = "More items"
		}
		props = append(props, prop{groupKey(i), map[string]any{
			"type": "array", "title": title, "items": map[string]any{"anyOf": opts}, "default": ticked,
		}})
	}
	props = append(props, prop{checklistNote, map[string]any{"type": "string", "title": "A note for the agent"}})
	return map[string]any{"type": "object", "properties": props, "required": []string{}}
}

// checklistResult is the web card's {chosen, note}: the ticked ids in the
// checklist's order.
func checklistResult(c *checklist, content map[string]any) map[string]any {
	picked := map[string]bool{}
	for i := range c.Groups {
		ids, _ := content[groupKey(i)].([]any)
		for _, id := range ids {
			if s, ok := id.(string); ok {
				picked[s] = true
			}
		}
	}
	chosen := []string{}
	for _, g := range c.Groups {
		for _, it := range g.Items {
			if picked[it.ID] {
				chosen = append(chosen, it.ID)
			}
		}
	}
	note, _ := content[checklistNote].(string)
	return map[string]any{"chosen": chosen, "note": strings.TrimSpace(note)}
}

// approvalCheck is Scooter's can-approve answer for this user.
type approvalCheck struct {
	CanApprove *bool  `json:"canApprove"`
	Pending    *bool  `json:"pending"`
	Reason     string `json:"reason"`
}

// gone reports a request Scooter no longer has.
func (a approvalCheck) gone() bool {
	return (a.Pending != nil && !*a.Pending) || a.Reason == "not_pending"
}

// blocked reports an explicit no.
func (a approvalCheck) blocked() bool { return a.CanApprove != nil && !*a.CanApprove }

// why explains a no, or a check that failed, as the web UI does.
func (a approvalCheck) why() string {
	switch {
	case a.Reason == "error":
		return "Scooter couldn't check whether you may approve this; it decides when you answer."
	case !a.blocked():
		return ""
	case a.Reason == "already_approved":
		return "You already approved this. It is waiting on other approvers."
	default:
		return "You can't approve this: it needs the conversation's owner or someone with the role it asks for."
	}
}

// withoutAllows is opts less the options that approve, which a blocked
// user may not press; refusing stays open.
func withoutAllows(opts []permissionOption) []permissionOption {
	var out []permissionOption
	for _, o := range opts {
		if !strings.HasPrefix(o.Kind, "allow") {
			out = append(out, o)
		}
	}
	return out
}

// maxRawCard caps the raw data a card without a renderer shows.
const maxRawCard = 4000

// rawCard shows a request kind this bridge cannot draw.
func rawCard(kind string, data json.RawMessage, approveURL string) string {
	var pretty bytes.Buffer
	if json.Indent(&pretty, data, "", "  ") != nil {
		pretty.Reset()
		pretty.Write(data)
	}
	raw := pretty.String()
	if len(raw) > maxRawCard {
		raw = raw[:maxRawCard] + "\n…"
	}
	note := "No Emacs card for `" + kind + "` requests; the web UI shows it in full"
	if approveURL != "" {
		note += ": " + approveURL
	}
	return note + ".\n\n```json\n" + raw + "\n```"
}

// prop is one schema property; orderedProps keeps the form's field order.
type prop struct {
	key   string
	value any
}

type orderedProps []prop

func (p orderedProps) MarshalJSON() ([]byte, error) {
	var b strings.Builder
	b.WriteByte('{')
	for i, kv := range p {
		if i > 0 {
			b.WriteByte(',')
		}
		k, _ := json.Marshal(kv.key)
		v, err := json.Marshal(kv.value)
		if err != nil {
			return nil, err
		}
		b.Write(k)
		b.WriteByte(':')
		b.Write(v)
	}
	b.WriteByte('}')
	return []byte(b.String()), nil
}
