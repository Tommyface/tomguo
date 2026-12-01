package main

import (
	"encoding/json"
	"fmt"
	"os"
	"time"

	"duanjuapp/native/core"
)

func call(dir string, seq int, input map[string]any) string {
	input["directory"] = dir
	input["session"] = "p1"
	input["sequence"] = seq
	raw, _ := json.Marshal(input)
	start := time.Now()
	out := core.NativeRequest(string(raw))
	fmt.Printf("[seq %d %v] %.2fs -> %.160s\n", seq, input["action"], time.Since(start).Seconds(), out)
	return out
}

func main() {
	dir := os.Args[1]
	call(dir, 1, map[string]any{"action": "initialize"})
	call(dir, 2, map[string]any{"action": "installModule", "modulePath": dir + "/jinpai-1.0.0.zip"})
	// 模拟首页同时抓目录（网络慢源），再并发查 modules。
	go call(dir, 3, map[string]any{"action": "catalog", "source": "jinpai", "page": 1})
	go call(dir, 4, map[string]any{"action": "catalog", "source": "jinpai", "page": 2})
	time.Sleep(200 * time.Millisecond)
	call(dir, 5, map[string]any{"action": "modules"})
	time.Sleep(30 * time.Second)
	fmt.Println("done")
}
