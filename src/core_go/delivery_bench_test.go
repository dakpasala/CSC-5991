package core

import (
	"fmt"
	"testing"
)

// The router at heavy load: one accumulator per connection (live/flows.go),
// each fed its own connection's packets. 256 connections, 10 s windows, a
// download packet every ~10 ms per connection plus an ACK per 2 packets.
func benchConnections(b *testing.B, features []string) {
	const conns = 256
	accs := make([]*SelectiveAccumulator, conns)
	for i := range accs {
		a, err := NewSelectiveAccumulator(features, 0, 10, "bench", "")
		if err != nil {
			b.Fatal(err)
		}
		accs[i] = a
	}
	pkts := make([]Packet, conns*2)
	for i := 0; i < conns; i++ {
		pkts[2*i] = Packet{Protocol: "tcp", SrcIP: "203.0.113.1", DstIP: "192.168.1.188", SrcPort: 443, DstPort: 40000 + i, WireLen: 1514, PayloadSize: 1448, Flags: FlagACK}
		pkts[2*i+1] = Packet{Protocol: "tcp", SrcIP: "192.168.1.188", DstIP: "203.0.113.1", SrcPort: 40000 + i, DstPort: 443, WireLen: 66, Flags: FlagACK}
	}
	b.ReportAllocs()
	b.ResetTimer()
	ts := 0.0
	for n := 0; n < b.N; n++ {
		i := n % conns
		ts += 0.00004 // ~25k packets/s over all connections
		p := pkts[2*i]
		if n%3 == 2 {
			p = pkts[2*i+1]
		}
		p.Timestamp = ts
		accs[i].HandlePacket(&p)
	}
}

func shapeFeatures() []string {
	f := []string{"num_flows", "num_new_flows", "num_continuing_flows", "frac_udp"}
	for _, d := range []string{"up", "down"} {
		f = append(f, d+"_packet_count", d+"_byte_count", d+"_throughput_bps")
		for _, m := range []string{"payload_size", "packet_size", "interarrival_time"} {
			for _, s := range []string{"min", "max", "mean"} {
				f = append(f, fmt.Sprintf("%s_%s_%s", d, m, s))
			}
		}
	}
	return f
}

func BenchmarkConnectionsShape(b *testing.B)    { benchConnections(b, shapeFeatures()) }
func BenchmarkConnectionsDelivery(b *testing.B) { benchConnections(b, append(shapeFeatures(), DeliveryColumns...)) }
