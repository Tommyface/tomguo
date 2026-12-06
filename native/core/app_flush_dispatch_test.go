package core

import (
	"testing"
	"time"
)

// 切后台时 Dart 会发 flushCatalog。原实现在 nativeDispatch 里多套了一层
// engine.mu.Lock()，而 flushCatalogSave 内部也要拿同一把锁，同一 goroutine
// 重入普通 Mutex 直接自锁死。这里用 goroutine + 超时把死锁钉死成失败用例。
func TestFlushCatalogDispatchDoesNotDeadlock(t *testing.T) {
	engine := &nativeEngine{
		directory:     t.TempDir(),
		catalogs:      map[string][]nativeDrama{},
		catalogStates: map[string]nativeCatalogState{},
	}
	nativeState.Lock()
	previous := nativeState.engine
	nativeState.engine = engine
	nativeState.Unlock()
	defer func() {
		nativeState.Lock()
		nativeState.engine = previous
		nativeState.Unlock()
	}()

	done := make(chan error, 1)
	go func() {
		_, err := nativeDispatch(nativeInput{Action: "flushCatalog"})
		done <- err
	}()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("flushCatalog 正常返回但带错: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("flushCatalog 在 nativeDispatch 里死锁：重复获取 engine.mu")
	}
}
