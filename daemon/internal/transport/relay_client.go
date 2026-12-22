// Package transport 提供 pipid 连接 pipi-relay 的出站 HTTP（配对/吊销/健康检查）与 WSS 密文通道客户端。
package transport

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/coder/websocket"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	defaultHTTPTimeout    = 35 * time.Second
	defaultWSReadLimit    = 4 * 1024 * 1024 // 4MB，与 pipi-relay 保持一致
	maxHTTPResponseBytes  = 256 * 1024
)

// RelayAPIError 表示 pipi-relay 返回的结构化 HTTP 错误响应。
type RelayAPIError struct {
	StatusCode int
	Code       string
	Message    string
}

func (e *RelayAPIError) Error() string {
	if e.Code != "" {
		return fmt.Sprintf("relay api error (status=%d code=%s): %s", e.StatusCode, e.Code, e.Message)
	}
	return fmt.Sprintf("relay api error (status=%d): %s", e.StatusCode, e.Message)
}

// HealthzResponse 对应 GET /healthz 响应体。
type HealthzResponse struct {
	OK          bool   `json:"ok"`
	Version     string `json:"version"`
	APNsEnabled bool   `json:"apnsEnabled"`
	TS          int64  `json:"ts"`
}

// CreatePairRequest 对应 POST /v1/pair/create 请求体。
type CreatePairRequest struct {
	HostID       string `json:"hostId"`
	HostName     string `json:"hostName"`
	OS           string `json:"os"`
	HostPubKey   string `json:"hostPubKey"`
	PairCodeHash string `json:"pairCodeHash"`
}

// CreatePairResponse 对应 POST /v1/pair/create 响应体。
type CreatePairResponse struct {
	SlotID         string `json:"slotId"`
	HostID         string `json:"hostId"`
	ExpiresAt      int64  `json:"expiresAt"`
	RelayHostToken string `json:"relayHostToken,omitempty"`
}

// PairClaimView 对应宿主机长轮询 GET /v1/pair/poll 返回的移动端配对包。
type PairClaimView struct {
	DeviceID     string `json:"deviceId"`
	DeviceName   string `json:"deviceName"`
	BundleID     string `json:"bundleId"`
	DevicePubKey string `json:"devicePubKey"`
	Proof        string `json:"proof"`
	ClaimedAt    int64  `json:"claimedAt"`
}

// PollPairResponse 对应 GET /v1/pair/poll 响应体。
type PollPairResponse struct {
	Status    string         `json:"status"`
	SlotID    string         `json:"slotId"`
	ExpiresAt int64          `json:"expiresAt"`
	Claim     *PairClaimView `json:"claim,omitempty"`
}

// ConfirmPairRequest 对应 POST /v1/pair/confirm 请求体。
type ConfirmPairRequest struct {
	SlotID   string `json:"slotId"`
	DeviceID string `json:"deviceId"`
	Approved bool   `json:"approved"`
}

// ConfirmPairResponse 对应 POST /v1/pair/confirm 响应体。
type ConfirmPairResponse struct {
	OK        bool   `json:"ok"`
	HostID    string `json:"hostId"`
	DeviceID  string `json:"deviceId"`
	Rejected  bool   `json:"rejected,omitempty"`
	Destroyed bool   `json:"destroyed,omitempty"`
}

// RelayClient 封装 pipid 与 pipi-relay 之间的 HTTP/WSS 通信。
type RelayClient struct {
	baseURL    string
	httpClient *http.Client
}

// NewRelayClient 创建指向指定 relayURL（http/https）的中继客户端。
func NewRelayClient(relayURL string, httpClient *http.Client) (*RelayClient, error) {
	trimmed := strings.TrimRight(strings.TrimSpace(relayURL), "/")
	u, err := url.Parse(trimmed)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, fmt.Errorf("invalid relay url %q", relayURL)
	}
	if httpClient == nil {
		httpClient = &http.Client{Timeout: defaultHTTPTimeout}
	}
	return &RelayClient{
		baseURL:    trimmed,
		httpClient: httpClient,
	}, nil
}

// Healthz 探测 pipi-relay 在线状态与版本信息。
func (c *RelayClient) Healthz(ctx context.Context) (HealthzResponse, error) {
	var out HealthzResponse
	if err := c.doJSON(ctx, http.MethodGet, "/healthz", "", nil, &out); err != nil {
		return HealthzResponse{}, err
	}
	return out, nil
}

// CreatePairSlot 向 pipi-relay 申请一次性配对槽位（5 分钟 TTL）。
func (c *RelayClient) CreatePairSlot(ctx context.Context, req CreatePairRequest, hostToken string) (CreatePairResponse, error) {
	var out CreatePairResponse
	if err := c.doJSON(ctx, http.MethodPost, "/v1/pair/create", hostToken, req, &out); err != nil {
		return CreatePairResponse{}, err
	}
	return out, nil
}

// PollPairSlot 长轮询等待 iOS 扫码提交配对认证包。
func (c *RelayClient) PollPairSlot(ctx context.Context, slotID, hostToken string) (PollPairResponse, error) {
	if strings.TrimSpace(slotID) == "" {
		return PollPairResponse{}, errors.New("slotId is required")
	}
	path := "/v1/pair/poll?slotId=" + url.QueryEscape(slotID)
	var out PollPairResponse
	if err := c.doJSON(ctx, http.MethodGet, path, hostToken, nil, &out); err != nil {
		return PollPairResponse{}, err
	}
	return out, nil
}

