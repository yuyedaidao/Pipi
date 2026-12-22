//go:build !darwin

package power

type noopAssertion struct{}

func (noopAssertion) Release() error { return nil }

// defaultAssertionFactory 在非 macOS（如 Linux VPS/开发机）提供无副作用 no-op 实现。
func defaultAssertionFactory() (Assertion, error) {
	return noopAssertion{}, nil
}
