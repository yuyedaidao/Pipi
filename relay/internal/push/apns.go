package push

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

const (
	// Apple 官方 Sandbox 与 Production APNs HTTP/2 网关地址。
	DefaultAPNsSandboxURL    = "https://api.sandbox.push.apple.com"
	DefaultAPNsProductionURL = "https://api.push.apple.com"

	defaultAPNsTimeout = 10 * time.Second
)

// ErrUnregisteredToken 表示 Apple APNs 返回 HTTP 410（设备卸载/关闭推送导致 Token 永久失效）。
var ErrUnregisteredToken = errors.New("apns: device token unregistered (HTTP 410)")

// Sender 定义向 Apple APNs 投递单条脱敏通知的接口，便于解耦与单测打桩。
type Sender interface {
	Send(ctx context.Context, env, bundleID, deviceToken string, payload APNsPayload) error
}

// APNsClientOptions 配置 APNs HTTP/2 客户端的网关地址与底层 http.Client。
type APNsClientOptions struct {
	SandboxURL    string
	ProductionURL string
	HTTPClient    *http.Client
}

// APNsClient 使用 Go 标准库 HTTP/2 直连 Apple Sandbox / Production APNs 网关。
type APNsClient struct {
	signer        *Signer
	sandboxURL    string
	productionURL string
	httpClient    *http.Client
}

// NewAPNsClient 创建基于 HTTP/2 与 ES256 缓存 JWT 的 APNs 客户端。
func NewAPNsClient(signer *Signer, opts APNsClientOptions) (*APNsClient, error) {
	if signer == nil {
		return nil, errors.New("apns signer is required")
	}
	if opts.SandboxURL == "" {
		opts.SandboxURL = DefaultAPNsSandboxURL
	}
	if opts.ProductionURL == "" {
		opts.ProductionURL = DefaultAPNsProductionURL
	}
	httpClient := opts.HTTPClient
	if httpClient == nil {
		var tr *http.Transport
		if defTr, ok := http.DefaultTransport.(*http.Transport); ok {
			tr = defTr.Clone()
		} else {
			tr = &http.Transport{}
		}
		tr.ForceAttemptHTTP2 = true
		httpClient = &http.Client{
			Transport: tr,
			Timeout:   defaultAPNsTimeout,
		}
	}
	return &APNsClient{
		signer:        signer,
		sandboxURL:    strings.TrimRight(opts.SandboxURL, "/"),
		productionURL: strings.TrimRight(opts.ProductionURL, "/"),
		httpClient:    httpClient,
	}, nil
}

// Send 按 apnsEnv（sandbox / production）将脱敏通知载荷经 HTTP/2 投递至 Apple APNs。
func (c *APNsClient) Send(ctx context.Context, env, bundleID, deviceToken string, payload APNsPayload) error {
	var baseURL string
	switch env {
	case "sandbox":
		baseURL = c.sandboxURL
	case "production":
		baseURL = c.productionURL
	default:
		return fmt.Errorf("unsupported apnsEnv %q", env)
	}

	jwt, err := c.signer.Token()
	if err != nil {
		return fmt.Errorf("obtain apns jwt: %w", err)
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("marshal apns payload: %w", err)
	}

	endpoint := baseURL + "/3/device/" + deviceToken
	// #nosec G704 -- baseURL is restricted to configured Apple APNs sandbox/production endpoints.
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("build apns request: %w", err)
	}
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("apns-topic", bundleID)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	req.Header.Set("content-type", "application/json")

	// #nosec G704 -- target host is strictly controlled by baseURL.
	resp, err := c.httpClient.Do(req)
	if err != nil {
		// 仅返回脱敏网络错误，严禁将包含 deviceToken 的完整 URL 透出到日志。
		return fmt.Errorf("apns http request failed (env=%s): %w", env, sanitizeURLError(err, deviceToken))
	}
	defer func() {
		if closeErr := resp.Body.Close(); closeErr != nil {
			return
		}
	}()

	if resp.StatusCode == http.StatusOK {
		if _, copyErr := io.Copy(io.Discard, io.LimitReader(resp.Body, 1024)); copyErr != nil {
			return nil
		}
		return nil
	}

	var apnsErr struct {
		Reason string `json:"reason"`
	}
	rawResp, readErr := io.ReadAll(io.LimitReader(resp.Body, 4096))
	if readErr == nil && len(rawResp) > 0 {
		if unmarshalErr := json.Unmarshal(rawResp, &apnsErr); unmarshalErr != nil {
			apnsErr.Reason = ""
		}
	}

	if resp.StatusCode == http.StatusGone {
		return fmt.Errorf("%w: reason=%s", ErrUnregisteredToken, apnsErr.Reason)
	}
	return fmt.Errorf("apns rejected push (env=%s status=%d reason=%q)", env, resp.StatusCode, apnsErr.Reason)
}

func sanitizeURLError(err error, deviceToken string) error {
	if err == nil || deviceToken == "" {
		return err
	}
	msg := strings.ReplaceAll(err.Error(), deviceToken, "[REDACTED_TOKEN]")
	return errors.New(msg)
}