// ConfirmPairSlot 向 pipi-relay 确认或拒绝本次配对。
func (c *RelayClient) ConfirmPairSlot(ctx context.Context, req ConfirmPairRequest, hostToken string) (ConfirmPairResponse, error) {
	var out ConfirmPairResponse
	if err := c.doJSON(ctx, http.MethodPost, "/v1/pair/confirm", hostToken, req, &out); err != nil {
		return ConfirmPairResponse{}, err
	}
	return out, nil
}

// RevokeDevice 通知 pipi-relay 吊销指定设备的中继令牌、清理其 APNs 注册并断开在线 WS。
func (c *RelayClient) RevokeDevice(ctx context.Context, deviceID, hostToken string) error {
	if strings.TrimSpace(deviceID) == "" {
		return errors.New("deviceId is required")
	}
	return c.doJSON(ctx, http.MethodPost, "/v1/devices/revoke", hostToken, map[string]string{
		"deviceId": deviceID,
	}, nil)
}

// RelayWSConn 封装宿主机出站到 pipi-relay /v1/ws 的 E2EE 外层信封连接。
type RelayWSConn struct {
	ws *websocket.Conn
}

// DialWS 建立宿主机出站 WSS 连接（仅需出站 443，无需宿主机开放入站端口）。
func (c *RelayClient) DialWS(ctx context.Context, hostToken string) (*RelayWSConn, error) {
	if strings.TrimSpace(hostToken) == "" {
		return nil, errors.New("relay host token is required to dial /v1/ws")
	}
	wsURL := c.baseURL + "/v1/ws"
	switch {
	case strings.HasPrefix(wsURL, "https://"):
		wsURL = "wss://" + strings.TrimPrefix(wsURL, "https://")
	case strings.HasPrefix(wsURL, "http://"):
		wsURL = "ws://" + strings.TrimPrefix(wsURL, "http://")
	}

	ws, resp, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPClient: c.httpClient,
		HTTPHeader: http.Header{
			"Authorization": []string{"Bearer " + hostToken},
		},
	})
	if err != nil {
		if resp != nil {
			return nil, fmt.Errorf("dial relay ws failed (status=%d): %w", resp.StatusCode, err)
		}
		return nil, fmt.Errorf("dial relay ws failed: %w", err)
	}
	ws.SetReadLimit(defaultWSReadLimit)
	return &RelayWSConn{ws: ws}, nil
}

// SendEnvelope 发送一条已加密的外层 E2EE 信封。
func (w *RelayWSConn) SendEnvelope(ctx context.Context, env protocol.OuterE2EEEnvelope) error {
	if err := env.Validate(); err != nil {
		return fmt.Errorf("invalid outer envelope: %w", err)
	}
	raw, err := json.Marshal(env)
	if err != nil {
		return fmt.Errorf("marshal outer envelope: %w", err)
	}
	return w.SendRawFrame(ctx, raw)
}

// SendRawFrame 直接发送已编码的 UTF-8 JSON 文本帧。
func (w *RelayWSConn) SendRawFrame(ctx context.Context, raw []byte) error {
	if w == nil || w.ws == nil {
		return errors.New("relay ws connection is closed")
	}
	return w.ws.Write(ctx, websocket.MessageText, raw)
}

// Ping 发送协议层 WebSocket Ping 并等待对端 Pong 响应（用于 20s/60s 保活探测）。
func (w *RelayWSConn) Ping(ctx context.Context) error {
	if w == nil || w.ws == nil {
		return errors.New("relay ws connection is closed")
	}
	return w.ws.Ping(ctx)
}

// ReadRawFrame 从中继读取一条原始 UTF-8 JSON 文本帧（外层 E2EE 帧或控制错误帧）。
func (w *RelayWSConn) ReadRawFrame(ctx context.Context) ([]byte, error) {
	msgType, data, err := w.ws.Read(ctx)
	if err != nil {
		return nil, err
	}
	if msgType != websocket.MessageText {
		return nil, fmt.Errorf("unexpected websocket message type: %v", msgType)
	}
	return data, nil
}

// Close 优雅关闭底层 WebSocket 连接。
func (w *RelayWSConn) Close(reason string) error {
	if w == nil || w.ws == nil {
		return nil
	}
	return w.ws.Close(websocket.StatusNormalClosure, reason)
}

func (c *RelayClient) doJSON(ctx context.Context, method, path, bearer string, reqBody, respOut any) error {
	var bodyReader io.Reader
	if reqBody != nil {
		encoded, err := json.Marshal(reqBody)
		if err != nil {
			return fmt.Errorf("marshal request %s %s: %w", method, path, err)
		}
		bodyReader = bytes.NewReader(encoded)
	}

	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, bodyReader)
	if err != nil {
		return fmt.Errorf("build request %s %s: %w", method, path, err)
	}
	if reqBody != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("relay request %s %s failed: %w", method, path, err)
	}
	defer func() {
		if closeErr := resp.Body.Close(); closeErr != nil {
			return
		}
	}()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxHTTPResponseBytes+1))
	if err != nil {
		return fmt.Errorf("read relay response %s %s: %w", method, path, err)
	}
	if len(raw) > maxHTTPResponseBytes {
		return fmt.Errorf("relay response %s %s exceeds size limit", method, path)
	}

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errBody struct {
			Code    string `json:"code"`
			Message string `json:"message"`
		}
		if unmarshalErr := json.Unmarshal(raw, &errBody); unmarshalErr != nil {
			errBody.Message = strings.TrimSpace(string(raw))
		}
		return &RelayAPIError{
			StatusCode: resp.StatusCode,
			Code:       errBody.Code,
			Message:    errBody.Message,
		}
	}

	if respOut != nil && len(raw) > 0 {
		if err := json.Unmarshal(raw, respOut); err != nil {
			return fmt.Errorf("decode relay response %s %s: %w", method, path, err)
		}
	}
	return nil
}
