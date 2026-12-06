package core

import (
	"testing"
	"time"
)

func TestModuleRankingBoardFromIDParsesWithoutRunningModuleJS(t *testing.T) {
	moduleRegistry.Lock()
	moduleRegistry.modules["rankdemo"] = &jsModule{manifest: moduleManifest{ID: "rankdemo", Name: "演示榜"}}
	moduleRegistry.Unlock()
	defer func() {
		moduleRegistry.Lock()
		delete(moduleRegistry.modules, "rankdemo")
		moduleRegistry.Unlock()
	}()

	started := time.Now()
	board, found := moduleRankingBoardFromID("rankdemo-hot-drama")
	if elapsed := time.Since(started); elapsed > 100*time.Millisecond {
		t.Fatalf("解析动态榜单板耗时 %v，说明这条路径又在跑模块 JS", elapsed)
	}
	if !found {
		t.Fatal("动态榜单板应按 <source>-<category> 直接解析出来")
	}
	if board.ID != "rankdemo-hot-drama" || board.Source != "rankdemo" || board.path != "hot-drama" {
		t.Fatalf("榜单板解析错误：%+v", board)
	}
	if _, ok := moduleRankingBoardFromID("rankdemo-"); ok {
		t.Fatal("分类为空的榜单板应被拒绝")
	}
	if _, ok := moduleRankingBoardFromID("rankdemo"); ok {
		t.Fatal("只有站源没有分类的榜单板应被拒绝")
	}
	if _, ok := moduleRankingBoardFromID("missing-hot"); ok {
		t.Fatal("未安装模块的榜单板应被拒绝")
	}
}

func TestModuleRankingBoardFromIDKeepsBuiltinBoards(t *testing.T) {
	board, found := findRankingBoard("hongguo-hot")
	if !found {
		t.Skip("内置榜单表为空，跳过")
	}
	resolved, ok := moduleRankingBoardFromID("hongguo-hot")
	if !ok || resolved.ID != board.ID {
		t.Fatalf("内置榜单板应优先返回原板：%+v", resolved)
	}
}
