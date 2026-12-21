// Package power 提供宿主机按需防休眠控制器（ADR-08）。
//
// 行为契约：
//   - 当存在任意活跃会话（state ∈ {running, waiting_review, waiting_ui}）时，立即持有防休眠断言；
//   - 当活跃会话数归零后，等待可配置宽限期（默认 5 分钟）再自动释放，避免任务间隙反复拉起子进程；
//   - macOS 使用系统自带 `caffeinate -i -w <pipid_pid>`，Linux 等平台提供无副作用 no-op 实现。
package power

import (
	"errors"
	"io"
	"log/slog"
	"sync"
	"time"
)

const defaultIdleGrace = 5 * time.Minute

// Assertion 表示一个已持有的底层防休眠断言句柄。
type Assertion interface {
	Release() error
}

// AssertionFactory 创建底层防休眠断言（macOS 默认拉起 caffeinate，非 macOS 为 no-op）。
type AssertionFactory func() (Assertion, error)

// Options 配置按需防休眠控制器的启用开关、空闲宽限期与日志器。
type Options struct {
	Enabled   bool
	IdleGrace time.Duration
	Factory   AssertionFactory
	Logger    *slog.Logger
}

// SleepGuard 按活跃会话计数管理防休眠断言的按需获取与宽限期释放（并发安全）。
type SleepGuard struct {
	enabled   bool
	idleGrace time.Duration
	factory   AssertionFactory
	logger    *slog.Logger

	mu          sync.Mutex
	activeCount int
	assertion   Assertion
	graceTimer  *time.Timer
	graceGen    uint64
	closed      bool
}

// NewSleepGuard 创建按需防休眠控制器。
func NewSleepGuard(opts Options) *SleepGuard {
	if opts.IdleGrace <= 0 {
		opts.IdleGrace = defaultIdleGrace
	}
	if opts.Factory == nil {
		opts.Factory = defaultAssertionFactory
	}
	if opts.Logger == nil {
		opts.Logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	return &SleepGuard{
		enabled:   opts.Enabled,
		idleGrace: opts.IdleGrace,
		factory:   opts.Factory,
		logger:    opts.Logger,
	}
}

// SetActiveCount 更新当前处于活跃/待审/待确认状态的会话数量。
func (g *SleepGuard) SetActiveCount(n int) error {
	if n < 0 {
		n = 0
	}

	g.mu.Lock()
	defer g.mu.Unlock()

	if !g.enabled || g.closed {
		g.activeCount = n
		return nil
	}

	g.activeCount = n
	if n > 0 {
		// 取消尚未触发的宽限期释放定时器。
		g.cancelTimerLocked()
		if g.assertion != nil {
			return nil
		}
		a, err := g.factory()
		if err != nil {
			g.logger.Warn("acquire sleep prevention assertion failed", "err", err)
			return err
		}
		g.assertion = a
		g.logger.Info("sleep prevention acquired", "activeSessions", n)
		return nil
	}

	// 活跃会话数归零：若当前持有断言且尚未安排宽限期释放，则启动定时器。
	if g.assertion != nil && g.graceTimer == nil {
		g.graceGen++
		gen := g.graceGen
		g.graceTimer = time.AfterFunc(g.idleGrace, func() {
			g.releaseIfIdle(gen)
		})
		g.logger.Debug("scheduled sleep prevention release", "idleGrace", g.idleGrace.String())
	}
	return nil
}

// IsPrevented 返回当前是否正持有有效的防休眠断言（用于填充 host.status.sleepPrevented）。
func (g *SleepGuard) IsPrevented() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.assertion != nil
}

// Close 立即取消宽限期定时器并释放防休眠断言（宿主机守护进程退出时调用）。
func (g *SleepGuard) Close() error {
	g.mu.Lock()
	g.closed = true
	g.cancelTimerLocked()
	a := g.assertion
	g.assertion = nil
	g.mu.Unlock()

	if a == nil {
		return nil
	}
	if err := a.Release(); err != nil {
		g.logger.Warn("release sleep prevention on close failed", "err", err)
		return err
	}
	g.logger.Info("sleep prevention released on close")
	return nil
}

func (g *SleepGuard) releaseIfIdle(gen uint64) {
	g.mu.Lock()
	if g.closed || g.activeCount > 0 || g.graceGen != gen {
		g.mu.Unlock()
		return
	}
	g.graceTimer = nil
	a := g.assertion
	g.assertion = nil
	g.mu.Unlock()

	if a == nil {
		return
	}
	if err := a.Release(); err != nil {
		g.logger.Warn("release sleep prevention after idle grace failed", "err", err)
		return
	}
	g.logger.Info("sleep prevention released after idle grace")
}

func (g *SleepGuard) cancelTimerLocked() {
	if g.graceTimer != nil {
		g.graceTimer.Stop()
		g.graceTimer = nil
		g.graceGen++
	}
}

type noopAssertion struct{}

func (noopAssertion) Release() error { return nil }

// ErrSleepAssertionUnavailable 在平台工具缺失时可用于标识断言不可用。
var ErrSleepAssertionUnavailable = errors.New("power: sleep assertion unavailable")
