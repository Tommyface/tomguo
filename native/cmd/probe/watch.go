package main

import (
	"encoding/json"
	"fmt"
	"time"

	"duanjuapp/native/core"
)

// runWatch 在同一进程里启动站源任务并轮询状态，
// 用来观察检测/更新这类后台任务会不会一直停在准备中。
func runWatch(dir, source, command string) {
	initReq, _ := json.Marshal(map[string]any{"action": "initialize", "directory": dir, "session": "w1", "sequence": 1})
	core.NativeRequest(string(initReq))

	startReq, _ := json.Marshal(map[string]any{
		"action": "sourceJob", "source": source, "command": command,
		"directory": dir, "session": "w1", "sequence": 2,
	})
	fmt.Println("start:", core.NativeRequest(string(startReq)))

	for tick := 0; tick < 20; tick++ {
		time.Sleep(3 * time.Second)
		req, _ := json.Marshal(map[string]any{
			"action": "sourceStatus", "source": source,
			"directory": dir, "session": "w1", "sequence": 100 + tick,
		})
		raw := core.NativeRequest(string(req))
		var parsed struct {
			Data struct {
				Stage   string `json:"stage"`
				Running bool   `json:"running"`
				Count   int    `json:"count"`
				Error   string `json:"error"`
			} `json:"data"`
			OK    bool   `json:"ok"`
			Error string `json:"error"`
		}
		_ = json.Unmarshal([]byte(raw), &parsed)
		fmt.Printf("  t+%02ds stage=%q running=%v count=%d err=%s\n",
			(tick+1)*3, parsed.Data.Stage, parsed.Data.Running, parsed.Data.Count, truncate(parsed.Data.Error, 70))
		if !parsed.Data.Running && tick > 0 {
			break
		}
	}
}

func truncate(text string, limit int) string {
	if len(text) <= limit {
		return text
	}
	return text[:limit]
}
