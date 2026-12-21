package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"text/tabwriter"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/config"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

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
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.BoolVar(&includeAll, "all", false, "include revoked devices")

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
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.BoolVar(&offline, "offline", false, "revoke locally without contacting pipi-relay")

	if err := fs.Parse(args); err != nil {
		return 2
	}
	if fs.NArg() != 1 {
		writeErrf(stderr, "Usage: pipid devices revoke [flags] <deviceId>\n")
		return 2
	}
	deviceID := fs.Arg(0)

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

	nowMs := time.Now().UnixMilli()
	revoked, err := st.RevokePairedDevice(ctx, deviceID, nowMs)
	if err != nil {
		writeErrf(stderr, "pipid devices revoke: sqlite update failed: %v\n", err)
		return 1
	}
	if !revoked {
		writeErrf(stderr, "pipid devices revoke: active device %q not found\n", deviceID)
		return 1
	}

	if err := st.AppendAuditLog(ctx, store.AuditLogEntry{
		TS:     nowMs,
		Actor:  "cli",
		Action: "device_revoke",
		Target: deviceID,
		Result: "ok",
	}); err != nil {
		writeErrf(stderr, "pipid devices revoke: warning: failed to write audit log: %v\n", err)
	}

	relaySynced := false
	if !offline {
		hostToken, tokErr := config.LoadRelayToken(cfg.Relay.TokenPath)
		if tokErr != nil {
			writeErrf(stderr, "pipid devices revoke: warning: could not read relay token: %v\n", tokErr)
		} else if hostToken != "" {
			client, cliErr := transport.NewRelayClient(cfg.Relay.URL, nil)
			if cliErr != nil {
				writeErrf(stderr, "pipid devices revoke: warning: invalid relay url: %v\n", cliErr)
			} else if revErr := client.RevokeDevice(ctx, deviceID, hostToken); revErr != nil {
				writeErrf(stderr, "pipid devices revoke: warning: revoked locally, but relay revoke failed: %v\n", revErr)
			} else {
				relaySynced = true
			}
		}
	}

	if _, werr := fmt.Fprintf(stdout, "Revoked device %s (relaySynced=%v)\n", deviceID, relaySynced); werr != nil {
		return 1
	}
	return 0
}
