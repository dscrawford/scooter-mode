package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"slices"
	"strings"
)

// modelCatalog is the slice of GET /models the picker reads.
type modelCatalog struct {
	Default         string              `json:"default"`
	DefaultProvider string              `json:"defaultProvider"`
	Available       []string            `json:"available"`
	Hints           map[string]string   `json:"hints"`
	Providers       map[string][]string `json:"providers"`
}

// defaultValue is the picker entry for the model a run uses when none is picked.
const defaultValue = "default"

// providerLabels name provider tags as people know them; others show verbatim.
var providerLabels = map[string]string{
	"byoc":        "BYO Claude",
	"copilot":     "GitHub Copilot",
	"claude-code": "Claude Code",
	"goose":       "goose",
}

func providerLabel(tag string) string {
	if l, ok := providerLabels[tag]; ok {
		return l
	}
	return tag
}

// picker is the catalog as the session's model option offers it.
type picker struct {
	cat    modelCatalog
	byocUp bool // false while the caller's BYO Claude is enabled but offline
	groups []modelGroup
}

type modelGroup struct {
	provider string // "" when the catalog tags no model
	models   []string
}

// unavailable says why provider can't serve a run now, or "".
func (p *picker) unavailable(provider string) string {
	if provider == "byoc" && !p.byocUp {
		return "BYO Claude isn't connected"
	}
	return ""
}

// loadPicker reads the catalog as conversation id's runs resolve it.
func (a *agent) loadPicker(ctx context.Context, id string) (*picker, error) {
	p := &picker{byocUp: true}
	if err := a.c.call(ctx, "GET", "/models?conversation="+url.QueryEscape(id), nil, &p.cat); err != nil {
		return nil, err
	}
	var st struct {
		Connected bool `json:"connected"`
	}
	// 404: BYO Claude isn't enabled here, so it can't be offline either.
	if err := a.c.call(ctx, "GET", "/remote-agent/status", nil, &st); err == nil {
		p.byocUp = st.Connected
	}
	tagged := false
	for _, m := range p.cat.Available {
		tagged = tagged || len(p.cat.Providers[m]) > 0
	}
	if !tagged {
		if len(p.cat.Available) > 0 {
			p.groups = []modelGroup{{models: p.cat.Available}}
		}
		return p, nil
	}
	idx := map[string]int{}
	add := func(tag, m string) {
		i, ok := idx[tag]
		if !ok {
			i = len(p.groups)
			idx[tag] = i
			p.groups = append(p.groups, modelGroup{provider: tag})
		}
		p.groups[i].models = append(p.groups[i].models, m)
	}
	for _, m := range p.cat.Available {
		tags := p.cat.Providers[m]
		if len(tags) == 0 {
			tags = []string{"other"}
		}
		for _, tag := range tags {
			add(tag, m)
		}
	}
	// The provider serving the default first, as the web picker orders them.
	slices.SortStableFunc(p.groups, func(x, y modelGroup) int {
		rank := func(g modelGroup) int {
			switch g.provider {
			case p.cat.DefaultProvider:
				return 0
			case "other":
				return 2
			}
			return 1
		}
		return rank(x) - rank(y)
	})
	return p, nil
}

// value is the option value for model under provider.
func optionValue(provider, model string) string {
	if provider == "" {
		return model
	}
	return provider + ":" + model
}

// find returns the group offering value (provider-qualified or bare), or false.
func (p *picker) find(value string) (provider, model string, ok bool) {
	tag, m, qualified := strings.Cut(value, ":")
	if !qualified {
		tag, m = "", value
	}
	// Groups are ordered with the default's provider first.
	for _, g := range p.groups {
		if qualified && g.provider != tag {
			continue
		}
		if slices.Contains(g.models, m) {
			return g.provider, m, true
		}
	}
	return "", "", false
}

// defaultName names the model a run will use with nothing picked.
func (p *picker) defaultName() string {
	if p.cat.Default == "" {
		return "Default"
	}
	if p.cat.DefaultProvider != "" {
		return fmt.Sprintf("Default (%s, %s)", p.cat.Default, providerLabel(p.cat.DefaultProvider))
	}
	return fmt.Sprintf("Default (%s)", p.cat.Default)
}

