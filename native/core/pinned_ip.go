package core

import (
	"context"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

type pinnedIPPool struct {
	mu      sync.Mutex
	suffix  []string
	ips     []string
	index   int
	updated time.Time
	client  *http.Client
}

var nativePinnedIPPool = &pinnedIPPool{
	suffix: []string{".ccwu.cc"},
	client: &http.Client{Timeout: 8 * time.Second},
}

func (pool *pinnedIPPool) matches(host string) bool {
	host = strings.ToLower(host)
	for _, suffix := range pool.suffix {
		if strings.HasSuffix(host, suffix) {
			return true
		}
	}
	return false
}

func (pool *pinnedIPPool) refreshLocked() {
	if time.Since(pool.updated) < time.Hour && len(pool.ips) > 0 {
		return
	}
	var collected []string
	for _, source := range []string{"ct", "cmcc", "cu"} {
		response, err := pool.client.Get("https://cf.090227.xyz/" + source)
		if err != nil || response.StatusCode != http.StatusOK {
			if response != nil {
				response.Body.Close()
			}
			continue
		}
		body, readErr := io.ReadAll(io.LimitReader(response.Body, 65536))
		response.Body.Close()
		if readErr != nil {
			continue
		}
		for _, line := range strings.Split(string(body), "\n") {
			candidate := strings.TrimSpace(strings.SplitN(line, "#", 2)[0])
			if candidate != "" && net.ParseIP(candidate) != nil {
				collected = append(collected, candidate)
			}
		}
		if len(collected) > 0 {
			break
		}
	}
	if len(collected) > 0 {
		pool.ips = collected
		pool.index = 0
		pool.updated = time.Now()
	}
}

func (pool *pinnedIPPool) pick(host string) string {
	if !pool.matches(host) {
		return ""
	}
	pool.mu.Lock()
	defer pool.mu.Unlock()
	pool.refreshLocked()
	if len(pool.ips) == 0 {
		return ""
	}
	address := pool.ips[pool.index%len(pool.ips)]
	pool.index++
	return address
}

func pinnedDialContext(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, splitErr := net.SplitHostPort(address)
	if splitErr == nil {
		if pinned := nativePinnedIPPool.pick(host); pinned != "" {
			address = net.JoinHostPort(pinned, port)
		}
	}
	dialer := &net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second}
	return dialer.DialContext(ctx, network, address)
}
