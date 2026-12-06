package core

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

const samplePlaylist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1.0,\nseg-1.ts\n#EXT-X-ENDLIST\n"

func newPlaylistServer(t *testing.T) (*httptest.Server, *int32) {
	t.Helper()
	var hits int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		atomic.AddInt32(&hits, 1)
		switch request.URL.Path {
		case "/ok.m3u8":
			writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			_, _ = io.WriteString(writer, samplePlaylist)
		case "/deny.m3u8":
			writer.WriteHeader(http.StatusForbidden)
			_, _ = io.WriteString(writer, "<html>该集需要会员</html>")
		default:
			http.NotFound(writer, request)
		}
	}))
	t.Cleanup(server.Close)
	return server, &hits
}

func TestNativeFetchPlaylistReturnsBody(t *testing.T) {
	engine, err := newNativeEngine(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	server, hits := newPlaylistServer(t)
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.server.Close()

	body, err := stream.nativeFetchPlaylist(context.Background(), providerMedia{URL: server.URL + "/ok.m3u8", Referer: server.URL + "/"})
	if err != nil {
		t.Fatalf("预取播放列表失败：%v", err)
	}
	if !strings.HasPrefix(strings.TrimSpace(body), "#EXTM3U") {
		t.Fatalf("预取内容不是播放列表：%q", body)
	}
	if got := atomic.LoadInt32(hits); got != 1 {
		t.Fatalf("期望 1 次上游请求，实际 %d", got)
	}
}

func TestNativeFetchPlaylistReportsUpstreamRejection(t *testing.T) {
	engine, err := newNativeEngine(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	server, _ := newPlaylistServer(t)
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.server.Close()

	_, err = stream.nativeFetchPlaylist(context.Background(), providerMedia{URL: server.URL + "/deny.m3u8"})
	if err == nil {
		t.Fatal("上游 403 时应返回错误，让播放页显示具体原因")
	}
	if strings.TrimSpace(err.Error()) == "" {
		t.Fatal("错误文案不能为空")
	}
}

func TestNativeOpenServesPrefetchedPlaylistWithoutUpstreamHit(t *testing.T) {
	engine, err := newNativeEngine(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	server, hits := newPlaylistServer(t)
	stream, err := newNativeStreamServer(engine.downloader)
	if err != nil {
		t.Fatal(err)
	}
	defer stream.server.Close()

	body, err := stream.nativeFetchPlaylist(context.Background(), providerMedia{URL: server.URL + "/ok.m3u8"})
	if err != nil {
		t.Fatal(err)
	}
	address, token := stream.nativeOpen(providerMedia{URL: server.URL + "/ok.m3u8", Playlist: body})
	defer stream.nativeRelease(token)
	response, err := http.Get(address)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	payload, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusOK {
		t.Fatalf("代理返回 %d", response.StatusCode)
	}
	if !strings.HasPrefix(strings.TrimSpace(string(payload)), "#EXTM3U") {
		t.Fatalf("代理未返回播放列表：%q", payload)
	}
	if got := atomic.LoadInt32(hits); got != 1 {
		t.Fatalf("预取后代理不应再请求上游，上游请求 %d 次", got)
	}
}

func TestMediaLooksLikePlaylist(t *testing.T) {
	cases := []struct {
		media providerMedia
		want  bool
	}{
		{providerMedia{URL: "https://a.test/x.m3u8?token=1"}, true},
		{providerMedia{URL: "https://a.test/x.mp4"}, false},
		{providerMedia{URL: "https://a.test/play", Playlist: "#EXTM3U"}, true},
	}
	for _, item := range cases {
		if got := mediaLooksLikePlaylist(item.media); got != item.want {
			t.Fatalf("%s 判定错误：期望 %v 实际 %v", item.media.URL, item.want, got)
		}
	}
}
