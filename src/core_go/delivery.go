// Delivery-pattern ("Group B") features: how a window's download traffic
// arrives -- in bursts or steadily, with idle slots or not -- and how often the
// client sends request-sized uploads. Same definitions as
// src/scripts/delivery_features.py, which computed them from the 2018-19 pcaps
// for training; streaming here, so a window costs a few counters, 100 slot
// counters and a count per distinct download packet length, never a packet buffer.
package core

import "math"

const (
	deliverySlot     = 0.1 // s: slot length for idle fraction and variability
	deliveryBurstGap = 0.1 // s: a gap this long between download packets ends a burst
	deliveryReqMin   = 150 // B: upload payload at least this large is a request
	deliveryReqGap   = 0.1 // s: request packets closer than this are one request
)

// DeliveryColumns are the CSV columns, in order.
var DeliveryColumns = []string{
	"down_burst_count", "down_burst_bytes_min", "down_burst_bytes_max", "down_burst_bytes_mean",
	"down_burst_duration_mean", "down_burst_duration_max", "down_burst_gap_mean", "down_burst_gap_max",
	"down_burst_largest_share", "down_idle_fraction", "down_slot_cv", "down_slot_peak_to_mean",
	"down_fullsize_share", "up_request_count", "up_request_interval_mean", "up_request_interval_max",
}

func isDeliveryColumn(c string) bool {
	for _, d := range DeliveryColumns {
		if c == d {
			return true
		}
	}
	return false
}

// DeliveryStats holds one window's values in DeliveryColumns order.
type DeliveryStats [16]float64

// NaNDelivery is the value for windows where these features weren't computed.
func NaNDelivery() DeliveryStats {
	var d DeliveryStats
	for i := range d {
		d[i] = math.NaN()
	}
	return d
}

type deliveryAcc struct {
	windowStart, windowSeconds float64

	// download bursts
	downPackets                  int
	downBytes                    float64
	lastDown, burstStart         float64
	burstBytes                   float64
	bursts                       int
	burstMin, burstMax, burstSum float64
	durSum, durMax               float64
	gapSum, gapMax               float64
	gaps                         int
	slots                        []float64
	lengths                      map[int]int
	maxLen                       int

	// upload requests
	reqs              int
	lastReq, reqStart float64
	ivSum, ivMax      float64
	ivs               int
}

func newDeliveryAcc(windowStart, windowSeconds float64) *deliveryAcc {
	n := int(math.Round(windowSeconds / deliverySlot))
	return &deliveryAcc{windowStart: windowStart, windowSeconds: windowSeconds, slots: make([]float64, n), lengths: map[int]int{}}
}

func (d *deliveryAcc) endBurst() {
	d.bursts++
	if d.bursts == 1 || d.burstBytes < d.burstMin {
		d.burstMin = d.burstBytes
	}
	if d.burstBytes > d.burstMax {
		d.burstMax = d.burstBytes
	}
	d.burstSum += d.burstBytes
	dur := d.lastDown - d.burstStart
	d.durSum += dur
	if dur > d.durMax {
		d.durMax = dur
	}
}

func (d *deliveryAcc) addDown(ts float64, wireLen int) {
	if d.downPackets > 0 && ts-d.lastDown >= deliveryBurstGap {
		d.endBurst()
		gap := (ts - d.lastDown) * 1000
		d.gapSum += gap
		d.gaps++
		if gap > d.gapMax {
			d.gapMax = gap
		}
		d.burstBytes = 0
		d.burstStart = ts
	}
	if d.downPackets == 0 {
		d.burstStart = ts
	}
	d.downPackets++
	d.downBytes += float64(wireLen)
	d.burstBytes += float64(wireLen)
	d.lastDown = ts
	slot := int((ts - d.windowStart) / deliverySlot)
	if slot < 0 {
		slot = 0
	}
	if slot >= len(d.slots) {
		slot = len(d.slots) - 1
	}
	d.slots[slot] += float64(wireLen)
	d.lengths[wireLen]++
	if wireLen > d.maxLen {
		d.maxLen = wireLen
	}
}

func (d *deliveryAcc) addUp(ts float64, payload int) {
	if payload < deliveryReqMin {
		return
	}
	if d.reqs == 0 || ts-d.lastReq >= deliveryReqGap {
		if d.reqs > 0 {
			iv := (ts - d.reqStart) * 1000
			d.ivSum += iv
			d.ivs++
			if iv > d.ivMax {
				d.ivMax = iv
			}
		}
		d.reqs++
		d.reqStart = ts
	}
	d.lastReq = ts
}

func (d *deliveryAcc) result() DeliveryStats {
	r := NaNDelivery()
	if d.downPackets == 0 {
		r[0], r[9] = 0, 1
	} else {
		d.endBurst()
		r[0] = float64(d.bursts)
		r[1], r[2], r[3] = d.burstMin, d.burstMax, d.burstSum/float64(d.bursts)
		r[4], r[5] = d.durSum/float64(d.bursts), d.durMax
		if d.gaps > 0 {
			r[6], r[7] = d.gapSum/float64(d.gaps), d.gapMax
		}
		r[8] = d.burstMax / d.downBytes
		var sum, peak float64
		idle := 0
		for _, v := range d.slots {
			sum += v
			if v > peak {
				peak = v
			}
			if v == 0 {
				idle++
			}
		}
		n := float64(len(d.slots))
		mean := sum / n
		r[9] = float64(idle) / n
		if mean > 0 {
			var ss float64
			for _, v := range d.slots {
				ss += (v - mean) * (v - mean)
			}
			r[10] = math.Sqrt(ss/n) / mean // population std, as numpy's std()
			r[11] = peak / mean
		}
		full := 0
		threshold := 0.9 * float64(d.maxLen)
		for l, c := range d.lengths {
			if float64(l) >= threshold {
				full += c
			}
		}
		r[12] = float64(full) / float64(d.downPackets)
	}
	r[13] = float64(d.reqs)
	if d.ivs > 0 {
		r[14], r[15] = d.ivSum/float64(d.ivs), d.ivMax
	}
	return r
}

func deliveryValues(d DeliveryStats) []string {
	v := make([]string, len(d))
	for i, x := range d {
		v[i] = formatFloat(x)
	}
	return v
}
