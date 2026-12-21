package agent

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
)

// DefaultMaxJSONLLineBytes 为 ADR-06 规定的单行 JSONL 安全上限（16MB，防 OOM）。
const DefaultMaxJSONLLineBytes = 16 * 1024 * 1024

type lineCapReader struct {
	src       io.Reader
	remaining int
}

func (l *lineCapReader) reset(n int) {
	l.remaining = n
}

func (l *lineCapReader) Read(p []byte) (int, error) {
	if l.remaining <= 0 {
		return 0, ErrLineTooLong
	}
	if len(p) > l.remaining {
		p = p[:l.remaining]
	}
	n, err := l.src.Read(p)
	l.remaining -= n
	return n, err
}

// JSONLReader 严格按 ASCII LF（'\n'，0x0A）切分 Pi RPC stdout 流（ADR-06）。
//
// 关键不变量：
//   - 使用 bufio.Reader.ReadBytes('\n')，绝不使用 bufio.Scanner（无 64KB 限制，也不误拆 U+2028/U+2029）；
//   - 通过底层单行字节预算与长度双保险将每行内存严格封顶在 maxBytes（默认 16MB），防止恶意/异常无换行输出导致 OOM；
//   - 仅剥离行尾 \n 与可选 \r，跳过纯空行，完整保留字符串内部的 \u2028 与 \u2029。
type JSONLReader struct {
	capSrc   *lineCapReader
	br       *bufio.Reader
	maxBytes int
	eof      bool
}

// NewJSONLReader 创建严格 '\n' 分帧的 JSONL 读取器（maxBytes <= 0 时默认 16MB）。
func NewJSONLReader(r io.Reader, maxBytes int) *JSONLReader {
	if maxBytes <= 0 {
		maxBytes = DefaultMaxJSONLLineBytes
	}
	capSrc := &lineCapReader{src: r, remaining: maxBytes + 1}
	return &JSONLReader{
		capSrc:   capSrc,
		br:       bufio.NewReaderSize(capSrc, 64*1024),
		maxBytes: maxBytes,
	}
}

// NextRecord 读取下一条非空 JSONL 原始字节切片（不含行尾 \r\n），遇 EOF 返回 io.EOF。
func (j *JSONLReader) NextRecord() ([]byte, error) {
	if j.eof {
		return nil, io.EOF
	}

	for {
		// 为本行分配 maxBytes + 2 预算（容许完整 maxBytes 正文 + 可选 \r\n）。
		j.capSrc.reset(j.maxBytes + 2)
		line, err := j.br.ReadBytes('\n')
		if errors.Is(err, ErrLineTooLong) {
			return nil, fmt.Errorf("%w: exceeded %d bytes", ErrLineTooLong, j.maxBytes)
		}
		if err != nil && !errors.Is(err, io.EOF) {
			return nil, err
		}
		if errors.Is(err, io.EOF) {
			j.eof = true
		}

		// 仅剥离行尾 ASCII LF 与可选 CR，绝不触碰 U+2028/U+2029。
		line = bytes.TrimSuffix(line, []byte{'\n'})
		line = bytes.TrimSuffix(line, []byte{'\r'})

		if len(line) > j.maxBytes {
			return nil, fmt.Errorf("%w: record size %d > %d", ErrLineTooLong, len(line), j.maxBytes)
		}

		if len(bytes.TrimSpace(line)) == 0 {
			if j.eof {
				return nil, io.EOF
			}
			continue
		}
		return line, nil
	}
}
