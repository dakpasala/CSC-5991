package core

import "testing"

// EvictIdle forgets only flows whose last packet is older than the cutoff,
// and a returning flow is new again.
func TestFlowTrackerEvictIdle(t *testing.T) {
	tr := NewFlowTracker()
	pkt := func(ts float64, port int) *Packet {
		return &Packet{Timestamp: ts, Protocol: "tcp", SrcIP: "10.0.0.2", DstIP: "203.0.113.5", SrcPort: port, DstPort: 443}
	}
	tr.Process(pkt(0, 50001))   // goes idle
	tr.Process(pkt(100, 50002)) // still active
	gone := tr.EvictIdle(50)
	if len(gone) != 1 || len(tr.Flows()) != 1 {
		t.Fatalf("want 1 evicted and 1 kept, got %d evicted, %d kept", len(gone), len(tr.Flows()))
	}
	if _, _, isNew := tr.Process(pkt(200, 50001)); !isNew {
		t.Fatalf("an evicted flow that returns should count as new")
	}
}
