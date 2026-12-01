package core

import (
	"context"
	"testing"
)

// 内置源已清空，未安装的站源不应进入预热队列。
func TestWarmCatalogsSkipsUninstalledSources(t *testing.T) {
	engine := &nativeEngine{
		catalogs:      map[string][]nativeDrama{},
		catalogStates: map[string]nativeCatalogState{},
		sourceProbes:  map[string]nativeSourceProbe{},
	}
	results := engine.warmCatalogs(context.Background(), []string{sourceHuangguoAI, sourceYeguo}, false)
	for _, item := range results {
		if item.Source == sourceHuangguoAI || item.Source == sourceYeguo {
			t.Fatalf("未安装的站源不应预热：%#v", item)
		}
	}
}

func TestWarmCatalogsDedupesAndReportsSources(t *testing.T) {
	engine := &nativeEngine{
		catalogs:      map[string][]nativeDrama{},
		catalogStates: map[string]nativeCatalogState{},
		sourceProbes:  map[string]nativeSourceProbe{},
	}
	results := engine.warmCatalogs(context.Background(), []string{"HG", "hg", sourceHuangguoAI}, false)
	seen := map[string]int{}
	for _, item := range results {
		seen[item.Source]++
		if item.ElapsedMS < 0 {
			t.Fatalf("elapsed must be non-negative: %#v", item)
		}
	}
	for source, count := range seen {
		if count > 1 {
			t.Fatalf("站源 %q 重复预热 %d 次：%#v", source, count, results)
		}
	}
}
