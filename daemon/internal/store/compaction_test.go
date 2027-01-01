package store

import (
	"context"
	"encoding/json"
	"path/filepath"
	"strings"
	"testing"
)

func TestListCompactedSessionEventsBeforeMergesDeltasAndPaginatesCleanly(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "compaction.db"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("Close: %v", closeErr)
		}
	}()

	if upsertErr := st.UpsertSession(ctx, SessionRecord{
		SessionID: "sess_compact",
		Provider:  "pi-rpc",
		Cwd:       "/tmp/proj",
		Title:     "Compaction",
		State:     "idle",
		Mode:      "normal",
		CreatedAt: 1000,
		UpdatedAt: 1000,
	}); upsertErr != nil {
		t.Fatalf("UpsertSession: %v", upsertErr)
	}

	raw := []SessionEventRecord{
		{Seq: 1, Kind: "user_message", DataJSON: `{"text":"q1","delivery":"prompt"}`, TS: 1001},
		{Seq: 2, Kind: "thinking_delta", TurnID: "t1", DataJSON: `{"delta":"th1 "}`, TS: 1002},
		{Seq: 3, Kind: "thinking_delta", TurnID: "t1", DataJSON: `{"delta":"th2"}`, TS: 1003},
		{Seq: 4, Kind: "tool_start", TurnID: "t1", DataJSON: `{"toolCallId":"tc1","name":"bash","summary":"ls"}`, TS: 1004},
		{Seq: 5, Kind: "tool_output", TurnID: "t1", DataJSON: `{"toolCallId":"tc1","chunk":"line1\n"}`, TS: 1005},
		{Seq: 6, Kind: "tool_output", TurnID: "t1", DataJSON: `{"toolCallId":"tc1","chunk":"line2\n"}`, TS: 1006},
		{Seq: 7, Kind: "tool_output", TurnID: "t1", DataJSON: `{"toolCallId":"tc2","chunk":"other"}`, TS: 1007},
		{Seq: 8, Kind: "tool_end", TurnID: "t1", DataJSON: `{"toolCallId":"tc1","ok":true,"durationMs":12,"preview":"ok"}`, TS: 1008},
		{Seq: 9, Kind: "text_delta", TurnID: "t1", DataJSON: `{"delta":"Hello "}`, TS: 1009},
		{Seq: 10, Kind: "text_delta", TurnID: "t1", DataJSON: `{"delta":"World"}`, TS: 1010},
		{Seq: 11, Kind: "text_delta", TurnID: "t2", DataJSON: `{"delta":"NextTurn"}`, TS: 1011},
		{Seq: 12, Kind: "turn_end", TurnID: "t2", DataJSON: `{"stopReason":"end_turn"}`, TS: 1012},
	}
	for _, ev := range raw {
		ev.SessionID = "sess_compact"
		if appendErr := st.AppendSessionEvent(ctx, ev); appendErr != nil {
			t.Fatalf("AppendSessionEvent %d: %v", ev.Seq, appendErr)
		}
	}

	// Full compacted load collapses 12 raw rows -> 9 compacted events.
	full, err := st.ListCompactedSessionEventsBefore(ctx, "sess_compact", 0, CompactedEventsOptions{Limit: 100})
	if err != nil {
		t.Fatalf("ListCompactedSessionEventsBefore full: %v", err)
	}
	if full.HasMore || full.EarliestSeq != 1 || len(full.Events) != 9 {
		t.Fatalf("unexpected full page: hasMore=%v earliest=%d len=%d", full.HasMore, full.EarliestSeq, len(full.Events))
	}
	// Thinking seq 2+3 merged into seq 3 with ts 1002.
	if full.Events[1].Kind != "thinking_delta" || full.Events[1].Seq != 3 || full.Events[1].TS != 1002 {
		t.Fatalf("unexpected thinking event: %+v", full.Events[1])
	}
	assertDeltaValue(t, full.Events[1].DataJSON, "delta", "th1 th2")
	// Tool output seq 5+6 merged into seq 6, while tc2 (seq 7) remains separate.
	if full.Events[3].Kind != "tool_output" || full.Events[3].Seq != 6 || full.Events[4].Seq != 7 {
		t.Fatalf("unexpected tool_output split: %+v / %+v", full.Events[3], full.Events[4])
	}
	assertDeltaValue(t, full.Events[3].DataJSON, "chunk", "line1\nline2\n")
	// Text seq 9+10 merged (turn t1), seq 11 kept separate (turn t2).
	if full.Events[6].Seq != 10 || full.Events[7].Seq != 11 {
		t.Fatalf("unexpected turn boundary split: %+v / %+v", full.Events[6], full.Events[7])
	}
	assertDeltaValue(t, full.Events[6].DataJSON, "delta", "Hello World")

	// Multi-page iteration with limit=3 must reconstruct identical compacted stream with zero overlap or gap.
	var collected []SessionEventRecord
	beforeSeq := uint64(0)
	for pages := 0; pages < 10; pages++ {
		page, pErr := st.ListCompactedSessionEventsBefore(ctx, "sess_compact", beforeSeq, CompactedEventsOptions{Limit: 3})
		if pErr != nil {
			t.Fatalf("page %d: %v", pages, pErr)
		}
		if len(page.Events) == 0 {
			t.Fatalf("unexpected empty page at beforeSeq=%d", beforeSeq)
		}
		collected = append(page.Events, collected...)
		if !page.HasMore {
			if page.EarliestSeq != 1 {
				t.Fatalf("expected final earliestSeq=1, got %d", page.EarliestSeq)
			}
			break
		}
		if beforeSeq > 0 && page.EarliestSeq >= beforeSeq {
			t.Fatalf("earliestSeq did not advance: prev=%d cur=%d", beforeSeq, page.EarliestSeq)
		}
		beforeSeq = page.EarliestSeq
	}
	if len(collected) != len(full.Events) {
		t.Fatalf("paginated count=%d != full=%d", len(collected), len(full.Events))
	}
	for i := range full.Events {
		if collected[i].Seq != full.Events[i].Seq || collected[i].DataJSON != full.Events[i].DataJSON {
			t.Fatalf("mismatch at %d: got %+v want %+v", i, collected[i], full.Events[i])
		}
	}
}

