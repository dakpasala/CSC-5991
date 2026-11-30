//go:build linux && !cgo

package main

import (
	"fmt"
	"os"
	"reflect"

	"github.com/google/gopacket"
	"github.com/google/gopacket/pcapgo"
	"golang.org/x/sys/unix"
)

// captureHandle is the part of a packet source captureLoop needs.
type captureHandle interface {
	ReadPacketData() ([]byte, gopacket.CaptureInfo, error)
	Close()
}

// openCapture opens the interface with a Linux AF_PACKET raw socket
// (pcapgo.EthernetHandle), so a CGO_ENABLED=0 build needs no libpcap and no
// C toolchain. Promiscuous mode and the snaplen match the libpcap path: the
// capture buffer is snaplen bytes, so payload beyond the first snaplen bytes
// is never read, and CaptureInfo.Length still carries the true original
// length (from PACKET_AUXDATA), which is what ParsePacket uses.
func openCapture(iface string, snaplen int, bufferBytes int) (captureHandle, error) {
	h, err := pcapgo.NewEthernetHandle(iface)
	if err != nil {
		return nil, err
	}
	if bufferBytes > 0 {
		if err := setReceiveBuffer(h, bufferBytes); err != nil {
			h.Close()
			return nil, err
		}
	}
	if err := h.SetPromiscuous(true); err != nil {
		h.Close()
		return nil, err
	}
	if err := h.SetCaptureLength(snaplen); err != nil {
		h.Close()
		return nil, err
	}
	return h, nil
}

// setReceiveBuffer enlarges the capture socket's kernel receive buffer. The
// default (net.core.rmem_default, ~200 KB on the router) holds only ~150
// full-size packets, so a gigabit burst -- a video refilling its buffer, a
// download starting -- overflowed it within a millisecond: 2026-11-30 runs
// lost 1-3 % of packets even at a few Mbit/s average. SO_RCVBUFFORCE (root)
// bypasses net.core.rmem_max. pcapgo.EthernetHandle doesn't expose its socket,
// so its fd is read by reflection (gopacket v1.1.19's unexported "fd" int);
// gopacket's ring-buffer afpacket capture would avoid this but needs cgo,
// which the static router build can't use.
func setReceiveBuffer(h *pcapgo.EthernetHandle, bytes int) error {
	f := reflect.ValueOf(h).Elem().FieldByName("fd")
	if !f.IsValid() || f.Kind() != reflect.Int {
		return fmt.Errorf("can't find the capture socket in pcapgo.EthernetHandle (gopacket version changed?)")
	}
	fd := int(f.Int())
	if err := unix.SetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUFFORCE, bytes); err != nil {
		return fmt.Errorf("setting capture buffer to %d bytes: %w", bytes, err)
	}
	if got, err := unix.GetsockoptInt(fd, unix.SOL_SOCKET, unix.SO_RCVBUF); err == nil {
		// Linux reports double the requested size (it counts its bookkeeping).
		fmt.Fprintf(os.Stderr, "capture buffer: %.1f MB (kernel-reported)\n", float64(got)/(1<<20))
	}
	return nil
}

// captureStats reports what the kernel saw on the capture socket since the
// previous call: packets offered to it, and how many of those it dropped
// because live-router didn't read them in time (socket buffer full). Drops
// lose only live-router's copy -- the router still forwards the packet -- but
// the window's statistics then miss it. Linux's PACKET_STATISTICS resets on
// every read, so these are per-window deltas; its packet count includes the
// drops.
func captureStats(h captureHandle) (packets, drops uint64, ok bool) {
	eh, isEth := h.(*pcapgo.EthernetHandle)
	if !isEth {
		return 0, 0, false
	}
	st, err := eh.Stats()
	if err != nil {
		return 0, 0, false
	}
	return uint64(st.Packets), uint64(st.Drops), true
}
