package protocol

import (
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"strings"
	"unicode/utf8"
)

// CompactPairingPrefix 为 Compact Pairing Link v2 的 URL 前缀（PROTOCOL.md §2.1）。
const CompactPairingPrefix = "pipi://p/"

const (
	compactVersionMask      byte = 0x07
	compactVersionV2        byte = 0x02
	compactFlagOSLinux      byte = 0x08
	compactFlagHasDirectURL byte = 0x10
	compactFlagHostIDUUID   byte = 0x20
	compactFlagStripHTTPS   byte = 0x40
	compactFlagReserved     byte = 0x80
)

// EncodeCompactPairingLink 将 QRPairingPayload 编码为紧凑二进制配对链接 `pipi://p/<base64url>`。
func EncodeCompactPairingLink(payload QRPairingPayload) (string, error) {
	if err := payload.Validate(); err != nil {
		return "", fmt.Errorf("validate qr payload: %w", err)
	}
	if payload.RelayURL == nil || strings.TrimSpace(*payload.RelayURL) == "" {
		return "", errors.New("compact pairing requires non-empty relayUrl")
	}

	flags := compactVersionV2
	if payload.OS == "linux" {
		flags |= compactFlagOSLinux
	}

	hasDirect := payload.DirectURL != nil && strings.TrimSpace(*payload.DirectURL) != ""
	if hasDirect {
		flags |= compactFlagHasDirectURL
	}

	var hostIDBytes []byte
	if parsedUUID, ok := parseUUIDBytes(payload.HostID); ok {
		flags |= compactFlagHostIDUUID
		hostIDBytes = parsedUUID[:]
	} else {
		hostIDBytes = []byte(payload.HostID)
		if len(hostIDBytes) == 0 || len(hostIDBytes) > math.MaxUint8 {
			return "", fmt.Errorf("hostId byte length out of range: %d", len(hostIDBytes))
		}
	}

	pubKeyBytes, err := base64.RawURLEncoding.DecodeString(payload.HostPubKey)
	if err != nil || len(pubKeyBytes) != 32 {
		return "", errors.New("hostPubKey must decode to exactly 32 raw bytes")
	}

	pairCodeBytes, err := hex.DecodeString(payload.PairCode)
	if err != nil || len(pairCodeBytes) != 32 {
		return "", errors.New("pairCode must hex-decode to exactly 32 raw bytes")
	}

	if payload.ExpiresAt <= 0 {
		return "", errors.New("expiresAt must be positive")
	}
	expiresSec := payload.ExpiresAt / 1000
	if expiresSec <= 0 || expiresSec > math.MaxUint32 {
		return "", fmt.Errorf("expiresAt seconds out of uint32 range: %d", expiresSec)
	}

	hostNameBytes := truncateUTF8Bytes(payload.HostName, math.MaxUint8)
	if len(hostNameBytes) == 0 {
		return "", errors.New("hostName must be non-empty")
	}

	relayStr := strings.TrimSpace(*payload.RelayURL)
	if strings.HasPrefix(relayStr, "https://") {
		flags |= compactFlagStripHTTPS
		relayStr = strings.TrimPrefix(relayStr, "https://")
	}
	relayBytes := []byte(relayStr)
	if len(relayBytes) == 0 || len(relayBytes) > math.MaxUint8 {
		return "", fmt.Errorf("relayUrl byte length out of range: %d", len(relayBytes))
	}

	var directBytes []byte
	if hasDirect {
		directBytes = []byte(strings.TrimSpace(*payload.DirectURL))
		if len(directBytes) > math.MaxUint8 {
			return "", fmt.Errorf("directUrl byte length out of range: %d", len(directBytes))
		}
	}

	capHint := 1 + 1 + len(hostIDBytes) + 32 + 32 + 4 + 1 + len(hostNameBytes) + 1 + len(relayBytes)
	if hasDirect {
		capHint += 1 + len(directBytes)
	}
	buf := make([]byte, 0, capHint)
	buf = append(buf, flags)
	if flags&compactFlagHostIDUUID != 0 {
		buf = append(buf, hostIDBytes...)
	} else {
		buf = append(buf, uint8(len(hostIDBytes)&0xFF)) // #nosec G115 -- bounded to <= math.MaxUint8 above
		buf = append(buf, hostIDBytes...)
	}
	buf = append(buf, pubKeyBytes...)
	buf = append(buf, pairCodeBytes...)
	buf = binary.BigEndian.AppendUint32(buf, uint32(expiresSec))
	buf = append(buf, uint8(len(hostNameBytes)&0xFF)) // #nosec G115 -- bounded to <= math.MaxUint8 above
	buf = append(buf, hostNameBytes...)
	buf = append(buf, uint8(len(relayBytes)&0xFF)) // #nosec G115 -- bounded to <= math.MaxUint8 above
	buf = append(buf, relayBytes...)
	if hasDirect {
		buf = append(buf, uint8(len(directBytes)&0xFF)) // #nosec G115 -- bounded to <= math.MaxUint8 above
		buf = append(buf, directBytes...)
	}

	return CompactPairingPrefix + base64.RawURLEncoding.EncodeToString(buf), nil
}

