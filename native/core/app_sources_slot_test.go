package core

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// 站源任务必须排队执行：一次点「更新」会把所有源拉起来，
// 不限并发会互相抢带宽、最后每个都撞超时。
func TestSourceTaskSlotsLimitConcurrency(t *testing.T) {
	if cap(sourceTaskSlots) != 3 {
		t.Fatalf("并发闸门容量应为 3，实际 %d", cap(sourceTaskSlots))
	}
	var peak, live int32
	var wg sync.WaitGroup
	for i := 0; i < 9; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			select {
			case sourceTaskSlots <- struct{}{}:
				defer func() { <-sourceTaskSlots }()
			case <-ctx.Done():
				return
			}
			cur := atomic.AddInt32(&live, 1)
			for {
				old := atomic.LoadInt32(&peak)
				if cur <= old || atomic.CompareAndSwapInt32(&peak, old, cur) {
					break
				}
			}
			time.Sleep(20 * time.Millisecond)
			atomic.AddInt32(&live, -1)
		}()
	}
	wg.Wait()
	if peak > 3 {
		t.Fatalf("同时运行数超过闸门：peak=%d", peak)
	}
	if peak < 2 {
		t.Fatalf("闸门没有并行度，peak=%d", peak)
	}
}
