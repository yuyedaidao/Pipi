package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"runtime"
	"strings"
	"time"

	qrcode "github.com/skip2/go-qrcode"

	"github.com/yuyedaidao/Pipi/daemon/internal/config"
	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

type pairJSONEvent struct {
	Type       string   `json:"type"`
	Link       string   `json:"link,omitempty"`
	QRLines    []string `json:"qrLines,omitempty"`
	QRWidth    int      `json:"qrWidth,omitempty"`
	QRHeight   int      `json:"qrHeight,omitempty"`
	ExpiresAt  int64    `json:"expiresAt,omitempty"`
	HostID     string   `json:"hostId,omitempty"`
	HostName   string   `json:"hostName,omitempty"`
	RelayURL   string   `json:"relayUrl,omitempty"`
	DeviceID   string   `json:"deviceId,omitempty"`
	DeviceName string   `json:"deviceName,omitempty"`
	Error      string   `json:"error,omitempty"`
}

func emitPairJSONEvent(w io.Writer, ev pairJSONEvent) error {
	raw, err := json.Marshal(ev)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	_, err = w.Write(raw)
	return err
}

func renderCompactTerminalQR(content string) ([]string, int, error) {
	qr, err := qrcode.New(content, qrcode.Low)
	if err != nil {
		return nil, 0, fmt.Errorf("generate compact qr: %w", err)
	}
	qr.DisableBorder = true
	bitmap := qr.Bitmap()
	if len(bitmap) == 0 {
		return nil, 0, errors.New("generated qr bitmap is empty")
	}

	const quiet = 1
	modSize := len(bitmap) + quiet*2
	isDark := func(y, x int) bool {
		by := y - quiet
		bx := x - quiet
		if by < 0 || by >= len(bitmap) || bx < 0 || bx >= len(bitmap[by]) {
			return false
		}
		return bitmap[by][bx]
	}

	lines := make([]string, 0, (modSize+1)/2)
	for y := 0; y < modSize; y += 2 {
		var b strings.Builder
		b.WriteString("\x1b[30;47m")
		for x := 0; x < modSize; x++ {
			top := isDark(y, x)
			bottom := false
			if y+1 < modSize {
				bottom = isDark(y+1, x)
			}
			switch {
			case top && bottom:
				b.WriteRune('█')
			case top && !bottom:
				b.WriteRune('▀')
			case !top && bottom:
				b.WriteRune('▄')
			default:
				b.WriteRune(' ')
			}
		}
		b.WriteString("\x1b[0m")
		lines = append(lines, b.String())
	}
	return lines, modSize, nil
}

