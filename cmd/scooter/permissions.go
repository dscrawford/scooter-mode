package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

// kindPermissionAsk is the one card every provider's permission rules raise
// (scooter_broker_lib/permission_asks.py).
const kindPermissionAsk = "permissions.ask"

// askAheadPrefix opens the message of a card the agent raised before it
// needed the capability; its data does not say so.
const askAheadPrefix = "The agent asks ahead for"

// permissionAsk is a permissions.ask card's data.
type permissionAsk struct {
	Provider string `json:"provider"`
	What     string `json:"what"`
	Once     bool   `json:"once"`
	Needs    []struct {
		Capability  string                     `json:"capability"`
		Description string                     `json:"description"`
		Scope       map[string]json.RawMessage `json:"scope"`
		TTL         int                        `json:"ttl"`
	} `json:"needs"`
}

// askDuration writes seconds as the broker does: 1h, 90m, 2d.
func askDuration(seconds int) string {
	for _, u := range []struct {
		unit string
		size int
	}{{"d", 86400}, {"h", 3600}, {"m", 60}} {
		if seconds >= u.size && seconds%u.size == 0 {
			return fmt.Sprintf("%d%s", seconds/u.size, u.unit)
		}
	}
	return fmt.Sprintf("%ds", seconds)
}

// scopeText is a need's scope as the broker writes it: k = "v", sorted.
func scopeText(scope map[string]json.RawMessage) string {
	keys := make([]string, 0, len(scope))
	for k := range scope {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	parts := make([]string, 0, len(keys))
	for _, k := range keys {
		var compact bytes.Buffer
		if json.Compact(&compact, scope[k]) != nil {
			compact.Reset()
			compact.Write(scope[k])
		}
		parts = append(parts, k+" = "+compact.String())
	}
	if len(parts) == 0 {
		return "everywhere"
	}
	return strings.Join(parts, ", ")
}

// permissionAskText renders a permission ask: what the agent wants, at
// which scope, for how long, and why.
func permissionAskText(in interrupt) (title, body string) {
	var a permissionAsk
	if json.Unmarshal(in.Metadata.Data, &a) != nil || a.Provider == "" || len(a.Needs) == 0 {
		return "", ""
	}
	ahead := strings.HasPrefix(in.Message, askAheadPrefix)
	// One duration for all, named by the approve option; else each its ttl,
	// which is what the broker grants a blocked request.
	allowFor := ""
	for _, o := range in.Metadata.Options {
		if d, ok := strings.CutPrefix(o.Name, "Allow for "); ok && o.OptionID == "approve" && d != "the times above" {
			allowFor = d
		}
	}
	var caps []string
	var b strings.Builder
	if ahead {
		b.WriteString("_Asked ahead: the agent is not blocked, it asks before it needs this._\n\n")
	}
	b.WriteString("**Capabilities**")
	for _, n := range a.Needs {
		caps = append(caps, a.Provider+":"+n.Capability)
		fmt.Fprintf(&b, "\n- `%s:%s`", a.Provider, n.Capability)
		if d := strings.TrimSuffix(n.Description, "."); d != "" {
			fmt.Fprintf(&b, ": %s", d)
		}
		fmt.Fprintf(&b, "\n  at `%s`", scopeText(n.Scope))
		if allowFor == "" && n.TTL > 0 {
			fmt.Fprintf(&b, ", for up to %s", askDuration(n.TTL))
		}
	}
	b.WriteString("\n\n")
	if allowFor != "" {
		fmt.Fprintf(&b, "Allowing lasts %s, in this conversation only.", allowFor)
	} else {
		b.WriteString("Allowing lasts the times above, in this conversation only.")
	}
	if a.Once {
		b.WriteString(" Allow once lets only this one retry through.")
	}
	// The message's tail is the agent's reason and the provider's detail.
	if _, rest, ok := strings.Cut(in.Message, "\n\n"); ok && strings.TrimSpace(rest) != "" {
		b.WriteString("\n\n" + strings.TrimSpace(rest))
	}
	if ahead {
		title = "Ask ahead: " + strings.Join(caps, ", ")
	} else {
		title = fmt.Sprintf("%s needs approval for %s", a.Provider, a.What)
	}
	return title, b.String()
}

// maxField caps one field of a card drawn without a renderer.
const maxField = 300

// genericCard draws a request kind this bridge has no renderer for: the
// message, then the data's fields, then where to see it in full.
func genericCard(in interrupt, approveURL string) (title, body string) {
	title, rest, _ := strings.Cut(strings.TrimSpace(in.Message), "\n")
	title = strings.TrimSuffix(strings.TrimSpace(title), ":")
	var b strings.Builder
	if rest = strings.TrimSpace(rest); rest != "" {
		b.WriteString(rest + "\n\n")
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(in.Metadata.Data, &fields) == nil && len(fields) > 0 {
		keys := make([]string, 0, len(fields))
		for k := range fields {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		b.WriteString("**Details**")
		for _, k := range keys {
			fmt.Fprintf(&b, "\n- %s: %s", k, fieldText(fields[k]))
		}
		b.WriteString("\n\n")
	} else if t := strings.TrimSpace(string(in.Metadata.Data)); t != "" && t != "null" {
		fmt.Fprintf(&b, "**Details**: %s\n\n", fieldText(in.Metadata.Data))
	}
	b.WriteString("No Emacs card for `" + in.Metadata.Kind + "` requests; the web UI shows it in full")
	if approveURL != "" {
		b.WriteString(": " + approveURL)
	}
	b.WriteString(".")
	if title == "" {
		title = "Approve this " + in.Metadata.Kind + " request?"
	}
	return title, b.String()
}

// fieldText is one data field: a string as is, anything else as compact JSON.
func fieldText(raw json.RawMessage) string {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return truncate(s)
	}
	var compact bytes.Buffer
	if json.Compact(&compact, raw) != nil {
		return truncate(string(raw))
	}
	return "`" + truncate(compact.String()) + "`"
}

func truncate(s string) string {
	if r := []rune(s); len(r) > maxField {
		return string(r[:maxField]) + "…"
	}
	return s
}