// option is the ACP select for current, the conversation's model or "".
func (p *picker) option(current string) []any {
	if len(p.groups) == 0 {
		return []any{}
	}
	value := defaultValue
	if current != "" {
		value = current
		if !strings.Contains(current, ":") {
			if g, m, ok := p.find(current); ok {
				value = optionValue(g, m)
			}
		}
	}
	entry := func(provider, m string) map[string]any {
		o := map[string]any{"value": optionValue(provider, m), "name": m}
		desc := p.cat.Hints[m]
		if why := p.unavailable(provider); why != "" {
			o["name"] = m + " (unavailable)"
			desc = why
		}
		if desc != "" {
			o["description"] = desc
		}
		return o
	}
	def := map[string]any{"value": defaultValue, "name": p.defaultName(),
		"description": "What a run uses when the conversation has no model picked"}
	var opts []any
	if len(p.groups) == 1 && p.groups[0].provider == "" {
		opts = append(opts, def)
		for _, m := range p.groups[0].models {
			opts = append(opts, entry("", m))
		}
	} else {
		opts = append(opts, map[string]any{"group": defaultValue, "name": "Default",
			"options": []any{def}})
		for _, g := range p.groups {
			var vals []any
			for _, m := range g.models {
				vals = append(vals, entry(g.provider, m))
			}
			opts = append(opts, map[string]any{"group": g.provider, "name": providerLabel(g.provider), "options": vals})
		}
	}
	return []any{map[string]any{
		"id": "model", "name": "Model", "category": "model", "type": "select",
		"currentValue": value, "options": opts,
	}}
}

// configOptions is the session's model picker, or none when the server lists no models.
func (a *agent) configOptions(ctx context.Context, s *session) []any {
	p, err := a.loadPicker(ctx, s.id)
	if err != nil {
		log.Printf("session %s: models: %v", s.id, err)
		return []any{}
	}
	opts := p.option(s.currentModel())
	s.mu.Lock()
	s.shownOptions, _ = json.Marshal(opts)
	s.mu.Unlock()
	return opts
}

// refreshOptions tells the client when the picker changed, as after a
// redeploy moves the default.
func (a *agent) refreshOptions(ctx context.Context, s *session) {
	if a.opts.self {
		return
	}
	s.mu.Lock()
	before := s.shownOptions
	s.mu.Unlock()
	opts := a.configOptions(ctx, s)
	after, _ := json.Marshal(opts)
	if before == nil || len(opts) == 0 || string(before) == string(after) {
		return
	}
	s.out.notify("session/update", map[string]any{"sessionId": s.id,
		"update": update{"sessionUpdate": "config_option_update", "configOptions": opts}})
}

