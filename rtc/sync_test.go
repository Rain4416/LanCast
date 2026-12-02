package main

import (
	"bytes"
	"math"
	"strings"
	"testing"
)

func TestHistoryUsesCaptureTimelineAndExpiresOldAudio(t *testing.T) {
	var h frameHistory
	h.put(104.8, []byte{1}, 0)
	h.put(114.8, []byte{2}, 0)
	if !bytes.Equal(h.forPeer(10, 0, 0), []byte{1}) || !bytes.Equal(h.forPeer(11, 0, 0), []byte{2}) || h.forPeer(9, 0, 0) != nil {
		t.Fatal("packet mapped to the wrong capture slot")
	}
	h.put((10+historyLen)*frameMS, []byte{3}, 0)
	if h.forPeer(10, 0, 0) != nil || !bytes.Equal(h.forPeer(10+historyLen, 0, 0), []byte{3}) {
		t.Fatal("ring returned stale audio")
	}
}

func TestDifferentPathsStayAlignedWithoutClientReports(t *testing.T) {
	const target = 250
	for _, path := range []float64{30, 70, 175} {
		s := timing{path: 45}
		for i := 0; i < 5; i++ {
			s.observe(path+float64(i-2), 2, 0, 2000+int64(i)*25)
		}
		s.step(2100, 2000, target)
		if s.ready {
			t.Fatal("started playback before the measurement settled")
		}
		s.step(2120, 2000, target)
		if !s.ready || math.Abs(float64(s.lag*frameMS)+path-target) > 5 {
			t.Fatalf("unaligned path %.1f: %+v", path, s)
		}
		lag := s.lag
		for i := int64(2121); i < 100_000; i++ {
			s.step(i, 2000, target)
		}
		if s.lag != lag {
			t.Fatal("calibration expired without reports")
		}
	}
}

func TestFallbackAndCorrection(t *testing.T) {
	s := timing{path: 45}
	for slot := int64(2000); slot <= 2060; slot += 30 {
		s.observe(65, 1, 0, slot)
	}
	s.step(2280, 2000, 250)
	if !s.ready || s.path != 65 {
		t.Fatalf("missing timestamp fallback: %+v", s)
	}
	previous := s.lag
	s.observe(math.NaN(), 0, -45, 2330)
	s.step(2330, 2000, 250)
	if s.lag != previous-1 {
		t.Fatalf("changing correction must step by one packet: %+v", s)
	}
	for i := 0; i < 1000; i++ {
		s.step(int64(2331+i), 2000, 250)
	}
	if s.lag >= previous-1 || !s.ready {
		t.Fatalf("correction did not converge: %+v", s)
	}
}

func TestAcousticRouteWithoutBaselineIgnoresAbsoluteBrowserEstimate(t *testing.T) {
	s := timing{path: 45, ready: true, lag: 20}
	// A locked phone can take 310 ms after send even when its browser reports 45 ms.
	s.setAcoustic(310, 1000)
	s.realign(1000, 350)
	if s.lag*frameMS+310 != 350 {
		t.Fatalf("actual late route wasn't aligned: %+v", s)
	}
	for slot := int64(1001); slot < 10000; slot++ {
		if slot%37 == 0 {
			s.observe(70, 2, 150, slot)
		}
		s.step(slot, 900, 350)
	}
	if s.lag*frameMS+310 != 350 {
		t.Fatalf("foreground reports overrode the settled physical route: %+v", s)
	}
	s.realign(10000, 500)
	if s.lag*frameMS+310 != 500 {
		t.Fatal("a common target increase must move the physical route too")
	}
	s.setAcoustic(math.NaN(), 10001)
	s.realign(10001, 250)
	if s.lag*frameMS == 190 {
		t.Fatal("rollback did not restore browser-based timing")
	}
}

