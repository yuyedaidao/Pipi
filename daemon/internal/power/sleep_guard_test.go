package power

import (
	"runtime"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakeAssertion struct {
	released atomic.Int32
}

func (f *fakeAssertion) Release() error {
	f.released.Add(1)
	return nil
}

func TestSleepGuardAcquireGraceCancelAndAutoRelease(t *testing.T) {
	var acquired atomic.Int32
	var lastMu sync.Mutex
	var last *fakeAssertion

	guard := NewSleepGuard(Options{
		Enabled:   true,
		IdleGrace: 80 * time.Millisecond,
		Factory: func() (Assertion, error) {
			acquired.Add(1)
			fa := &fakeAssertion{}
			lastMu.Lock()
			last = fa
			lastMu.Unlock()
			return fa, nil
		},
	})
	defer func() {
		if err := guard.Close(); err != nil {
			t.Errorf("close guard: %v", err)
		}
	}()

	// 活跃会话 0 -> 1 立即获取防休眠断言。
	if err := guard.SetActiveCount(1); err != nil {
		t.Fatalf("SetActiveCount(1): %v", err)
	}
	if !guard.IsPrevented() || acquired.Load() != 1 {
		t.Fatalf("expected prevented=true acquired=1, got prevented=%v acquired=%d", guard.IsPrevented(), acquired.Load())
	}

	// 活跃会话 1 -> 2 复用现有断言，不重复创建。
	if err := guard.SetActiveCount(2); err != nil {
		t.Fatalf("SetActiveCount(2): %v", err)
	}
	if acquired.Load() != 1 {
		t.Fatalf("expected no duplicate assertion, acquired=%d", acquired.Load())
	}

	// 归零后在宽限期内重新活跃：应取消释放并继续保持同一断言。
	if err := guard.SetActiveCount(0); err != nil {
		t.Fatalf("SetActiveCount(0): %v", err)
	}
	time.Sleep(30 * time.Millisecond)
	if err := guard.SetActiveCount(1); err != nil {
		t.Fatalf("SetActiveCount(1) within grace: %v", err)
	}
	time.Sleep(80 * time.Millisecond)
	if !guard.IsPrevented() || acquired.Load() != 1 {
		t.Fatalf("expected assertion kept when reactivated before grace elapsed")
	}

	// 再次归零并等待超过宽限期：应自动释放。
	if err := guard.SetActiveCount(0); err != nil {
		t.Fatalf("SetActiveCount(0) final: %v", err)
	}
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) && guard.IsPrevented() {
		time.Sleep(10 * time.Millisecond)
	}
	if guard.IsPrevented() {
		t.Fatal("expected sleep prevention released after idle grace")
	}
	lastMu.Lock()
	rel := last.released.Load()
	lastMu.Unlock()
	if rel != 1 {
		t.Fatalf("expected assertion Release() called once, got %d", rel)
	}
}

func TestSleepGuardDisabledAndConcurrentClose(t *testing.T) {
	var called atomic.Int32
	disabled := NewSleepGuard(Options{
		Enabled: false,
		Factory: func() (Assertion, error) {
			called.Add(1)
			return &fakeAssertion{}, nil
		},
	})
	if err := disabled.SetActiveCount(3); err != nil {
		t.Fatalf("disabled SetActiveCount: %v", err)
	}
	if disabled.IsPrevented() || called.Load() != 0 {
		t.Fatal("disabled guard must not acquire assertions")
	}

	// 并发压力测试（-race）。
	guard := NewSleepGuard(Options{
		Enabled:   true,
		IdleGrace: 20 * time.Millisecond,
		Factory: func() (Assertion, error) {
			return &fakeAssertion{}, nil
		},
	})
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				if err := guard.SetActiveCount((id + j) % 3); err != nil {
					t.Errorf("concurrent SetActiveCount: %v", err)
				}
				_ = guard.IsPrevented()
			}
		}(i)
	}
	wg.Wait()
	if err := guard.Close(); err != nil {
		t.Fatalf("Close guard: %v", err)
	}
	if guard.IsPrevented() {
		t.Fatal("expected IsPrevented=false after Close")
	}
}

func TestSleepGuardDarwinCaffeinateSmoke(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("darwin-only caffeinate smoke test")
	}
	guard := NewSleepGuard(Options{
		Enabled:   true,
		IdleGrace: time.Minute,
	})
	if err := guard.SetActiveCount(1); err != nil {
		t.Fatalf("acquire real caffeinate: %v", err)
	}
	if !guard.IsPrevented() {
		t.Fatal("expected caffeinate assertion active")
	}
	if err := guard.Close(); err != nil {
		t.Fatalf("release real caffeinate: %v", err)
	}
	if guard.IsPrevented() {
		t.Fatal("expected caffeinate assertion released after Close")
	}
}
