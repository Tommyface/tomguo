package main

import (
	"encoding/json"
	"fmt"
	"sync"
	"time"

	"duanjuapp/native/core"
)

// runConcurrent 按真机 Flutter 侧的行为并发发起请求：
// 管理动作与数据请求同时打进来，用来看核心会不会互相等锁。
func runConcurrent(dir string, specs []string) {
	initReq, _ := json.Marshal(map[string]any{"action": "initialize", "directory": dir, "session": "c1", "sequence": 1})
	core.NativeRequest(string(initReq))

	var wg sync.WaitGroup
	var mu sync.Mutex
	type result struct {
		label string
		took  time.Duration
		out   string
	}
	results := make([]result, 0, len(specs))
	for index, spec := range specs {
		var input map[string]any
		if json.Unmarshal([]byte(spec), &input) != nil {
			continue
		}
		input["directory"] = dir
		input["session"] = fmt.Sprintf("c%d", index)
		input["sequence"] = index + 1
		raw, _ := json.Marshal(input)
		label := fmt.Sprint(input["action"])
		if source, ok := input["source"]; ok {
			label = fmt.Sprintf("%v/%v", label, source)
		}
		wg.Add(1)
		go func(raw, label string) {
			defer wg.Done()
			start := time.Now()
			out := core.NativeRequest(raw)
			mu.Lock()
			results = append(results, result{label: label, took: time.Since(start), out: out})
			mu.Unlock()
		}(string(raw), label)
	}
	done := make(chan struct{})
	go func() { wg.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(120 * time.Second):
		fmt.Println("CONCURRENT_STUCK 120s")
	}
	for _, item := range results {
		text := item.out
		if len(text) > 110 {
			text = text[:110]
		}
		fmt.Printf("%-34s %8.2fs  %s\n", item.label, item.took.Seconds(), text)
	}
}
