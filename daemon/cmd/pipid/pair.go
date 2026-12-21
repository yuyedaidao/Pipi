package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"runtime"
	"time"

	qrcode "github.com/skip2/go-qrcode"

	"github.com/yuyedaidao/Pipi/daemon/internal/config"
	"github.com/yuyedaidao/Pipi/daemon/internal/crypto"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

func runPair(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipid pair", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		configPath string
		relayURL   string
		noQR       bool
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.StringVar(&relayURL, "relay-url", "", "override relay.url from config")
	fs.BoolVar(&noQR, "no-qr", false, "skip ASCII QR rendering (print pairing summary only)")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	cfg, kp, err := config.LoadOrInit(configPath)
	if err != nil {
		writeErrf(stderr, "pipid pair: load config failed: %v\n", err)
		return 1
	}
	if relayURL != "" {
		cfg.Relay.URL = relayURL
	}

	hostToken, err := config.LoadRelayToken(cfg.Relay.TokenPath)
	if err != nil {
		writeErrf(stderr, "pipid pair: load relay token failed: %v\n", err)
		return 1
	}

	redactor := config.NewRedactingHandler(
		slog.NewJSONHandler(stderr, &slog.HandlerOptions{Level: slog.LevelWarn}),
		hostToken,
	)
	logger := slog.New(redactor)

	st, err := store.Open(cfg.DBPath())
	if err != nil {
		writeErrf(stderr, "pipid pair: open sqlite store failed: %v\n", err)
		return 1
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			logger.Warn("close sqlite store error", "err", closeErr)
		}
	}()

	client, err := transport.NewRelayClient(cfg.Relay.URL, nil)
	if err != nil {
		writeErrf(stderr, "pipid pair: %v\n", err)
		return 1
	}

	pairCode, err := crypto.GeneratePairCode()
	if err != nil {
		writeErrf(stderr, "pipid pair: generate pair code failed: %v\n", err)
		return 1
	}
	redactor.AddSecret(pairCode)

	pairCodeHash, err := crypto.HashPairCode(pairCode)
	if err != nil {
		writeErrf(stderr, "pipid pair: hash pair code failed: %v\n", err)
		return 1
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
		writeErrf(stderr, "pipid pair: failed to create pairing slot on relay: %v\n", err)
		return 1
	}

	// 宿主机首次向中继注册时持久化 0600 relayHostToken。
	if slotResp.RelayHostToken != "" {
		hostToken = slotResp.RelayHostToken
		redactor.AddSecret(hostToken)
		if err := config.SaveRelayToken(cfg.Relay.TokenPath, hostToken); err != nil {
			writeErrf(stderr, "pipid pair: save relay host token failed: %v\n", err)
			return 1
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
	if err := qrPayload.Validate(); err != nil {
		writeErrf(stderr, "pipid pair: invalid qr payload: %v\n", err)
		return 1
	}

	qrJSON, err := json.Marshal(qrPayload)
	if err != nil {
		writeErrf(stderr, "pipid pair: marshal qr payload failed: %v\n", err)
		return 1
	}
	deepLink := "pipi://pair?data=" + base64.RawURLEncoding.EncodeToString(qrJSON)

	if !noQR {
		qr, qrErr := qrcode.New(deepLink, qrcode.Medium)
		if qrErr != nil {
			writeErrf(stderr, "pipid pair: render qr failed: %v\n", qrErr)
			return 1
		}
		if _, werr := fmt.Fprint(stdout, qr.ToSmallString(false)); werr != nil {
			return 1
		}
	}

	expiresStr := time.UnixMilli(slotResp.ExpiresAt).Local().Format(time.RFC3339)
	if _, werr := fmt.Fprintf(stdout,
		"Pipi E2EE Pairing Ready\n  Host:    %s (%s)\n  Relay:   %s\n  Expires: %s\nWaiting for iPhone scan...\n",
		cfg.Host.Name, cfg.Host.ID, cfg.Relay.URL, expiresStr,
	); werr != nil {
		return 1
	}

	return waitAndCompletePair(ctx, client, st, cfg, kp, pairCode, slotResp.SlotID, hostToken, logger, stdout, stderr)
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
) int {
	for {
		pollResp, err := client.PollPairSlot(ctx, slotID, hostToken)
		if err != nil {
			if errors.Is(ctx.Err(), context.Canceled) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
				writeErrf(stderr, "pipid pair: cancelled\n")
				return 1
			}
			var apiErr *transport.RelayAPIError
			if errors.As(err, &apiErr) && apiErr.Code == string(protocol.ErrPairCodeInvalid) {
				writeErrf(stderr, "pipid pair: pairing slot expired or destroyed; please run `pipid pair` again\n")
				return 1
			}
			logger.Error("poll pairing slot failed", "slotId", slotID, "err", err)
			writeErrf(stderr, "pipid pair: poll failed: %v\n", err)
			return 1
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
				writeErrf(stderr, "pipid pair: notify relay rejection failed: %v\n", confErr)
				return 1
			}
			if confirmResp.Destroyed {
				writeErrf(stderr, "pipid pair: pairing slot destroyed after too many invalid attempts\n")
				return 1
			}
			continue
		}

		devicePub, err := crypto.ParsePublicKeyBase64URL(claim.DevicePubKey)
		if err != nil {
			writeErrf(stderr, "pipid pair: invalid device public key: %v\n", err)
			return 1
		}
		sessionKeys, err := crypto.DeriveSessionKeys(kp.PrivateKey(), devicePub, pairCode)
		if err != nil {
			writeErrf(stderr, "pipid pair: derive e2ee keys failed: %v\n", err)
			return 1
		}
		defer sessionKeys.Zero()

		if err := st.UpsertPairedDevice(
			ctx,
			claim.DeviceID,
			claim.DeviceName,
			claim.BundleID,
			claim.DevicePubKey,
			sessionKeys,
			nowMs,
		); err != nil {
			writeErrf(stderr, "pipid pair: persist paired device failed: %v\n", err)
			return 1
		}

		if err := st.AppendAuditLog(ctx, store.AuditLogEntry{
			TS:     nowMs,
			Actor:  "cli",
			Action: "pair_device",
			Target: claim.DeviceID,
			Result: "ok",
			Detail: claim.DeviceName,
		}); err != nil {
			logger.Warn("append pair audit log failed", "err", err)
		}

		if _, err := client.ConfirmPairSlot(ctx, transport.ConfirmPairRequest{
			SlotID:   slotID,
			DeviceID: claim.DeviceID,
			Approved: true,
		}, hostToken); err != nil {
			writeErrf(stderr, "pipid pair: confirm pairing on relay failed: %v\n", err)
			return 1
		}

		if _, werr := fmt.Fprintf(stdout, "Paired successfully with %s (%s)\n", claim.DeviceName, claim.DeviceID); werr != nil {
			return 1
		}
		return 0
	}
}

func writeErrf(w io.Writer, format string, args ...any) {
	if _, err := fmt.Fprintf(w, format, args...); err != nil {
		return
	}
}
