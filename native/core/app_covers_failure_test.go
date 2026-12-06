package core

import (
	"errors"
	"testing"
)

func TestNativeCoverFailureKind(t *testing.T) {
	cases := []struct {
		name  string
		err   error
		cover string
		want  string
	}{
		{"空海报地址", errors.New("海报地址无效"), "", coverFailureMissing},
		{"超时", errors.New("context deadline exceeded"), "https://pic.adjykj.com/a.jpg", coverFailureTimeout},
		{"408", errors.New("海报请求失败：HTTP 408"), "https://x.com/a.jpg", coverFailureTimeout},
		{"地址格式错", errors.New("海报地址无效"), "ftp://x/a.jpg", coverFailureInvalid},
		{"不是图片", errors.New("站源未返回有效海报"), "https://x.com/a.jpg", coverFailureInvalid},
		{"文件过大", errors.New("海报文件过大"), "https://x.com/a.jpg", coverFailureInvalid},
		{"403", errors.New("海报请求失败：HTTP 403"), "https://x.com/a.jpg", coverFailureRequest},
		{"连接失败", errors.New("dial tcp: connection refused"), "https://x.com/a.jpg", coverFailureRequest},
	}
	for _, c := range cases {
		if got := nativeCoverFailureKind(c.err, c.cover); got != c.want {
			t.Errorf("%s：得到 %q，期望 %q", c.name, got, c.want)
		}
	}
}

func TestNativeCoverFailureKindNoError(t *testing.T) {
	if got := nativeCoverFailureKind(nil, "https://x.com/a.jpg"); got != "" {
		t.Fatalf("无错误时应返回空，得到 %q", got)
	}
	if got := nativeCoverFailureKind(nil, ""); got != coverFailureMissing {
		t.Fatalf("空地址即使无错误也应是 missing_cover，得到 %q", got)
	}
}
