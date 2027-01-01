package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"strings"
)

const (
	// DefaultAttachCompactedLimit is the default compacted event cap for initial session.attach(lastSeq=0) replay.
	DefaultAttachCompactedLimit = 1000
	// DefaultPageCompactedLimit is the default compacted event cap for session.get_events upward pagination.
	DefaultPageCompactedLimit = 500
	// MaxCompactedEventsLimit caps compacted events returned in a single session.events_page frame.
	MaxCompactedEventsLimit = 1000
	// DefaultPageMaxBytes keeps raw JSON payload around 1.5 MiB so E2EE Base64URL frames stay well below the 4 MiB WS cap.
	DefaultPageMaxBytes = 1536 * 1024
	// DefaultPageMaxRawScan caps indexed SQLite rows scanned per page request to guarantee low latency.
	DefaultPageMaxRawScan = 10000

	maxCompactedTextBytes       = 256 * 1024
	maxCompactedToolOutputBytes = 64 * 1024
	rawScanBatchSize            = 1000
	perEventEnvelopeOverhead    = 64
)

// CompactedEventsOptions configures count, byte, and raw-row scan budgets for compacted history queries.
type CompactedEventsOptions struct {
	Limit      int
	MaxBytes   int
	MaxRawScan int
}

// CompactedEventsPage holds an ordered seq-ASC page of compacted history events plus exact pagination cursors.
type CompactedEventsPage struct {
	Events      []SessionEventRecord
	HasMore     bool
	EarliestSeq uint64
}

type compactedEntry struct {
	rec       SessionEventRecord
	rawMinSeq uint64
}

type deltaRun struct {
	sessionID  string
	kind       string
	turnID     string
	toolCallID string
	maxSeq     uint64
	minSeq     uint64
	earliestTS int64
	partsRev   []string
	textBytes  int
}

// ListCompactedSessionEventsBefore scans session_events backward from beforeSeq (0 = latest),
// merges consecutive same-turn text_delta / thinking_delta and same-toolCallId tool_output runs,
// and stops cleanly once any budget (Limit, MaxBytes, MaxRawScan) is reached.
// EarliestSeq is always the minimum raw seq folded into the returned page so subsequent
// beforeSeq=EarliestSeq queries neither skip nor duplicate rows across page boundaries.
func (s *Store) ListCompactedSessionEventsBefore(
	ctx context.Context,
	sessionID string,
	beforeSeq uint64,
	opts CompactedEventsOptions,
) (CompactedEventsPage, error) {
	limit := opts.Limit
	if limit <= 0 {
		limit = defaultEventsPageLimit
	} else if limit > MaxCompactedEventsLimit {
		limit = MaxCompactedEventsLimit
	}
	maxBytes := opts.MaxBytes
	if maxBytes <= 0 {
		maxBytes = DefaultPageMaxBytes
	}
	maxRawScan := opts.MaxRawScan
	if maxRawScan <= 0 {
		maxRawScan = DefaultPageMaxRawScan
	}

	cursor := beforeSeq
	rawScanned := 0
	totalBytes := 0
	stoppedEarly := false
	reachedBeginning := false

	var compactedDesc []compactedEntry
	var currentRun *deltaRun

	for rawScanned < maxRawScan {
		remaining := maxRawScan - rawScanned
		batchCap := rawScanBatchSize
		if remaining < batchCap {
			batchCap = remaining
		}

		rows, batchHasMore, err := s.queryRawEventsDescBatch(ctx, sessionID, cursor, batchCap)
		if err != nil {
			return CompactedEventsPage{}, err
		}
		if len(rows) == 0 {
			reachedBeginning = true
			break
		}

		for _, r := range rows {
			rawScanned++

			kind, toolCallID, text, compactable := extractCompactableEvent(r)
			canMerge := currentRun != nil &&
				compactable &&
				currentRun.kind == kind &&
				currentRun.turnID == r.TurnID &&
				currentRun.toolCallID == toolCallID &&
				currentRun.textBytes+len(text) <= maxSingleRunBytes(kind)

			hasAny := len(compactedDesc) > 0 || currentRun != nil
			if canMerge {
				if hasAny && totalBytes+len(text) > maxBytes {
					stoppedEarly = true
					break
				}
				currentRun.partsRev = append(currentRun.partsRev, text)
				currentRun.textBytes += len(text)
				currentRun.minSeq = r.Seq
				currentRun.earliestTS = r.TS
				totalBytes += len(text)
				continue
			}

			// Starting a new compacted entry: check count and byte budgets first.
			activeCount := len(compactedDesc)
			if currentRun != nil {
				activeCount++
			}
			if activeCount >= limit {
				stoppedEarly = true
				break
			}

			addedBytes := len(r.DataJSON) + perEventEnvelopeOverhead
			if compactable {
				addedBytes = len(text) + perEventEnvelopeOverhead
			}
			if hasAny && totalBytes+addedBytes > maxBytes {
				stoppedEarly = true
				break
			}

			if currentRun != nil {
				entry, sealErr := sealDeltaRun(currentRun)
				if sealErr != nil {
					return CompactedEventsPage{}, sealErr
				}
				compactedDesc = append(compactedDesc, entry)
				currentRun = nil
			}

			if compactable {
				currentRun = &deltaRun{
					sessionID:  r.SessionID,
					kind:       kind,
					turnID:     r.TurnID,
					toolCallID: toolCallID,
					maxSeq:     r.Seq,
					minSeq:     r.Seq,
					earliestTS: r.TS,
					partsRev:   []string{text},
					textBytes:  len(text),
				}
			} else {
				compactedDesc = append(compactedDesc, compactedEntry{
					rec:       r,
					rawMinSeq: r.Seq,
				})
			}
			totalBytes += addedBytes
		}

		if stoppedEarly {
			break
		}
		cursor = rows[len(rows)-1].Seq
		if !batchHasMore {
			reachedBeginning = true
			break
		}
	}

	if currentRun != nil {
		entry, sealErr := sealDeltaRun(currentRun)
		if sealErr != nil {
			return CompactedEventsPage{}, sealErr
		}
		compactedDesc = append(compactedDesc, entry)
	}
	if len(compactedDesc) == 0 {
		return CompactedEventsPage{}, nil
	}

	// Reverse DESC -> ASC so events are strictly ordered by seq ascending.
	for i, j := 0, len(compactedDesc)-1; i < j; i, j = i+1, j-1 {
		compactedDesc[i], compactedDesc[j] = compactedDesc[j], compactedDesc[i]
	}

	out := make([]SessionEventRecord, len(compactedDesc))
	for i, entry := range compactedDesc {
		out[i] = entry.rec
	}
	earliestSeq := compactedDesc[0].rawMinSeq
	hasMore := stoppedEarly || (!reachedBeginning && earliestSeq > 1)
	return CompactedEventsPage{
		Events:      out,
		HasMore:     hasMore,
		EarliestSeq: earliestSeq,
	}, nil
}