func runPair(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipid pair", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		configPath string
		relayURL   string
		relayAlias string
		noQR       bool
		jsonEvents bool
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.StringVar(&relayURL, "relay-url", "", "override relay.url from config")
	fs.StringVar(&relayAlias, "relay", "", "alias for --relay-url")
	fs.BoolVar(&noQR, "no-qr", false, "skip ASCII QR rendering (print pairing link and summary only)")
	fs.BoolVar(&jsonEvents, "json-events", false, "emit newline-delimited JSON pairing events on stdout")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	fail := func(msg string) int {
		if jsonEvents {
			if emitErr := emitPairJSONEvent(stdout, pairJSONEvent{Type: "error", Error: msg}); emitErr != nil {
				writeErrf(stderr, "pipid pair: %s\n", msg)
			}
		} else {
			writeErrf(stderr, "pipid pair: %s\n", msg)
		}
		return 1
	}

	cfg, kp, err := config.LoadOrInit(configPath)
	if err != nil {
		return fail(fmt.Sprintf("load config failed: %v", err))
	}
	if relayURL != "" {
		cfg.Relay.URL = relayURL
	} else if relayAlias != "" {
		cfg.Relay.URL = relayAlias
	}

	hostToken, err := config.LoadRelayToken(cfg.Relay.TokenPath)
	if err != nil {
		return fail(fmt.Sprintf("load relay token failed: %v", err))
	}

	redactor := config.NewRedactingHandler(
		slog.NewJSONHandler(stderr, &slog.HandlerOptions{Level: slog.LevelWarn}),
		hostToken,
	)
	logger := slog.New(redactor)

	st, err := store.Open(cfg.DBPath())
	if err != nil {
		return fail(fmt.Sprintf("open sqlite store failed: %v", err))
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			logger.Warn("close sqlite store error", "err", closeErr)
		}
	}()

	client, err := transport.NewRelayClient(cfg.Relay.URL, nil)
	if err != nil {
		return fail(err.Error())
	}

	pairCode, err := crypto.GeneratePairCode()
	if err != nil {
		return fail(fmt.Sprintf("generate pair code failed: %v", err))
	}
	redactor.AddSecret(pairCode)

	pairCodeHash, err := crypto.HashPairCode(pairCode)
	if err != nil {
		return fail(fmt.Sprintf("hash pair code failed: %v", err))
	}

	hostOS := runtime.GOOS
	if hostOS != "darwin" && hostOS != "linux" {
		hostOS = "linux"
	}

	slotResp, err := client.CreatePairSlot(ctx, transport.CreatePairRequest{
		HostID:       cfg.Host.ID,
		HostName:     cfg.Host.Name,
		OS:           hostOS,
		HostPubKey:   kp.PublicKeyBase64URL(),
		PairCodeHash: pairCodeHash,
	}, hostToken)
	if err != nil {
		logger.Error("create pairing slot failed", "hostId", cfg.Host.ID, "err", err)
		return fail(fmt.Sprintf("failed to create pairing slot on relay: %v", err))
	}

	// 宿主机首次向中继注册时持久化 0600 relayHostToken。
	if slotResp.RelayHostToken != "" {
		hostToken = slotResp.RelayHostToken
		redactor.AddSecret(hostToken)
		if err = config.SaveRelayToken(cfg.Relay.TokenPath, hostToken); err != nil {
			return fail(fmt.Sprintf("save relay host token failed: %v", err))
		}
	}

	relayURLCopy := cfg.Relay.URL
	qrPayload := protocol.QRPairingPayload{
		V:          protocol.ProtocolVersion,
		HostID:     cfg.Host.ID,
		HostName:   cfg.Host.Name,
		OS:         hostOS,
		RelayURL:   &relayURLCopy,
		DirectURL:  nil,
		HostPubKey: kp.PublicKeyBase64URL(),
		PairCode:   pairCode,
		ExpiresAt:  slotResp.ExpiresAt,
	}
	if err = qrPayload.Validate(); err != nil {
		return fail(fmt.Sprintf("invalid qr payload: %v", err))
	}

	deepLink, err := protocol.EncodeCompactPairingLink(qrPayload)
	if err != nil {
		return fail(fmt.Sprintf("encode compact pairing link failed: %v", err))
	}

	var qrLines []string
	var qrWidth int
	if !noQR {
		var qrErr error
		qrLines, qrWidth, qrErr = renderCompactTerminalQR(deepLink)
		if qrErr != nil {
			return fail(fmt.Sprintf("render qr failed: %v", qrErr))
		}
	}

	if jsonEvents {
		if err = emitPairJSONEvent(stdout, pairJSONEvent{
			Type:      "ready",
			Link:      deepLink,
			QRLines:   qrLines,
			QRWidth:   qrWidth,
			QRHeight:  len(qrLines),
			ExpiresAt: slotResp.ExpiresAt,
			HostID:    cfg.Host.ID,
			HostName:  cfg.Host.Name,
			RelayURL:  cfg.Relay.URL,
		}); err != nil {
			return 1
		}
	} else {
		for _, line := range qrLines {
			if _, werr := fmt.Fprintln(stdout, line); werr != nil {
				return 1
			}
		}
		expiresStr := time.UnixMilli(slotResp.ExpiresAt).Local().Format(time.RFC3339)
		if _, werr := fmt.Fprintf(stdout,
			"Pipi E2EE Pairing Ready\n  Host:    %s (%s)\n  Relay:   %s\n  Link:    %s\n  Expires: %s\nWaiting for iPhone scan...\n",
			cfg.Host.Name, cfg.Host.ID, cfg.Relay.URL, deepLink, expiresStr,
		); werr != nil {
			return 1
		}
	}

	return waitAndCompletePair(ctx, client, st, cfg, kp, pairCode, slotResp.SlotID, hostToken, logger, stdout, stderr, jsonEvents)
}

