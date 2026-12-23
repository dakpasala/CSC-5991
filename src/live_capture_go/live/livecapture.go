// Go port of src/live_capture/live_capture_pipeline.py -- captures real
// traffic off a network interface and writes window stats as they close.
//
// Unlike the Python version, this does NOT shell out to tcpdump and poll
// the filesystem for rotated files. Go doesn't have Python's GIL problem,
// so it can safely do genuine concurrent capture-and-process in a single
// process: one goroutine reads packets off the interface and sends them on
// a channel, the main goroutine drains that channel and closes out windows
// via the same core.WindowAccumulator the replay tool uses -- capture never
// blocks on computation, computation never waits on capture, no
// subprocess/file-rotation machinery needed at all. This is architecturally
// closer to what real router software actually looks like.
//
// Same two real limitations as the Python version, inherent to live
// capture off a NIC, not something this works around:
//   - No requests_history.json, so the 13 application-layer columns always
//     come out 0/NaN.
//   - No exp.txt, so there's no automatic ground-truth label (output
//     `label` column is the "live_unlabeled" placeholder).
//
// Captures at the same snaplen (200 bytes) as the existing dataset, so
// this never touches real payload bytes, consistent with the project's
// no-DPI premise throughout.
//
// Packet capture goes through libpcap (capture_pcap.go) wherever cgo is
// available, and through a pure-Go Linux AF_PACKET raw socket
// (capture_linux_nocgo.go) when built with CGO_ENABLED=0 -- that's the
// router build: cross-compiled on a Mac as one static binary, for an OpenWrt
// router with no C compiler. Both truncate to the same 200-byte snaplen
// and report the true original packet length.
//
// Requires root (or equivalent capture capabilities) to open the
// interface -- same privilege requirement as the Python version's tcpdump
// subprocess, just now needed directly by this binary instead.
//
// With -model-dir, every closed window is also labeled and the prediction
// appended to live_runs/live_predictions_..._.csv (see live_capture_go/
// inference): an XGBoost .json model is scored natively in Go, no Python
// needed; an AutoGluon directory is piped to src/inference/predict.py. In that
// mode the stats CSV is skipped unless -output is also given explicitly.
//
// Usage (run from src/, where go.mod lives):
//
//	sudo go run ./live_capture_go/live -interface eth0
//	sudo go run ./live_capture_go/live -interface eth0 -window-seconds 10 -output live_stats.csv
//	sudo go run ./live_capture_go/live -interface eth0 -model-dir ../AutogluonModels/window_10s_19468sessions_no_applayer_xgb22
//	sudo go run ./live_capture_go/live -interface eth0 -model-dir ../XGBoostModels/10s_no_applayer/final_option_c.json
package main

import (
	"encoding/csv"
	"flag"
	"fmt"
	"math"
	"net"
	"os"
	"os/signal"
	"runtime"
	"syscall"
	"time"

	core "csc5991/core_go"
	"csc5991/live_capture_go/inference"
)

const labelPlaceholder = "live_unlabeled"
const snaplen = 200

