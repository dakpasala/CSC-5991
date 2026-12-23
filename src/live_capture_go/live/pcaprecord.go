package main

import (
	"bufio"
	"fmt"
	"os"
	"sync"

	"github.com/google/gopacket"
	"github.com/google/gopacket/layers"
	"github.com/google/gopacket/pcapgo"
)

// pcapRecorder writes the packets live-router classifies (after the
// -exclude-own-traffic filter) to a pcap, cut to the first snap bytes:
// Ethernet/IP/TCP-or-UDP headers but no payload content, with each packet's
// true original length kept in the record. The replay tool and
// src/scripts/delivery_features.py read it like the 2018-19 dump.pcap files,
// so any later model can be tested on this traffic offline.
type pcapRecorder struct {
	mu   sync.Mutex
	f    *os.File
	buf  *bufio.Writer
	w    *pcapgo.Writer
	snap int
	n    int
}

func newPcapRecorder(path string, snap int) (*pcapRecorder, error) {
	f, err := os.Create(path)
	if err != nil {
		return nil, err
	}
	buf := bufio.NewWriterSize(f, 1<<20)
	w := pcapgo.NewWriter(buf)
	if err := w.WriteFileHeader(uint32(snap), layers.LinkTypeEthernet); err != nil {
		f.Close()
		return nil, err
	}
	return &pcapRecorder{f: f, buf: buf, w: w, snap: snap}, nil
}

func (r *pcapRecorder) write(data []byte, ci gopacket.CaptureInfo) {
	if r == nil {
		return
	}
	if len(data) > r.snap {
		data = data[:r.snap]
	}
	ci.CaptureLength = len(data)
	r.mu.Lock()
	if err := r.w.WritePacket(ci, data); err == nil {
		r.n++
	}
	r.mu.Unlock()
}

func (r *pcapRecorder) close() {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.buf.Flush()
	r.f.Close()
	fmt.Fprintf(os.Stderr, "recorded %d packet headers to %s\n", r.n, r.f.Name())
}