// DecodeCompactPairingLink 解析紧凑二进制配对链接 `pipi://p/<base64url>` 为 QRPairingPayload。
func DecodeCompactPairingLink(link string) (QRPairingPayload, error) {
	trimmed := strings.TrimSpace(link)
	if !strings.HasPrefix(trimmed, CompactPairingPrefix) {
		return QRPairingPayload{}, errors.New("invalid compact pairing link prefix")
	}
	encoded := strings.TrimPrefix(trimmed, CompactPairingPrefix)
	if encoded == "" {
		return QRPairingPayload{}, errors.New("empty compact pairing payload")
	}
	if !base64URLPattern.MatchString(encoded) {
		return QRPairingPayload{}, errors.New("compact pairing payload must be unpadded base64url")
	}

	raw, err := base64.RawURLEncoding.DecodeString(encoded)
	if err != nil {
		return QRPairingPayload{}, fmt.Errorf("decode compact pairing base64url: %w", err)
	}
	if len(raw) < 1+32+32+4+2 {
		return QRPairingPayload{}, errors.New("compact pairing payload is truncated")
	}

	offset := 0
	flags := raw[offset]
	offset++

	if flags&compactFlagReserved != 0 {
		return QRPairingPayload{}, errors.New("compact pairing reserved flag bit must be 0")
	}
	if flags&compactVersionMask != compactVersionV2 {
		return QRPairingPayload{}, fmt.Errorf("unsupported compact pairing version: %d", flags&compactVersionMask)
	}

	hostOS := "darwin"
	if flags&compactFlagOSLinux != 0 {
		hostOS = "linux"
	}

	var hostID string
	if flags&compactFlagHostIDUUID != 0 {
		if offset+16 > len(raw) {
			return QRPairingPayload{}, errors.New("truncated hostId UUID bytes")
		}
		hostID = formatUUIDBytes(raw[offset : offset+16])
		offset += 16
	} else {
		hostID, offset, err = readLenPrefixedUTF8(raw, offset, "hostId")
		if err != nil {
			return QRPairingPayload{}, err
		}
	}

	if offset+32 > len(raw) {
		return QRPairingPayload{}, errors.New("truncated hostPubKey bytes")
	}
	hostPubKey := base64.RawURLEncoding.EncodeToString(raw[offset : offset+32])
	offset += 32

	if offset+32 > len(raw) {
		return QRPairingPayload{}, errors.New("truncated pairCode bytes")
	}
	pairCode := hex.EncodeToString(raw[offset : offset+32])
	offset += 32

	if offset+4 > len(raw) {
		return QRPairingPayload{}, errors.New("truncated expiresAtSec bytes")
	}
	expiresSec := binary.BigEndian.Uint32(raw[offset : offset+4])
	offset += 4
	expiresAt := int64(expiresSec) * 1000

	hostName, offset, err := readLenPrefixedUTF8(raw, offset, "hostName")
	if err != nil {
		return QRPairingPayload{}, err
	}

	relayStr, offset, err := readLenPrefixedUTF8(raw, offset, "relayUrl")
	if err != nil {
		return QRPairingPayload{}, err
	}
	if flags&compactFlagStripHTTPS != 0 {
		relayStr = "https://" + relayStr
	}

	var directURL *string
	if flags&compactFlagHasDirectURL != 0 {
		var d string
		d, offset, err = readLenPrefixedUTF8(raw, offset, "directUrl")
		if err != nil {
			return QRPairingPayload{}, err
		}
		directURL = &d
	}

	if offset != len(raw) {
		return QRPairingPayload{}, fmt.Errorf("unexpected trailing bytes in compact pairing payload: %d", len(raw)-offset)
	}

	relayCopy := relayStr
	payload := QRPairingPayload{
		V:          ProtocolVersion,
		HostID:     hostID,
		HostName:   hostName,
		OS:         hostOS,
		RelayURL:   &relayCopy,
		DirectURL:  directURL,
		HostPubKey: hostPubKey,
		PairCode:   pairCode,
		ExpiresAt:  expiresAt,
	}
	if err := payload.Validate(); err != nil {
		return QRPairingPayload{}, fmt.Errorf("decoded compact pairing payload invalid: %w", err)
	}
	return payload, nil
}

func readLenPrefixedUTF8(raw []byte, offset int, field string) (string, int, error) {
	if offset >= len(raw) {
		return "", offset, fmt.Errorf("truncated %s length byte", field)
	}
	length := int(raw[offset])
	offset++
	if offset+length > len(raw) {
		return "", offset, fmt.Errorf("truncated %s bytes", field)
	}
	s := string(raw[offset : offset+length])
	if !utf8.ValidString(s) {
		return "", offset, fmt.Errorf("%s is not valid UTF-8", field)
	}
	offset += length
	if s == "" {
		return "", offset, fmt.Errorf("%s must be non-empty", field)
	}
	return s, offset, nil
}

func truncateUTF8Bytes(s string, maxBytes int) []byte {
	b := []byte(s)
	if len(b) <= maxBytes {
		return b
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(b[cut]) {
		cut--
	}
	return b[:cut]
}

// parseUUIDBytes 严格解析标准 8-4-4-4-12 UUID 字符串为 16 字节原始数据。
func parseUUIDBytes(s string) ([16]byte, bool) {
	var out [16]byte
	if len(s) != 36 {
		return out, false
	}
	if s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' {
		return out, false
	}
	hexOnly := s[0:8] + s[9:13] + s[14:18] + s[19:23] + s[24:36]
	n, err := hex.Decode(out[:], []byte(hexOnly))
	if err != nil || n != 16 {
		return out, false
	}
	return out, true
}

func formatUUIDBytes(b []byte) string {
	var dst [36]byte
	hex.Encode(dst[0:8], b[0:4])
	dst[8] = '-'
	hex.Encode(dst[9:13], b[4:6])
	dst[13] = '-'
	hex.Encode(dst[14:18], b[6:8])
	dst[18] = '-'
	hex.Encode(dst[19:23], b[8:10])
	dst[23] = '-'
	hex.Encode(dst[24:36], b[10:16])
	return string(dst[:])
}
