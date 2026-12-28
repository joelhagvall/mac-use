package main

import (
	"bufio"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/phanngoc/browser-ai/internal/browser"
	"github.com/phanngoc/browser-ai/internal/cdp"
	"github.com/phanngoc/browser-ai/internal/chrome"
	"github.com/phanngoc/browser-ai/internal/snapshot"
)

type targetInfo struct {
	TargetID string `json:"targetId"`
	Type     string `json:"type"`
	Title    string `json:"title"`
	URL      string `json:"url"`
}

type reqMsg struct {
	Op     string `json:"op"`
	Needle string `json:"needle,omitempty"`
	Label  string `json:"label,omitempty"`
}

type respMsg struct {
	OK    bool   `json:"ok"`
	Out   string `json:"out,omitempty"`
	Count int    `json:"count,omitempty"`
	Error string `json:"error,omitempty"`
}

func listPageTargets(ctx context.Context, conn *cdp.Conn) ([]targetInfo, error) {
	raw, err := conn.Call(ctx, "", "Target.getTargets", nil)
	if err != nil {
		return nil, err
	}
	var res struct {
		TargetInfos []targetInfo `json:"targetInfos"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return nil, err
	}
	out := make([]targetInfo, 0, len(res.TargetInfos))
	for _, t := range res.TargetInfos {
		if t.Type == "page" {
			out = append(out, t)
		}
	}
	return out, nil
}

func main() {
	port := flag.Int("port", 9222, "Chrome remote debugging port")
	flag.Parse()

	ctx := context.Background()
	att, err := chrome.Attach(ctx, fmt.Sprintf("http://127.0.0.1:%d", *port))
	if err != nil {
		fmt.Fprintf(os.Stderr, "attach error: %v\n", err)
		os.Exit(1)
	}
	defer att.Close()

	browsers := map[string]*browser.Browser{}
	lastPages := map[string]*snapshot.Page{}
	var targets []targetInfo

	refreshTargets := func() error {
		tctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		ts, err := listPageTargets(tctx, att.Conn)
		if err != nil {
			return err
		}
		targets = ts
		return nil
	}
	if err := refreshTargets(); err != nil {
		fmt.Fprintf(os.Stderr, "getTargets error: %v\n", err)
		os.Exit(1)
	}

	getBrowser := func(t targetInfo) (*browser.Browser, error) {
		if b, ok := browsers[t.TargetID]; ok {
			return b, nil
		}
		actx, cancel := context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
		sess, err := att.Conn.AttachExisting(actx, t.TargetID)
		if err != nil {
			return nil, err
		}
		b, err := browser.NewOnSession(actx, sess, "", browser.Options{Width: 1280, Height: 900})
		if err != nil {
			return nil, err
		}
		browsers[t.TargetID] = b
		return b, nil
	}

	findTarget := func(needle string) (targetInfo, bool) {
		for _, t := range targets {
			if strings.Contains(t.URL, needle) {
				return t, true
			}
		}
		return targetInfo{}, false
	}

	enc := json.NewEncoder(os.Stdout)
	_ = enc.Encode(map[string]any{"ready": true, "version": att.Version.Product})

	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1024*1024), 8*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" {
			continue
		}
		var req reqMsg
		if err := json.Unmarshal([]byte(line), &req); err != nil {
			_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
			continue
		}
		opCtx, cancel := context.WithTimeout(ctx, 25*time.Second)
		switch req.Op {
		case "refresh":
			if err := refreshTargets(); err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
			} else {
				_ = enc.Encode(respMsg{OK: true, Count: len(targets)})
			}
		case "tabs":
			ts, err := listPageTargets(opCtx, att.Conn)
			if err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
			} else {
				targets = ts
				var sb strings.Builder
				for i, t := range ts {
					fmt.Fprintf(&sb, "%d\t%s\t%s\n", i, t.Title, t.URL)
				}
				_ = enc.Encode(respMsg{OK: true, Count: len(ts), Out: sb.String()})
			}
		case "rtt":
			t, ok := findTarget(req.Needle)
			if !ok {
				_ = enc.Encode(respMsg{OK: false, Error: "target not found: " + req.Needle})
				break
			}
			b, err := getBrowser(t)
			if err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
				break
			}
			raw, err := b.Session().Evaluate(opCtx, "1", false)
			if err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
				break
			}
			s := strings.TrimSpace(string(raw))
			_ = enc.Encode(respMsg{OK: s == "1", Out: s})
		case "observe":
			t, ok := findTarget(req.Needle)
			if !ok {
				_ = enc.Encode(respMsg{OK: false, Error: "target not found: " + req.Needle})
				break
			}
			b, err := getBrowser(t)
			if err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
				break
			}
			p, _, err := b.Observe(opCtx)
			if err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
				break
			}
			lastPages[t.TargetID] = p
			out, _ := json.Marshal(p)
			_ = enc.Encode(respMsg{OK: true, Out: string(out)})
		case "toggle":
			t, ok := findTarget(req.Needle)
			if !ok {
				_ = enc.Encode(respMsg{OK: false, Error: "target not found: " + req.Needle})
				break
			}
			b, err := getBrowser(t)
			if err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
				break
			}
			p := lastPages[t.TargetID]
			if p == nil {
				p, _, err = b.Observe(opCtx)
				if err != nil {
					_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
					break
				}
			}
			label := req.Label
			if label == "" {
				label = "Live Alerts"
			}
			var act *snapshot.Action
			for i := range p.Actions {
				if p.Actions[i].Kind == "click" && strings.Contains(p.Actions[i].Label, label) {
					act = &p.Actions[i]
					break
				}
			}
			if act == nil {
				_ = enc.Encode(respMsg{OK: false, Error: "action not found: " + label})
				break
			}
			if _, err := b.Act(opCtx, *act, p, ""); err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
				break
			}
			p2, _, err := b.Observe(opCtx)
			if err != nil {
				_ = enc.Encode(respMsg{OK: false, Error: err.Error()})
				break
			}
			lastPages[t.TargetID] = p2
			out, _ := json.Marshal(p2)
			_ = enc.Encode(respMsg{OK: true, Out: string(out)})
		case "parallel_4":
			matched := make([]targetInfo, 0, 4)
			for _, t := range targets {
				if strings.Contains(t.URL, req.Needle) {
					matched = append(matched, t)
					if len(matched) == 4 {
						break
					}
				}
			}
			bs := make([]*browser.Browser, len(matched))
			var attachErr error
			for i, t := range matched {
				b, err := getBrowser(t)
				if err != nil {
					attachErr = err
					break
				}
				bs[i] = b
			}
			if attachErr != nil {
				_ = enc.Encode(respMsg{OK: false, Error: attachErr.Error()})
				break
			}
			outs := make([]string, len(bs))
			errs := make([]error, len(bs))
			var wg sync.WaitGroup
			for i, b := range bs {
				wg.Add(1)
				go func(idx int, br *browser.Browser) {
					defer wg.Done()
					p, _, err := br.Observe(opCtx)
					if err != nil {
						errs[idx] = err
						return
					}
					raw, _ := json.Marshal(p)
					outs[idx] = string(raw)
				}(i, b)
			}
			wg.Wait()
			var firstErr error
			for _, e := range errs {
				if e != nil {
					firstErr = e
					break
				}
			}
			if firstErr != nil {
				_ = enc.Encode(respMsg{OK: false, Error: firstErr.Error()})
			} else {
				_ = enc.Encode(respMsg{OK: true, Count: len(outs), Out: strings.Join(outs, "\n---\n")})
			}
		default:
			_ = enc.Encode(respMsg{OK: false, Error: "unknown op: " + req.Op})
		}
		cancel()
	}
}
