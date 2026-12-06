package core

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func (d *Downloader) loadRankingCache() {
	cache := &d.rankings
	cache.pages, cache.pending = map[string]rankingPage{}, map[string]*rankingCall{}
	file, err := os.Open(filepath.Join(d.cfg.dataDir, "rankings.json"))
	if err != nil {
		return
	}
	defer file.Close()
	body, err := io.ReadAll(io.LimitReader(file, (8<<20)+1))
	if err != nil || len(body) > 8<<20 {
		return
	}
	var pages map[string]rankingPage
	if json.Unmarshal(body, &pages) != nil {
		return
	}
	for key, page := range pages {
		board, valid := findRankingBoard(page.BoardID)
		age := time.Since(page.FetchedAt)
		if !valid || !nativeSourceAvailable(board.Source) || page.Page < 1 || page.Page > 500 ||
			key != page.BoardID+":"+strconv.Itoa(page.Page) || age < 0 || age >= 24*time.Hour || len(page.Items) > 100 {
			continue
		}
		valid = true
		for _, item := range page.Items {
			if sourceFromDramaID(item.Drama.ID) != board.Source || item.Rank < 1 {
				valid = false
				break
			}
		}
		if valid && len(cache.pages) < 128 {
			cache.pages[key] = page
		}
	}
}

func (d *Downloader) writeRankingCacheLocked() {
	if d.cfg.dataDir == "" {
		return
	}
	body, err := json.Marshal(d.rankings.pages)
	if err == nil && len(body) <= 8<<20 {
		_ = writeNativeCacheFile(filepath.Join(d.cfg.dataDir, "rankings.json"), body)
	}
}

func moduleRankingBoardFromID(id string) (rankingBoard, bool) {
	if board, found := findRankingBoard(id); found {
		return board, true
	}
	source, ok := moduleRankingBoardSource(id)
	if !ok || id == source || !strings.HasPrefix(id, source+"-") {
		return rankingBoard{}, false
	}
	category := strings.TrimPrefix(id, source+"-")
	if category == "" {
		return rankingBoard{}, false
	}
	return rankingBoard{
		ID: id, Source: source, Name: category,
		Description: source + "站点「" + category + "」实时顺序。",
		path:        category,
	}, true
}

func (engine *nativeEngine) nativeRanking(ctx context.Context, input nativeInput) (any, error) {
	// 内置板查表；模块榜单板的 ID 就是 <source>-<category>，直接从字符串
	// 拆出站源与分类。这里绝不跑模块 JS：串行探测所有模块的 categories
	// 会被慢源单次 60 秒拖住，榜单页就一直停在「正在更新」。
	board, found := moduleRankingBoardFromID(input.Board)
	if !found || !nativeSourceAvailable(board.Source) {
		return nil, errNativeBuildSource
	}
	if input.Page < 1 || input.Page > 500 {
		return nil, errors.New("榜单页码无效")
	}
	page, err := engine.downloader.loadRankingPage(ctx, board, input.Page, input.Force)
	if err != nil {
		return nil, err
	}
	type item struct {
		Rank   int         `json:"rank"`
		Drama  nativeDrama `json:"drama"`
		Metric string      `json:"metric,omitempty"`
	}
	items := make([]item, 0, len(page.Items))
	engine.mu.Lock()
	defer engine.mu.Unlock()
	library := map[string]nativeDrama{}
	for _, drama := range engine.catalogs[board.Source] {
		library[drama.ID] = drama
	}
	for _, row := range page.Items {
		drama := nativeNormalize(row.Drama)
		if old, found := library[drama.ID]; found {
			drama = mergeNativeDrama(old, drama)
		}
		items = append(items, item{Rank: row.Rank, Drama: drama, Metric: row.Metric})
	}
	return map[string]any{"boardId": page.BoardID, "page": page.Page, "items": items,
		"hasMore": page.HasMore, "totalPages": page.TotalPages, "updatedText": page.UpdatedText,
		"fetchedAt": page.FetchedAt, "stale": page.Stale, "warning": page.Warning}, nil
}