// setModel handles session/set_config_option and session/set_model: the pick
// is saved on the conversation at once (PATCH /conversations/:id/model), or,
// on a server without that route, sent with the next prompt.
func (a *agent) setModel(ctx context.Context, method string, params json.RawMessage) (any, error) {
	var p struct {
		SessionID string `json:"sessionId"`
		ConfigID  string `json:"configId"`
		Value     string `json:"value"`
		ModelID   string `json:"modelId"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return nil, invalid(err)
	}
	s := a.get(p.SessionID)
	if s == nil {
		return nil, invalid(fmt.Errorf("unknown session %s", p.SessionID))
	}
	if a.opts.self {
		return nil, invalid(errors.New("self-access cannot pick a model"))
	}
	value := p.ModelID
	if method == "session/set_config_option" {
		if p.ConfigID != "model" {
			return nil, invalid(fmt.Errorf("unknown config option %s", p.ConfigID))
		}
		value = p.Value
	}
	if value == "" {
		return nil, invalid(errors.New("model required"))
	}
	pk, err := a.loadPicker(ctx, s.id)
	if err != nil {
		return nil, wrap(err)
	}
	provider, model := "", value
	if value == defaultValue {
		if s.currentModel() == "" {
			return a.setModelResult(ctx, method, s), nil
		}
		// No route clears a pick, so pin what the default resolves to.
		provider, model = pk.cat.DefaultProvider, pk.cat.Default
	} else if g, m, ok := pk.find(value); ok {
		provider, model = g, m
	} else if model != pk.cat.Default {
		return nil, invalid(fmt.Errorf("unknown model %s", value))
	}
	if why := pk.unavailable(provider); why != "" {
		return nil, invalid(fmt.Errorf("%s: %s", model, why))
	}
	if err := s.patchModel(ctx, optionValue(provider, model)); err != nil {
		return nil, err
	}
	return a.setModelResult(ctx, method, s), nil
}

func (a *agent) setModelResult(ctx context.Context, method string, s *session) any {
	if method == "session/set_model" {
		return map[string]any{}
	}
	return map[string]any{"configOptions": a.configOptions(ctx, s)}
}

// patchModel saves value ("[provider:]model") on the conversation; a server
// without the route gets it with the next prompt instead.
func (s *session) patchModel(ctx context.Context, value string) error {
	resp, err := s.c.doWith(ctx, "PATCH", s.path("/model"), map[string]string{"model": value}, nil)
	if err != nil {
		return wrap(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
	var e struct {
		Error string `json:"error"`
	}
	_ = json.Unmarshal(body, &e)
	s.mu.Lock()
	defer s.mu.Unlock()
	switch {
	case resp.StatusCode/100 == 2:
		s.model, s.convModel = "", value
		return nil
	case resp.StatusCode == http.StatusNotFound && e.Error == "":
		// The route's own 404 names the conversation; a bare one is an
		// older server without it.
		s.model = value
		return nil
	}
	if e.Error == "" {
		e.Error = resp.Status
	}
	return invalid(fmt.Errorf("model not changed: %s", e.Error))
}

// conversationModel reads the model the conversation was created with.
func (a *agent) conversationModel(ctx context.Context, id string) string {
	var conv struct {
		Model string `json:"model"`
	}
	if err := a.c.call(ctx, "GET", "/conversations/"+url.PathEscape(id), nil, &conv); err != nil {
		return ""
	}
	return conv.Model
}

func newID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// postAgui starts a run as the web UI does, carrying the picked model and any
// content parts. The run streams back through the integrity log; this only
// watches the response for a failure before the run starts.
func (s *session) postAgui(ctx context.Context, t *turn, content any, model string) error {
	return s.postAguiWith(ctx, t, content, model, 0)
}

// postAguiWith is postAgui at a queue priority; t may be nil for a steer.
func (s *session) postAguiWith(ctx context.Context, t *turn, content any, model string, priority int) error {
	body := map[string]any{
		"threadId": s.id, "runId": newID(),
		"messages": []any{map[string]any{"id": newID(), "role": "user", "content": content}},
	}
	if priority != 0 {
		body["priority"] = priority
	}
	var extra map[string]string
	if model != "" {
		extra = map[string]string{"X-Agent-Model": model}
	}
	resp, err := s.c.doWith(ctx, "POST", "/agui", body, extra)
	if err != nil {
		return err
	}
	if resp.StatusCode/100 != 2 {
		resp.Body.Close()
		return fmt.Errorf("POST /agui: %s", resp.Status)
	}
	go func() {
		defer resp.Body.Close()
		_ = sseEach(resp.Body, func(data []byte) bool {
			var ev aguiEvent
			if json.Unmarshal(data, &ev) != nil {
				return true
			}
			switch ev.Type {
			case "RUN_STARTED":
				// The integrity stream carries the rest.
				return false
			case "RUN_ERROR":
				s.mu.Lock()
				if t != nil && s.turn == t && !t.started {
					s.finishLocked(turnResult{err: errors.New(ev.Message)})
				}
				s.mu.Unlock()
				return false
			}
			return true
		})
	}()
	return nil
}

// sessionResult answers session/new, load and resume, with the model picker.
func (a *agent) sessionResult(ctx context.Context, s *session, withID bool) map[string]any {
	res := map[string]any{}
	if withID {
		res["sessionId"] = s.id
	}
	if a.opts.self {
		return res
	}
	if model := a.conversationModel(ctx, s.id); model != "" {
		s.mu.Lock()
		s.convModel = model
		s.mu.Unlock()
	}
	res["configOptions"] = a.configOptions(ctx, s)
	return res
}
