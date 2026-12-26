package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/config"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

type deviceListItem struct {
	DeviceID   string `json:"deviceId"`
	DeviceName string `json:"deviceName"`
	BundleID   string `json:"bundleId"`
	SendEpoch  uint32 `json:"sendEpoch"`
	RecvEpoch  uint32 `json:"recvEpoch"`
	Revoked    bool   `json:"revoked"`
	PairedAt   int64  `json:"pairedAt"`
}

func runDevices(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		writeErrf(stderr, "Usage: pipid devices <list|revoke> [flags]\n")
		return 2
	}

	switch args[0] {
	case "list":
		return runDevicesList(ctx, args[1:], stdout, stderr)
	case "revoke":
		return runDevicesRevoke(ctx, args[1:], stdout, stderr)
	default:
		writeErrf(stderr, "pipid devices: unknown action %q (expected list or revoke)\n", args[0])
		return 2
	}
}

func runDevicesList(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipid devices list", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		configPath string
		includeAll bool
		jsonOutput bool
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.BoolVar(&includeAll, "all", false, "include revoked devices")
	fs.BoolVar(&jsonOutput, "json", false, "output structured JSON array")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	cfg, _, err := config.LoadOrInit(configPath)
	if err != nil {
		writeErrf(stderr, "pipid devices list: load config failed: %v\n", err)
		return 1
	}

	st, err := store.Open(cfg.DBPath())
	if err != nil {
		writeErrf(stderr, "pipid devices list: open sqlite failed: %v\n", err)
		return 1
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			return
		}
	}()

	devices, err := st.ListPairedDevices(ctx, includeAll)
	if err != nil {
		writeErrf(stderr, "pipid devices list: query failed: %v\n", err)
		return 1
	}

	if jsonOutput {
		items := make([]deviceListItem, 0, len(devices))
		for _, d := range devices {
			items = append(items, deviceListItem{
				DeviceID:   d.DeviceID,
				DeviceName: d.DeviceName,
				BundleID:   d.BundleID,
				SendEpoch:  d.SendEpoch,
				RecvEpoch:  d.RecvEpoch,
				Revoked:    d.Revoked,
				PairedAt:   d.PairedAt,
			})
		}
		raw, encErr := json.Marshal(items)
		if encErr != nil {
			writeErrf(stderr, "pipid devices list: marshal json failed: %v\n", encErr)
			return 1
		}
		if _, werr := fmt.Fprintf(stdout, "%s\n", string(raw)); werr != nil {
			return 1
		}
		return 0
	}

	if len(devices) == 0 {
		if _, werr := fmt.Fprintln(stdout, "No paired devices found."); werr != nil {
			return 1
		}
		return 0
	}

	tw := tabwriter.NewWriter(stdout, 0, 4, 2, ' ', 0)
	if _, werr := fmt.Fprintln(tw, "DEVICE ID\tNAME\tBUNDLE ID\tSEND EPOCH\tRECV EPOCH\tSTATUS\tPAIRED AT"); werr != nil {
		return 1
	}
	for _, d := range devices {
		status := "active"
		if d.Revoked {
			status = "revoked"
		}
		pairedAt := time.UnixMilli(d.PairedAt).Local().Format("2006-01-02 15:04:05")
		if _, werr := fmt.Fprintf(tw, "%s\t%s\t%s\t%d\t%d\t%s\t%s\n",
			d.DeviceID, d.DeviceName, d.BundleID, d.SendEpoch, d.RecvEpoch, status, pairedAt,
		); werr != nil {
			return 1
		}
	}
	if err := tw.Flush(); err != nil {
		return 1
	}
	return 0
}

func runDevicesRevoke(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipid devices revoke", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		configPath string
		offline    bool
		revokeAll  bool
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.BoolVar(&offline, "offline", false, "revoke locally without contacting pipi-relay")
	fs.BoolVar(&revokeAll, "all", false, "revoke all currently active paired devices")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	if revokeAll && fs.NArg() > 0 {
		writeErrf(stderr, "Usage: pipid devices revoke [flags] (<deviceId> | --all)\n")
		return 2
	}
	if !revokeAll && fs.NArg() != 1 {
		writeErrf(stderr, "Usage: pipid devices revoke [flags] (<deviceId> | --all)\n")
		return 2
	}

	cfg, _, err := config.LoadOrInit(configPath)
	if err != nil {
		writeErrf(stderr, "pipid devices revoke: load config failed: %v\n", err)
		return 1
	}

	st, err := store.Open(cfg.DBPath())
	if err != nil {
		writeErrf(stderr, "pipid devices revoke: open sqlite failed: %v\n", err)
		return 1
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			return
		}
	}()

	var (
		relayClient *transport.RelayClient
		hostToken   string
	)
	if !offline {
		tok, tokErr := config.LoadRelayToken(cfg.Relay.TokenPath)
		if tokErr != nil {
			writeErrf(stderr, "pipid devices revoke: warning: could not read relay token: %v\n", tokErr)
		} else if tok != "" {
			client, cliErr := transport.NewRelayClient(cfg.Relay.URL, nil)
			if cliErr != nil {
				writeErrf(stderr, "pipid devices revoke: warning: invalid relay url: %v\n", cliErr)
			} else {
				relayClient = client
				hostToken = tok
			}
		}
	}

	if revokeAll {
		return revokeAllActiveDevices(ctx, st, relayClient, hostToken, offline, stdout, stderr)
	}

	deviceID := strings.TrimSpace(fs.Arg(0))
	if deviceID == "" {
		writeErrf(stderr, "pipid devices revoke: deviceId must be non-empty\n")
		return 2
	}
	return revokeSingleDevice(ctx, st, relayClient, hostToken, deviceID, offline, stdout, stderr)
}