func TestListCompactedSessionEventsBeforeEnforcesByteBudgetAndOversizedProgress(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "bytes.db"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			t.Errorf("Close: %v", closeErr)
		}
	}()

	if upsertErr := st.UpsertSession(ctx, SessionRecord{
		SessionID: "sess_bytes",
		Provider:  "pi-rpc",
		Cwd:       "/tmp/proj",
		Title:     "Bytes",
		State:     "idle",
		Mode:      "normal",
		CreatedAt: 1000,
		UpdatedAt: 1000,
	}); upsertErr != nil {
		t.Fatalf("UpsertSession: %v", upsertErr)
	}

	chunk400 := strings.Repeat("a", 400)
	for seq := uint64(1); seq <= 6; seq++ {
		payload, marshalErr := json.Marshal(map[string]string{"delta": chunk400})
		if marshalErr != nil {
			t.Fatalf("json.Marshal %d: %v", seq, marshalErr)
		}
		if appendErr := st.AppendSessionEvent(ctx, SessionEventRecord{
			SessionID: "sess_bytes",
			Seq:       seq,
			Kind:      "text_delta",
			TurnID:    "t1",
			DataJSON:  string(payload),
			TS:        2000 + int64(seq),
		}); appendErr != nil {
			t.Fatalf("AppendSessionEvent %d: %v", seq, appendErr)
		}
	}

	// MaxBytes=900 allows 2 chunks (~864 bytes) on page 1, leaving seq 1..4 on later pages.
	p1, err := st.ListCompactedSessionEventsBefore(ctx, "sess_bytes", 0, CompactedEventsOptions{
		Limit:    500,
		MaxBytes: 900,
	})
	if err != nil {
		t.Fatalf("p1: %v", err)
	}
	if !p1.HasMore || len(p1.Events) != 1 || p1.Events[0].Seq != 6 || p1.EarliestSeq != 5 {
		t.Fatalf("unexpected p1 under byte cap: hasMore=%v len=%d earliest=%d events=%+v", p1.HasMore, len(p1.Events), p1.EarliestSeq, p1.Events)
	}
	assertDeltaValue(t, p1.Events[0].DataJSON, "delta", strings.Repeat("a", 800))

	// Even if MaxBytes is smaller than a single event, pagination still returns 1 event and advances.
	tiny, err := st.ListCompactedSessionEventsBefore(ctx, "sess_bytes", p1.EarliestSeq, CompactedEventsOptions{
		Limit:    500,
		MaxBytes: 100,
	})
	if err != nil {
		t.Fatalf("tiny: %v", err)
	}
	if !tiny.HasMore || len(tiny.Events) != 1 || tiny.Events[0].Seq != 4 || tiny.EarliestSeq != 4 {
		t.Fatalf("expected single oversized event progress, got %+v", tiny)
	}
}

func assertDeltaValue(t *testing.T, dataJSON, field, want string) {
	t.Helper()
	var m map[string]string
	if err := json.Unmarshal([]byte(dataJSON), &m); err != nil {
		t.Fatalf("unmarshal %q: %v", dataJSON, err)
	}
	if m[field] != want {
		t.Fatalf("field %q = %q, want %q", field, m[field], want)
	}
}