func waitAndCompletePair(
	ctx context.Context,
	client *transport.RelayClient,
	st *store.Store,
	cfg config.Config,
	kp *crypto.KeyPair,
	pairCode, slotID, hostToken string,
	logger *slog.Logger,
	stdout, stderr io.Writer,
	jsonEvents ...bool,
) int {
	emitJSON := len(jsonEvents) > 0 && jsonEvents[0]
	fail := func(msg string) int {
		if emitJSON {
			if emitErr := emitPairJSONEvent(stdout, pairJSONEvent{Type: "error", Error: msg}); emitErr != nil {
				writeErrf(stderr, "pipid pair: %s\n", msg)
			}
		} else {
			writeErrf(stderr, "pipid pair: %s\n", msg)
		}
		return 1
	}

	for {
		pollResp, err := client.PollPairSlot(ctx, slotID, hostToken)
		if err != nil {
			if errors.Is(ctx.Err(), context.Canceled) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
				return fail("cancelled")
			}
			var apiErr *transport.RelayAPIError
			if errors.As(err, &apiErr) && apiErr.Code == string(protocol.ErrPairCodeInvalid) {
				return fail("pairing slot expired or destroyed; please run `pipid pair` again")
			}
			logger.Error("poll pairing slot failed", "slotId", slotID, "err", err)
			return fail(fmt.Sprintf("poll failed: %v", err))
		}

		if pollResp.Status != "claimed" || pollResp.Claim == nil {
			continue
		}

		claim := pollResp.Claim
		nowMs := time.Now().UnixMilli()

		// 使用本地明文 pairCode 常量时间校验移动端提交的 HMAC-SHA256 proof。
		if verifyErr := crypto.VerifyPairingProof(pairCode, cfg.Host.ID, claim.DeviceID, claim.DevicePubKey, claim.Proof); verifyErr != nil {
			logger.Warn("pairing proof verification failed", "deviceId", claim.DeviceID, "err", verifyErr)
			if auditErr := st.AppendAuditLog(ctx, store.AuditLogEntry{
				TS:     nowMs,
				Actor:  claim.DeviceID,
				Action: "pair_claim",
				Target: cfg.Host.ID,
				Result: "rejected",
				Detail: "invalid pairing proof",
			}); auditErr != nil {
				logger.Warn("append rejected pair audit log failed", "err", auditErr)
			}

			confirmResp, confErr := client.ConfirmPairSlot(ctx, transport.ConfirmPairRequest{
				SlotID:   slotID,
				DeviceID: claim.DeviceID,
				Approved: false,
			}, hostToken)
			if confErr != nil {
				return fail(fmt.Sprintf("notify relay rejection failed: %v", confErr))
			}
			if confirmResp.Destroyed {
				return fail("pairing slot destroyed after too many invalid attempts")
			}
			continue
		}

		devicePub, err := crypto.ParsePublicKeyBase64URL(claim.DevicePubKey)
		if err != nil {
			return fail(fmt.Sprintf("invalid device public key: %v", err))
		}
		sessionKeys, err := crypto.DeriveSessionKeys(kp.PrivateKey(), devicePub, pairCode)
		if err != nil {
			return fail(fmt.Sprintf("derive e2ee keys failed: %v", err))
		}
		defer sessionKeys.Zero()

		if err = st.UpsertPairedDevice(
			ctx,
			claim.DeviceID,
			claim.DeviceName,
			claim.BundleID,
			claim.DevicePubKey,
			sessionKeys,
			nowMs,
		); err != nil {
			return fail(fmt.Sprintf("persist paired device failed: %v", err))
		}

		if err = st.AppendAuditLog(ctx, store.AuditLogEntry{
			TS:     nowMs,
			Actor:  "cli",
			Action: "pair_device",
			Target: claim.DeviceID,
			Result: "ok",
			Detail: claim.DeviceName,
		}); err != nil {
			logger.Warn("append pair audit log failed", "err", err)
		}

		if _, err = client.ConfirmPairSlot(ctx, transport.ConfirmPairRequest{
			SlotID:   slotID,
			DeviceID: claim.DeviceID,
			Approved: true,
		}, hostToken); err != nil {
			return fail(fmt.Sprintf("confirm pairing on relay failed: %v", err))
		}

		if emitJSON {
			if err = emitPairJSONEvent(stdout, pairJSONEvent{
				Type:       "paired",
				DeviceID:   claim.DeviceID,
				DeviceName: claim.DeviceName,
			}); err != nil {
				return 1
			}
		} else {
			if _, werr := fmt.Fprintf(stdout, "Paired successfully with %s (%s)\n", claim.DeviceName, claim.DeviceID); werr != nil {
				return 1
			}
		}
		return 0
	}
}

func writeErrf(w io.Writer, format string, args ...any) {
	if _, err := fmt.Fprintf(w, format, args...); err != nil {
		return
	}
}
