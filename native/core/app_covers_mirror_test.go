package core

import "testing"

func TestNativeCoverMirrorAddresses(t *testing.T) {
	cases := []struct {
		name   string
		input  string
		expect int
		first  string
	}{
		{
			name:   "黄果首选 host 换出两个镜像",
			input:  "https://pic.adjykj.com/upload_01/upload/x.jpg?auth_key=1-0-0-abc",
			expect: 3,
			first:  "https://pic.adjykj.com/upload_01/upload/x.jpg?auth_key=1-0-0-abc",
		},
		{
			name:   "镜像 host 也能换",
			input:  "https://new.adjykj.com/a.jpg?auth_key=1",
			expect: 3,
			first:  "https://new.adjykj.com/a.jpg?auth_key=1",
		},
		{
			name:   "无关 host 不动",
			input:  "https://www.zywest263.com/upload/x.jpg",
			expect: 1,
			first:  "https://www.zywest263.com/upload/x.jpg",
		},
		{
			name:   "相对地址不动",
			input:  "/upload/x.jpg",
			expect: 1,
			first:  "/upload/x.jpg",
		},
	}
	for _, c := range cases {
		got := nativeCoverMirrorAddresses(c.input)
		if len(got) != c.expect {
			t.Fatalf("%s：期望 %d 个候选，实际 %d（%v）", c.name, c.expect, len(got), got)
		}
		if got[0] != c.first {
			t.Fatalf("%s：首个候选应为原地址，实际 %s", c.name, got[0])
		}
	}
}

func TestNativeCoverMirrorKeepsQuery(t *testing.T) {
	got := nativeCoverMirrorAddresses("https://pic.adjykj.com/p/x.jpg?auth_key=1796526701-0-0-hash")
	for _, address := range got {
		if !hasSuffix(address, "auth_key=1796526701-0-0-hash") {
			t.Fatalf("镜像地址丢了签名参数：%s", address)
		}
	}
	if got[1] != "https://new.adjykj.com/p/x.jpg?auth_key=1796526701-0-0-hash" {
		t.Fatalf("第二个候选不对：%s", got[1])
	}
}

func hasSuffix(s, suffix string) bool {
	return len(s) >= len(suffix) && s[len(s)-len(suffix):] == suffix
}
