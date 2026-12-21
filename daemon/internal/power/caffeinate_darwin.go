//go:build darwin

package power

import (
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"sync"
	"syscall"
)

type caffeinateAssertion struct {
	cmd  *exec.Cmd
	once sync.Once
}

// defaultAssertionFactory 在 macOS 上拉起 `caffeinate -i -w <pipid_pid>` 防止空闲休眠。
// 使用 -w 绑定当前进程 PID，即使 pipid 异常崩溃 macOS 也会自动回收 caffeinate 断言。
func defaultAssertionFactory() (Assertion, error) {
	pidStr := strconv.Itoa(os.Getpid())
	// #nosec G204 -- 固定系统绝对路径 /usr/bin/caffeinate，参数仅含当前进程整数 PID
	cmd := exec.Command("/usr/bin/caffeinate", "-i", "-w", pidStr)
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start caffeinate: %w", err)
	}
	return &caffeinateAssertion{cmd: cmd}, nil
}

func (c *caffeinateAssertion) Release() error {
	var releaseErr error
	c.once.Do(func() {
		if c.cmd == nil || c.cmd.Process == nil {
			return
		}
		if err := c.cmd.Process.Signal(syscall.SIGTERM); err != nil && err.Error() != "os: process already finished" {
			releaseErr = err
		}
		if err := c.cmd.Wait(); err != nil {
			// SIGTERM 终止子进程会返回非零退出码，属于正常释放路径。
			if releaseErr == nil {
				return
			}
		}
	})
	return releaseErr
}