func TestCalibratedReceiverCorrectsLateDriftWithoutLosingItsSpeakerOffset(t *testing.T) {
	const target, speakerOffset = 250, 35
	s := timing{path: 45, ready: true}
	for i := 0; i < 5; i++ {
		s.observe(60, 2, 0, 840+int64(i)*40)
	}
	s.setAcoustic(60+speakerOffset, 1000)
	s.realign(1000, target)
	if got := s.lag*frameMS + 60 + speakerOffset - target; got < -5 || got > 5 {
		t.Fatalf("did not start on the common timeline: error %d ms", got)
	}
	for slot := int64(7000); slot <= 8000; slot++ {
		if slot%40 == 0 {
			s.observe(120, 2, 0, slot)
		}
		s.step(slot, 900, target)
	}
	if got := s.lag*frameMS + 120 + speakerOffset - target; got < -10 || got > 10 {
		t.Fatalf("left the receiver %d ms off the common timeline after its path changed", got)
	}
}

func TestCalibratedReceiverHoldsWhileSuspendedAndRebasesWithoutJump(t *testing.T) {
	s := timing{path: 45, ready: true}
	for i := int64(0); i < 5; i++ {
		s.observe(70, 2, 0, 840+i*40)
	}
	s.setAcoustic(100, 1000)
	s.realign(1000, 250)
	// Neither an isolated spike nor a single update after a long freeze should move audio.
	s.observe(200, 2, 0, 1030)
	s.observe(150, 2, 0, 5000)
	s.step(5000, 800, 250)
	if s.effectiveRoute() != 100 || s.lag != 15 {
		t.Fatalf("changed the saved alignment on one report: %+v", s)
	}
	for slot := int64(6000); slot <= 6400; slot += 40 {
		s.observe(45, 1, 0, slot)
	}
	s.step(6480, 800, 250)
	if s.effectiveRoute() != 100 || s.lag != 15 {
		t.Fatalf("used the difference between two reporting methods as drift: %+v", s)
	}
	for slot := int64(6500); slot <= 7100; slot++ {
		if slot%40 == 0 {
			s.observe(75, 1, 0, slot)
		}
		s.step(slot, 800, 250)
	}
	if got := s.lag*frameMS + 130; got < 240 || got > 260 {
		t.Fatalf("fallback could not correct sustained buffer growth: %+v", s)
	}
}

func TestAcousticFramesOnlyReachTheSelectedPeer(t *testing.T) {
	var h frameHistory
	h.put(200, []byte{2}, 223)
	if h.forPeer(20, 91, 223) != nil || h.forPeer(20, 223, 0) != nil || !bytes.Equal(h.forPeer(20, 223, 223), []byte{2}) {
		t.Fatal("calibration audio escaped its session or did not reach the selected device")
	}
	h.put(210, []byte{3}, 0)
	if !bytes.Equal(h.forPeer(21, 91, 223), []byte{3}) {
		t.Fatal("the calibration gate removed regular audio")
	}
}

func TestRTPClockWrap(t *testing.T) {
	last := int64((1 << 32) / (clockRate * frameMS / 1000))
	if wireTimestamp(last+1)-wireTimestamp(last) != 480 {
		t.Fatal("RTP timestamp did not wrap at the Opus clock rate")
	}
}

func TestReceiveOnlyOffersDoNotRetainRemoteCandidateAddresses(t *testing.T) {
	const offer = "v=0\r\no=- 1729 1 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nc=IN IP4 0.0.0.0\r\na=recvonly\r\na=candidate:1 1 udp 123 192.0.2.1 1234 typ host\r\na=end-of-candidates\r\n"
	if sanitized, ok := parseOffer(offer); !ok || strings.Contains(sanitized, "candidate") || strings.Contains(sanitized, "192.0.2.1") {
		t.Fatal("did not safely parse receive-only offer")
	}
	if _, ok := parseOffer(strings.Replace(offer, "recvonly", "sendrecv", 1)); ok {
		t.Fatal("accepted an offer that could send audio")
	}
}