func main() {
	iface := flag.String("interface", "", `network interface to capture on, e.g. "eth0"`)
	windowSeconds := flag.Float64("window-seconds", 10, "window size in seconds")
	output := flag.String("output", "", "stats CSV path (default: timestamped live_statistics_<N>_second_window file; skipped with -model-dir unless given)")
	inferenceFlags := inference.RegisterFlags()
	perfOutput := flag.String("perf-output", "", "also write per-window CPU/timing/memory measurements to this CSV (see perf.go)")
	portDirection := flag.Bool("port-direction", true, "assign a flow first seen from a service port (<1024) as server->client (core.DirectionByServicePort); false = exact flow_tracker.py rule")
	excludeOwn := flag.Bool("exclude-own-traffic", false, "drop packets to/from this machine's own IP addresses. Use on a router capturing for its clients: its own ssh/management traffic isn't client traffic (and leaves with GSO, as oversized packets). Leave off when capturing on the client itself, where that traffic IS the client's")
	priority := flag.Bool("priority", false, "dry-run QoS: print/log which connections a router would prioritize from the labels (needs a Go-native .json -model-dir; changes nothing on the router)")
	prioMinPackets := flag.Int("priority-min-packets", 100, "-priority: packets a window needs before its label can start priority (per 10-second window; scaled to -window-seconds)")
	// 5 windows at >= 0.93: on the 2026-11-18 QoS runs (2 bulk HTTPS downloads
	// beside a QUIC video), 3 at 0.9 tagged a download in both runs within ~4
	// minutes (a download's own label was >= 0.9 in 31-40% of its windows);
	// 5 at 0.93, replayed on the same per-connection logs, tagged only the video.
	prioMaxMbps := flag.Float64("priority-max-mbps", 25, "-priority-by flow: a connection faster than this in a window (Mbit/s) can't build a streak there -- bulk downloads, not video players (0 = no cap)")
	// 5 of the last 8, each >= 0.3 MB (2026-12-01): replaying candidate rules
	// over every recorded run (src/scripts/replay_tagging_rules.py, 58 runs,
	// 5.9 h) tagged 61/65 sustained streams vs 60/65 for "5 in a row", with 0
	// tiny and 6 page-connection false tags vs 8 and 9. A 0.2 MB minimum,
	// deployed first, let a busy Twitch chat connection (~0.1-0.8 MB/window)
	// through in 3 of 6 live runs; the lowest real stream (Twitch 160p) carries
	// ~0.40 MB/window.
	prioStreak := flag.Int("priority-streak", 5, "-priority-by flow: confident windows (same service, >= -priority-min-confidence) a connection's own label needs among its last -priority-streak-of scored windows before it is tagged (quiet windows don't count)")
	prioStreakOf := flag.Int("priority-streak-of", 8, "-priority-by flow: the window of recent scored windows -priority-streak counts over; equal to -priority-streak means in a row")
	prioMinMB := flag.Float64("priority-min-mb", 0.3, "-priority-by flow: a window counts toward the streak only if the connection carried at least this many MB in it (per 10-second window; scaled to -window-seconds; 0 = no minimum)")
	prioMinConf := flag.Float64("priority-min-confidence", 0.93, "-priority: confidence a window's label needs before it can start priority")
	prioIdle := flag.Duration("priority-idle", 2*time.Minute, "-priority: drop a connection's priority after this long with no packets on it")
	flowIdleEvict := flag.Duration("flow-idle-evict", 10*time.Minute, "forget a flow after this long without packets (0 = never; the batch pipeline never does). Without it the window statistics remember every flow ever seen")
	captureBufferMB := flag.Float64("capture-buffer-mb", 8, "capture socket receive buffer (Linux AF_PACKET build; 0 = kernel default ~200 KB, which drops packets in gigabit bursts)")
	prioEnforce := flag.Bool("priority-enforce", false, "-priority: apply decisions, adding tagged connections to nftables set inet csc5991 video_flows (create it first with router/qos.sh up); without it -priority is a dry run")
	prioBy := flag.String("priority-by", "flow", `-priority: "flow" tags connections by their own label (each connection scored on its own packets); "window" tags the heaviest connections of a window by the window's label`)
	flowLog := flag.String("flow-log", "", "-priority-by flow: also write every scored connection's own label per window to this CSV (no IP addresses)")
	prioLog := flag.String("priority-log", "", "-priority: also write on/off events to this CSV (no IP addresses: flow hash, protocol, server port)")
	scoreWorkers := flag.Int("score-workers", runtime.NumCPU()-1, "-priority-by flow: goroutines scoring connections in parallel at each window close (default: cores - 1, leaving one for capture)")
	pcapOut := flag.String("pcap-output", "", "also record the classified packets (after -exclude-own-traffic) to this pcap, headers only (see -pcap-snaplen), for testing later models offline")
	pcapSnap := flag.Int("pcap-snaplen", 96, "-pcap-output: bytes kept per packet (Ethernet+IP+TCP/UDP headers fit in 96; payload content is cut)")
	maxDuration := flag.Duration("max-duration", 0, "stop by itself after this long (e.g. 10m), exactly as on Ctrl+C; 0 = run until stopped. A safety net for unattended runs: the router has no swap, and the accumulator's flow history only grows")
	flag.Parse()

	if *iface == "" {
		fmt.Fprintln(os.Stderr, "usage: live -interface <name> [-window-seconds 10] [-output path.csv] [-model-dir <predictor dir>]")
		os.Exit(1)
	}

	core.DirectionByServicePort = *portDirection
	runStartedAt := time.Now().Format("20060102_150405")
	var err error

	var out sinks
	if *output != "" || !inferenceFlags.Enabled() {
		out.statsPath = *output
		if out.statsPath == "" {
			os.MkdirAll("live_runs", 0755)
			out.statsPath = fmt.Sprintf("live_runs/live_statistics_%d_second_window_%s.csv", int(*windowSeconds), runStartedAt)
		}
		f, err := os.OpenFile(out.statsPath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644)
		if err != nil {
			fmt.Fprintln(os.Stderr, "error opening output file:", err)
			os.Exit(1)
		}
		defer f.Close()
		out.stats = csv.NewWriter(f)
		if err := out.stats.Write(core.CSVHeader()); err != nil {
			fmt.Fprintln(os.Stderr, "error writing CSV header:", err)
			os.Exit(1)
		}
		out.stats.Flush()
	}
	if inferenceFlags.Enabled() {
		os.MkdirAll("live_runs", 0755)
		cfg := inferenceFlags.Config(fmt.Sprintf("live_runs/live_predictions_%d_second_window_%s.csv", int(*windowSeconds), runStartedAt))
		out.labeler, err = inference.StartLabeler(cfg, core.CSVHeader())
		if err != nil {
			fmt.Fprintln(os.Stderr, "error starting inference:", err)
			os.Exit(1)
		}
		out.predictionsPath = cfg.OutputPath
		fmt.Fprintln(os.Stderr, "memory after model load:", memorySummary())
	}
	// Open the capture only now, after the model has loaded: the socket starts
	// queueing packets the moment it opens, and with it opened first the few
	// seconds of model parsing overflowed its buffer -- every 2026-11-30 run
	// lost ~5,000-8,000 packets in window 0.
	handle, err := openCapture(*iface, snaplen, int(*captureBufferMB*(1<<20)))
	if err != nil {
		fmt.Fprintln(os.Stderr, "error opening interface (needs root/capture capabilities):", err)
		os.Exit(1)
	}
	defer handle.Close()

	if *perfOutput != "" {
		out.perf, err = newPerfRecorder(*perfOutput)
		if err != nil {
			fmt.Fprintln(os.Stderr, "error opening perf output:", err)
			os.Exit(1)
		}
		out.perf.captured = func() (uint64, uint64, bool) { return captureStats(handle) }
		defer out.perf.Close()
	}

	sessionID := "live_" + runStartedAt
	var acc core.Accumulator // created once the first packet's timestamp gives us t0
	extract := inference.ExtractionFeatures(out.labeler, *inferenceFlags.AllFeatures)
	if extract != nil {
		fmt.Fprintf(os.Stderr, "computing only the model's %d features (-all-features to compute all %d columns)\n", len(extract), len(core.CSVHeader())-5)
	}

	if *priority {
		if _, ok := out.labeler.(*inference.Native); !ok {
			fmt.Fprintln(os.Stderr, "error: -priority needs a Go-native XGBoost .json -model-dir")
			os.Exit(1)
		}
		// -priority-min-packets and -priority-min-mb are given per 10-second
		// window (the length they were tuned on); a shorter window sees
		// proportionally fewer packets and bytes from the same stream.
		windowScale := *windowSeconds / 10
		minPackets := int(math.Max(1, math.Round(float64(*prioMinPackets)*windowScale)))
		out.prio, err = newPriorityManager(minPackets, *prioMinConf, *prioIdle, *prioLog)
		if err == nil && *prioBy == "flow" && *prioStreak > 1 {
			out.prio.streakNeed = *prioStreak
			out.prio.streakOf = *prioStreakOf
			out.prio.minWindowBytes = int64(*prioMinMB * 1e6 * windowScale)
		}
		if err == nil && *prioBy == "flow" && *prioMaxMbps > 0 {
			out.prio.maxWindowBytes = int64(*prioMaxMbps * 1e6 / 8 * *windowSeconds)
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, "error opening priority log:", err)
			os.Exit(1)
		}
		out.winBytes = map[core.FlowKey]int64{}
		switch *prioBy {
		case "flow":
			out.flows, err = newFlowScorer(out.labeler.(*inference.Native), *windowSeconds, minPackets, prioIdle.Seconds(), *flowLog, *scoreWorkers)
			if err != nil {
				fmt.Fprintln(os.Stderr, "error opening flow log:", err)
				os.Exit(1)
			}
		case "window":
		default:
			fmt.Fprintln(os.Stderr, `error: -priority-by must be "flow" or "window"`)
			os.Exit(1)
		}
		if *prioEnforce {
			if err := runNft("list set inet csc5991 video_flows"); err != nil {
				fmt.Fprintln(os.Stderr, "error: -priority-enforce needs the QoS setup on this router (sh qos.sh up):", err)
				os.Exit(1)
			}
			out.prio.enforce, out.prio.nft = true, runNft
			fmt.Fprintln(os.Stderr, "priority ENFORCED: tagged connections are marked for cake's Video tin")
		}
		rule := "a window"
		if *prioBy == "flow" {
			rule = fmt.Sprintf("%d of the last %d windows of a connection's OWN label, each %.1f MB to %.0f Mbit/s", *prioStreak, *prioStreakOf, *prioMinMB, *prioMaxMbps)
		}
		fmt.Fprintf(os.Stderr, "priority (dry run unless enforced): tag after %s with >= %d packets at confidence >= %.2f; release after %s idle or on close\n",
			rule, *prioMinPackets, *prioMinConf, *prioIdle)
	}

	var own map[string]bool
	if *excludeOwn {
		own = ownAddresses()
		fmt.Fprintf(os.Stderr, "excluding this machine's own traffic (%d local addresses)\n", len(own))
	}

	var rec *pcapRecorder
	if *pcapOut != "" {
		rec, err = newPcapRecorder(*pcapOut, *pcapSnap)
		if err != nil {
			fmt.Fprintln(os.Stderr, "error opening -pcap-output:", err)
			os.Exit(1)
		}
		defer rec.close() // every shutdown path returns from main
		fmt.Fprintf(os.Stderr, "recording packet headers (first %d bytes) to %s\n", *pcapSnap, *pcapOut)
	}

	pktChan := make(chan *core.Packet, 1024)
	go captureLoop(handle, pktChan, own, rec)

	sigChan := make(chan os.Signal, 1)
	signal.Notify(sigChan, os.Interrupt, syscall.SIGTERM)
	var deadline <-chan time.Time // nil (never fires) unless -max-duration is set
	if *maxDuration > 0 {
		deadline = time.After(*maxDuration)
	}

	fmt.Printf("capturing on %s, %gs windows -> %s (Ctrl+C to stop)\n", *iface, *windowSeconds, out.describe())

	for {
		select {
		case p, ok := <-pktChan:
			if !ok {
				fmt.Println("\ncapture ended")
				out.finish(acc)
				return
			}
			if acc == nil {
				acc, err = core.NewAccumulatorFor(extract, p.Timestamp, *windowSeconds, sessionID, labelPlaceholder)
				if err != nil {
					fmt.Fprintln(os.Stderr, "error:", err)
					os.Exit(1)
				}
				if sel, ok := acc.(*core.SelectiveAccumulator); ok {
					sel.EvictIdleAfter = flowIdleEvict.Seconds()
				}
				out.acc = acc
				out.t0 = p.Timestamp
			}
			start := time.Now()
			rows := acc.HandlePacket(p)
			took := time.Since(start)
			out.now = p.Timestamp
			if len(rows) == 0 {
				if out.perf != nil {
					out.perf.packetHandled(took)
				}
			}
			// A window-closing call's time is (almost all) the close itself;
			// split it if a traffic gap closed several windows at once.
			for _, row := range rows {
				out.writeRow(row, took/time.Duration(len(rows)))
			}
			// This packet belongs to the window now open (after any closes above).
			if out.prio != nil {
				key := core.FlowKeyOf(p)
				out.winBytes[key] += int64(p.WireLen)
				out.prio.observe(p, key)
				if out.flows != nil {
					out.flows.observe(p, key, out.t0)
				}
			}
		case <-sigChan:
			fmt.Println("\nstopping capture...")
			out.finish(acc)
			return
		case <-deadline:
			fmt.Printf("\n-max-duration %s reached, stopping capture...\n", *maxDuration)
			out.finish(acc)
			return
		}
	}
}