func (s *Store) queryRawEventsDescBatch(
	ctx context.Context,
	sessionID string,
	beforeSeq uint64,
	limit int,
) (out []SessionEventRecord, hasMore bool, err error) {
	var rows *sql.Rows
	if beforeSeq > 0 {
		rows, err = s.db.QueryContext(
			ctx,
			`SELECT session_id, seq, kind, turn_id, data_json, ts
			   FROM session_events
			  WHERE session_id = ? AND seq < ?
			  ORDER BY seq DESC
			  LIMIT ?`,
			sessionID, beforeSeq, limit+1,
		)
	} else {
		rows, err = s.db.QueryContext(
			ctx,
			`SELECT session_id, seq, kind, turn_id, data_json, ts
			   FROM session_events
			  WHERE session_id = ?
			  ORDER BY seq DESC
			  LIMIT ?`,
			sessionID, limit+1,
		)
	}
	if err != nil {
		return nil, false, fmt.Errorf("query compacted session events batch: %w", err)
	}
	defer func() {
		if closeErr := rows.Close(); closeErr != nil && err == nil {
			err = fmt.Errorf("close compacted session events rows: %w", closeErr)
		}
	}()

	for rows.Next() {
		var r SessionEventRecord
		if scanErr := rows.Scan(&r.SessionID, &r.Seq, &r.Kind, &r.TurnID, &r.DataJSON, &r.TS); scanErr != nil {
			return nil, false, fmt.Errorf("scan compacted session event: %w", scanErr)
		}
		out = append(out, r)
	}
	if iterErr := rows.Err(); iterErr != nil {
		return nil, false, fmt.Errorf("iterate compacted session events: %w", iterErr)
	}
	if len(out) > limit {
		hasMore = true
		out = out[:limit]
	}
	return out, hasMore, nil
}

func maxSingleRunBytes(kind string) int {
	if kind == "tool_output" {
		return maxCompactedToolOutputBytes
	}
	return maxCompactedTextBytes
}

func extractCompactableEvent(rec SessionEventRecord) (kind, toolCallID, text string, ok bool) {
	switch rec.Kind {
	case "text_delta", "thinking_delta":
		var payload map[string]any
		if err := json.Unmarshal([]byte(rec.DataJSON), &payload); err != nil || len(payload) != 1 {
			return "", "", "", false
		}
		delta, isStr := payload["delta"].(string)
		if !isStr {
			return "", "", "", false
		}
		return rec.Kind, "", delta, true

	case "tool_output":
		var payload map[string]any
		if err := json.Unmarshal([]byte(rec.DataJSON), &payload); err != nil || len(payload) != 2 {
			return "", "", "", false
		}
		callID, okID := payload["toolCallId"].(string)
		chunk, okChunk := payload["chunk"].(string)
		if !okID || callID == "" || !okChunk {
			return "", "", "", false
		}
		return rec.Kind, callID, chunk, true

	default:
		return "", "", "", false
	}
}

func sealDeltaRun(run *deltaRun) (compactedEntry, error) {
	for i, j := 0, len(run.partsRev)-1; i < j; i, j = i+1, j-1 {
		run.partsRev[i], run.partsRev[j] = run.partsRev[j], run.partsRev[i]
	}
	combined := strings.Join(run.partsRev, "")

	var (
		encoded []byte
		err     error
	)
	if run.kind == "tool_output" {
		encoded, err = json.Marshal(struct {
			ToolCallID string `json:"toolCallId"`
			Chunk      string `json:"chunk"`
		}{
			ToolCallID: run.toolCallID,
			Chunk:      combined,
		})
	} else {
		encoded, err = json.Marshal(struct {
			Delta string `json:"delta"`
		}{
			Delta: combined,
		})
	}
	if err != nil {
		return compactedEntry{}, fmt.Errorf("marshal compacted %s event: %w", run.kind, err)
	}

	return compactedEntry{
		rec: SessionEventRecord{
			SessionID: run.sessionID,
			Seq:       run.maxSeq,
			Kind:      run.kind,
			TurnID:    run.turnID,
			DataJSON:  string(encoded),
			TS:        run.earliestTS,
		},
		rawMinSeq: run.minSeq,
	}, nil
}