func revokeSingleDevice(
	ctx context.Context,
	st *store.Store,
	relayClient *transport.RelayClient,
	hostToken string,
	deviceID string,
	offline bool,
	stdout, stderr io.Writer,
) int {
	dev, err := st.GetPairedDevice(ctx, deviceID)
	if err != nil {
		if errors.Is(err, store.ErrNotFound) {
			writeErrf(stderr, "pipid devices revoke: device %q not found\n", deviceID)
			return 1
		}
		writeErrf(stderr, "pipid devices revoke: query sqlite failed: %v\n", err)
		return 1
	}

	nowMs := time.Now().UnixMilli()
	alreadyRevoked := dev.Revoked
	if !alreadyRevoked {
		if _, revErr := st.RevokePairedDevice(ctx, deviceID, nowMs); revErr != nil {
			writeErrf(stderr, "pipid devices revoke: sqlite update failed: %v\n", revErr)
			return 1
		}
		if auditErr := st.AppendAuditLog(ctx, store.AuditLogEntry{
			TS:     nowMs,
			Actor:  "cli",
			Action: "device_revoke",
			Target: deviceID,
			Result: "ok",
		}); auditErr != nil {
			writeErrf(stderr, "pipid devices revoke: warning: failed to write audit log: %v\n", auditErr)
		}
	}

	relaySynced := syncRevokeToRelay(ctx, relayClient, hostToken, deviceID, offline, stderr)
	if alreadyRevoked && relaySynced {
		if auditErr := st.AppendAuditLog(ctx, store.AuditLogEntry{
			TS:     nowMs,
			Actor:  "cli",
			Action: "device_revoke_sync",
			Target: deviceID,
			Result: "ok",
		}); auditErr != nil {
			writeErrf(stderr, "pipid devices revoke: warning: failed to write audit log: %v\n", auditErr)
		}
	}

	if alreadyRevoked {
		if _, werr := fmt.Fprintf(stdout, "Device %s already revoked locally (relaySynced=%v)\n", deviceID, relaySynced); werr != nil {
			return 1
		}
		return 0
	}

	if _, werr := fmt.Fprintf(stdout, "Revoked device %s (relaySynced=%v)\n", deviceID, relaySynced); werr != nil {
		return 1
	}
	return 0
}

func revokeAllActiveDevices(
	ctx context.Context,
	st *store.Store,
	relayClient *transport.RelayClient,
	hostToken string,
	offline bool,
	stdout, stderr io.Writer,
) int {
	devices, err := st.ListPairedDevices(ctx, false)
	if err != nil {
		writeErrf(stderr, "pipid devices revoke: list devices failed: %v\n", err)
		return 1
	}
	if len(devices) == 0 {
		if _, werr := fmt.Fprintln(stdout, "No active paired devices to revoke."); werr != nil {
			return 1
		}
		return 0
	}

	nowMs := time.Now().UnixMilli()
	revokedCount := 0
	syncedCount := 0
	for _, dev := range devices {
		revoked, revErr := st.RevokePairedDevice(ctx, dev.DeviceID, nowMs)
		if revErr != nil {
			writeErrf(stderr, "pipid devices revoke: failed to revoke %s: %v\n", dev.DeviceID, revErr)
			return 1
		}
		if revoked {
			revokedCount++
			if auditErr := st.AppendAuditLog(ctx, store.AuditLogEntry{
				TS:     nowMs,
				Actor:  "cli",
				Action: "device_revoke",
				Target: dev.DeviceID,
				Result: "ok",
			}); auditErr != nil {
				writeErrf(stderr, "pipid devices revoke: warning: failed to write audit log for %s: %v\n", dev.DeviceID, auditErr)
			}
		}
		if syncRevokeToRelay(ctx, relayClient, hostToken, dev.DeviceID, offline, stderr) {
			syncedCount++
		}
	}

	if _, werr := fmt.Fprintf(stdout, "Revoked %d device(s) (relaySynced=%d/%d)\n", revokedCount, syncedCount, len(devices)); werr != nil {
		return 1
	}
	return 0
}

func syncRevokeToRelay(
	ctx context.Context,
	relayClient *transport.RelayClient,
	hostToken string,
	deviceID string,
	offline bool,
	stderr io.Writer,
) bool {
	if offline || relayClient == nil || hostToken == "" {
		return false
	}
	if err := relayClient.RevokeDevice(ctx, deviceID, hostToken); err != nil {
		writeErrf(stderr,
			"pipid devices revoke: warning: revoked locally, but relay revoke failed for %s: %v (re-run `pipid devices revoke %s` when online to resync)\n",
			deviceID, err, deviceID,
		)
		return false
	}
	return true
}