// sinks is where each closed window row goes: the stats CSV, the
// labeler (Go-native XGBoost or the predict.py sidecar), or both -- whichever were enabled by the flags.
type sinks struct {
	stats           *csv.Writer
	statsPath       string
	labeler         inference.Labeler
	predictionsPath string
	rowsWritten     int
	perf            *perfRecorder
	acc             core.Accumulator
	prio            *priorityManager
	winBytes        map[core.FlowKey]int64 // bytes per flow in the open window, for -priority
	flows           *flowScorer            // -priority-by flow: per-connection labels
	t0              float64                // first packet's capture time (the window clock's origin)
	now             float64                // capture time of the latest packet
}

func (s *sinks) describe() string {
	switch {
	case s.stats != nil && s.labeler != nil:
		return s.statsPath + " + predictions " + s.predictionsPath
	case s.labeler != nil:
		return "predictions " + s.predictionsPath
	default:
		return s.statsPath
	}
}

// captureLoop reads packets off the interface and sends them on a channel
// -- this goroutine never blocks on window computation, matching the
// Python version's "tcpdump never pauses" guarantee, just without needing
// an external process to get it.
func captureLoop(handle captureHandle, out chan<- *core.Packet, own map[string]bool, rec *pcapRecorder) {
	for {
		data, ci, err := handle.ReadPacketData()
		if err != nil {
			close(out)
			return
		}
		ts := float64(ci.Timestamp.UnixNano()) / 1e9
		p := core.ParsePacket(data, ts, ci.Length)
		if p == nil || own[p.SrcIP] || own[p.DstIP] {
			continue
		}
		rec.write(data, ci)
		out <- p
	}
}

