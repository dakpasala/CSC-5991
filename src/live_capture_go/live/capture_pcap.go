//go:build cgo || !linux

package main

import (
	"github.com/google/gopacket"
	"github.com/google/gopacket/pcap"
)

// captureHandle is the part of a packet source captureLoop needs.
type captureHandle interface {
	ReadPacketData() ([]byte, gopacket.CaptureInfo, error)
	Close()
}

// openCapture opens the interface through libpcap (cgo), in promiscuous
// mode, truncating each packet to snaplen bytes. bufferBytes is ignored:
// libpcap sizes its own buffer (2 MB by default).
func openCapture(iface string, snaplen int, bufferBytes int) (captureHandle, error) {
	return pcap.OpenLive(iface, int32(snaplen), true, pcap.BlockForever)
}

var lastPcapReceived, lastPcapDropped uint64

// captureStats: libpcap's counters are cumulative, so report the change since
// the previous call (matching the AF_PACKET path's per-window deltas).
func captureStats(h captureHandle) (packets, drops uint64, ok bool) {
	ph, isPcap := h.(*pcap.Handle)
	if !isPcap {
		return 0, 0, false
	}
	st, err := ph.Stats()
	if err != nil {
		return 0, 0, false
	}
	recv, drop := uint64(st.PacketsReceived), uint64(st.PacketsDropped)
	packets, drops = recv-lastPcapReceived, drop-lastPcapDropped
	lastPcapReceived, lastPcapDropped = recv, drop
	return packets, drops, true
}
