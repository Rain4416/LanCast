package main

import (
	"math"
	"slices"
)

const (
	frameMS    = 5
	clockRate  = 48000
	historyLen = 2400 / frameMS
	minLag     = 30 / frameMS // Let the capture callback, packetizer and Opus encoder finish first.
	maxTarget  = 1200
	maxPath    = maxTarget - minLag*frameMS - 10
	pathGap    = 8000 / frameMS
	driftLimit = 150
)

type frame struct {
	slot    int64
	payload []byte
	probe   uint64
}

type frameHistory [historyLen]frame

func (h *frameHistory) put(ms float64, payload []byte, probe uint64) {
	slot := int64(math.Round(ms / frameMS))
	if slot >= 0 {
		h[slot%historyLen] = frame{slot, payload, probe}
	}
}

func (h *frameHistory) forPeer(slot int64, id, activeProbe uint64) []byte {
	if slot < 0 || h[slot%historyLen].slot != slot {
		return nil
	}
	f := h[slot%historyLen]
	if f.probe != 0 && (f.probe != id || f.probe != activeProbe) {
		return nil
	}
	return f.payload
}

type timing struct {
	path          float64
	samples       []float64
	sampleKind    int
	sampleSlot    int64
	correction    int
	lag           int
	lastStep      int64
	ready         bool
	acoustic      bool
	route         float64
	reference     float64
	referenceKind int
	drift         float64
	outputSamples [3]float64
	outputCount   int
	outputSlot    int64
	outputDelay   float64
	outputKnown   bool
	outputBase    float64
	outputBased   bool
}

func (s *timing) observe(value float64, kind int, correction int, slot int64) {
	if correction >= -150 && correction <= 150 {
		s.correction = correction
	}
	if (kind != 1 && kind != 2) || math.IsNaN(value) || value < 0 || value > 900 {
		return
	}
	fresh := s.hasSamples(slot)
	// RTP playout and buffer estimates use different baselines. Do not mix them.
	if fresh && kind < s.sampleKind {
		return
	}
	if !fresh || kind != s.sampleKind {
		s.samples = s.samples[:0]
	}
	s.sampleKind, s.sampleSlot = kind, slot
	if len(s.samples) == 5 {
		copy(s.samples, s.samples[1:])
		s.samples = s.samples[:4]
	}
	s.samples = append(s.samples, value)
	if !s.stable() {
		return
	}
	var window [5]float64
	copy(window[:], s.samples)
	slices.Sort(window[:len(s.samples)])
	s.path = window[len(s.samples)/2]
	if s.acoustic {
		if s.referenceKind != kind {
			// Keep the measured speaker offset when telemetry resumes or changes source.
			s.reference, s.referenceKind = s.path-s.drift, kind
		}
		s.drift = max(-driftLimit, min(driftLimit, s.path-s.reference))
	}
}

func (s *timing) observeOutput(value float64, slot int64) {
	if math.IsNaN(value) || value < 0 || value > 500 {
		return
	}
	if slot-s.outputSlot > pathGap {
		s.outputCount = 0
	}
	s.outputSlot = slot
	if s.outputCount == len(s.outputSamples) {
		copy(s.outputSamples[:], s.outputSamples[1:])
		s.outputCount--
	}
	s.outputSamples[s.outputCount] = value
	s.outputCount++
	if s.outputCount < len(s.outputSamples) || slices.Max(s.outputSamples[:])-slices.Min(s.outputSamples[:]) > 18 {
		return
	}
	window := s.outputSamples
	slices.Sort(window[:])
	s.outputDelay, s.outputKnown = window[1], true
	if s.acoustic && !s.outputBased {
		s.outputBase, s.outputBased = s.outputDelay, true
	}
}

func (s *timing) estimatedPath() float64 {
	if !s.outputKnown {
		return s.path
	}
	if s.sampleKind == 2 {
		return s.path + s.outputDelay
	}
	// The jitter-buffer fallback already includes 20 ms for the output path.
	return max(0, s.path-20) + s.outputDelay
}

func (s *timing) hasSamples(slot int64) bool {
	return len(s.samples) > 0 && slot-s.sampleSlot <= pathGap
}

func (s *timing) stable() bool {
	if len(s.samples) < 3 {
		return false
	}
	recent := s.samples[len(s.samples)-3:]
	return slices.Max(recent)-slices.Min(recent) <= 22
}

func (s *timing) setAcoustic(route float64, slot int64) {
	s.acoustic = route >= -200 && route <= maxPath
	s.route = route
	s.referenceKind, s.drift = 0, 0
	s.outputBase, s.outputBased = s.outputDelay, s.acoustic && s.outputKnown &&
		s.outputCount >= len(s.outputSamples) && slot-s.outputSlot <= pathGap
	if s.acoustic && s.hasSamples(slot) && s.stable() {
		s.reference, s.referenceKind = s.path, s.sampleKind
	}
}

func (s *timing) effectiveRoute() float64 {
	drift := s.drift
	if s.outputBased {
		drift += s.outputDelay - s.outputBase
	}
	return max(-200, min(maxPath, s.route+max(-driftLimit, min(driftLimit, drift))))
}

func (s *timing) wantedMS(target int) float64 {
	if s.acoustic {
		return float64(target) - s.effectiveRoute()
	}
	return float64(target+s.correction) - s.estimatedPath()
}

func lagFor(wantMS float64) int {
	return max(minLag, min(historyLen-1, int(math.Round(wantMS/frameMS))))
}

func (s *timing) realign(slot int64, target int) {
	s.lag = lagFor(s.wantedMS(target))
	s.lastStep = slot
}

func (s *timing) step(slot int64, connectedAt int64, targetMS int) {
	wantMS := s.wantedMS(targetMS)
	want := lagFor(wantMS)
	if !s.ready {
		s.lag = want
		// Start with silent RTP so the native receiver can measure its path before we pick the audio.
		settled := s.hasSamples(slot) && s.stable() && math.Abs(s.samples[len(s.samples)-1]-s.path) <= 14
		age := slot - connectedAt
		s.ready = (s.acoustic && age >= 150/frameMS) || (settled && age >= 1200/frameMS) || age >= 2800/frameMS
		s.lastStep = slot
		return
	}
	errorMS := math.Abs(wantMS - float64(s.lag*frameMS))
	interval := int64(225 / frameMS)
	if errorMS >= 30 {
		interval = 125 / frameMS
	}
	if slot-s.lastStep < interval || want == s.lag || errorMS <= 4 {
		return
	}
	if want > s.lag {
		s.lag++
	} else {
		s.lag--
	}
	s.lastStep = slot
}

func wireTimestamp(slot int64) uint32 { return uint32(slot * (clockRate * frameMS / 1000)) }