// ownAddresses is every IP address on this machine's interfaces, in the
// same string form core.ParsePacket produces (net.IP.String()).
func ownAddresses() map[string]bool {
	own := map[string]bool{}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		fmt.Fprintln(os.Stderr, "warning: can't list local addresses, not excluding own traffic:", err)
		return own
	}
	for _, a := range addrs {
		if ipnet, ok := a.(*net.IPNet); ok {
			own[ipnet.IP.String()] = true
		}
	}
	return own
}

// finish writes the final partial window, then (if inference is on) waits
// for predict.py to score everything still queued before exiting, so no
// window's prediction is lost on Ctrl+C.
func (s *sinks) finish(acc core.Accumulator) {
	if acc != nil { // nil means we never saw a single parseable packet
		start := time.Now()
		row := acc.Flush()
		s.writeRow(row, time.Since(start))
	}
	if s.prio != nil {
		s.prio.close()
	}
	if s.flows != nil {
		s.flows.close()
	}
	if s.labeler != nil {
		fmt.Println("waiting for remaining predictions...")
		if err := s.labeler.Close(); err != nil {
			fmt.Fprintln(os.Stderr, "predict.py exited with error:", err)
		}
	}
	fmt.Printf("%d windows -> %s\n", s.rowsWritten, s.describe())
}

func (s *sinks) writeRow(row core.WindowRow, closeDur time.Duration) {
	values := row.Values()
	if s.stats != nil {
		if err := s.stats.Write(values); err != nil {
			fmt.Fprintln(os.Stderr, "error writing CSV row:", err)
			return
		}
		s.stats.Flush()
	}
	var infer time.Duration
	haveInfer := false
	if s.labeler != nil {
		s.labeler.Send(values)
		if n, ok := s.labeler.(*inference.Native); ok {
			infer, haveInfer = n.LastScore(), true
		}
	}
	if s.perf != nil {
		s.perf.windowClosed(row, closeDur, infer, haveInfer, s.acc)
	}
	if s.prio != nil {
		if s.flows != nil {
			s.prio.flowsClosed(row.WindowIndex, s.flows.windowClosed(row.WindowIndex, s.now), s.now)
		} else {
			pred := s.labeler.(*inference.Native).LastPrediction()
			s.prio.windowClosed(row.WindowIndex, row.Total.PacketCount, pred.Label, pred.Confidence, s.winBytes, s.now)
		}
		s.prio.refresh()
		s.winBytes = map[core.FlowKey]int64{}
	}
	s.rowsWritten++
	fmt.Printf("window %d closed\n", row.WindowIndex)
}
