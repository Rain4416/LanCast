package main

/*
#include <mach/mach_time.h>
#include <stdint.h>
static inline double hostMilliseconds(void) {
    mach_timebase_info_data_t info;
    mach_timebase_info(&info);
    return (double)mach_absolute_time() * info.numer / info.denom / 1000000.0;
}
*/
import "C"

import (
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"math"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/pion/ice/v4"
	"github.com/pion/interceptor"
	"github.com/pion/rtp"
	"github.com/pion/sdp/v3"
	"github.com/pion/webrtc/v4"
)

const maxPeers = 16

var (
	instances sync.Map
	nextHost  atomic.Uint64
	opus      = webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: clockRate, Channels: 2,
		SDPFmtpLine: "minptime=5;stereo=1;sprop-stereo=1"}
	opusSilence = []byte{0xec, 0xff, 0xfe} // 5 ms stereo Opus silence.
)

type peer struct {
	id          uint64
	remote      string
	device      string
	label       string
	pc          *webrtc.PeerConnection
	track       *webrtc.TrackLocalStaticRTP
	connectedAt int64
	connected   bool
	lastSlot    int64
	number      uint16
	timing      timing
	expires     *time.Timer
}

type relay struct {
	mu      sync.Mutex
	peers   map[uint64]*peer
	muxt    ice.UDPMux
	frames  frameHistory
	target  int
	probe   uint64
	stopped bool
	done    chan struct{}
}

func instance(handle C.uint64_t) *relay {
	r, _ := instances.Load(uint64(handle))
	if r == nil {
		return nil
	}
	return r.(*relay)
}

func isLANInterface(name string) bool {
	return name == "lo0" || strings.HasPrefix(name, "en") || strings.HasPrefix(name, "bridge")
}

//export LanRTCStart
func LanRTCStart(target C.uint32_t) C.uint64_t {
	mux, err := ice.NewMultiUDPMuxFromPort(0, ice.UDPMuxFromPortWithInterfaceFilter(isLANInterface),
		ice.UDPMuxFromPortWithNetworks(ice.NetworkTypeUDP4), ice.UDPMuxFromPortWithLoopback())
	if err != nil {
		return 0
	}
	r := &relay{peers: make(map[uint64]*peer), target: min(maxTarget, max(100, int(target))), done: make(chan struct{}),
		muxt: mux}
	id := nextHost.Add(1)
	instances.Store(id, r)
	go r.run()
	return C.uint64_t(id)
}

//export LanRTCStop
func LanRTCStop(handle C.uint64_t) {
	value, ok := instances.LoadAndDelete(uint64(handle))
	if !ok {
		return
	}
	r := value.(*relay)
	r.mu.Lock()
	r.stopped = true
	peers := r.peers
	r.peers = make(map[uint64]*peer)
	for _, p := range peers {
		p.expires.Stop()
	}
	r.mu.Unlock()
	close(r.done)
	_ = r.muxt.Close()
	for _, p := range peers {
		go p.pc.Close()
	}
}

//export LanRTCWrite
func LanRTCWrite(handle C.uint64_t, bytes *C.uint8_t, length C.int, capturedMS C.double, probe C.uint64_t) {
	r := instance(handle)
	if r == nil || bytes == nil || length < 1 || length > 1276 || math.IsNaN(float64(capturedMS)) || math.IsInf(float64(capturedMS), 0) {
		return
	}
	payload := C.GoBytes(unsafe.Pointer(bytes), length)
	r.mu.Lock()
	r.frames.put(float64(capturedMS), payload, uint64(probe))
	r.mu.Unlock()
}

func parseOffer(raw string) (string, bool) {
	var offer sdp.SessionDescription
	if err := offer.UnmarshalString(raw); err != nil || len(offer.MediaDescriptions) != 1 {
		return "", false
	}
	media := offer.MediaDescriptions[0]
	if media.MediaName.Media != "audio" {
		return "", false
	}
	if _, ok := media.Attribute("recvonly"); !ok {
		return "", false
	}
	// ICE-lite learns peer-reflexive addresses from the browser's connectivity checks.
	// Never dial (or resolve mDNS names from) candidate addresses supplied in a join request.
	strip := func(attrs []sdp.Attribute) []sdp.Attribute {
		kept := attrs[:0]
		for _, attr := range attrs {
			if attr.Key != "candidate" && attr.Key != "end-of-candidates" {
				kept = append(kept, attr)
			}
		}
		return kept
	}
	offer.Attributes = strip(offer.Attributes)
	media.Attributes = strip(media.Attributes)
	bytes, err := offer.Marshal()
	return string(bytes), err == nil
}

func (r *relay) register(pc *webrtc.PeerConnection, track *webrtc.TrackLocalStaticRTP, ip, device, label string, route float64) *peer {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.stopped || len(r.peers) >= maxPeers {
		return nil
	}
	var bytes [8]byte
	_, _ = rand.Read(bytes[:])
	id := binary.LittleEndian.Uint64(bytes[:])
	if id == 0 || r.peers[id] != nil {
		return nil
	}
	p := &peer{id: id, remote: ip, device: device, label: label, pc: pc, track: track, number: uint16(id >> 48), timing: timing{path: 45}}
	p.timing.setAcoustic(route, 0)
	r.peers[id] = p
	p.expires = time.AfterFunc(12*time.Second, func() { r.remove(id, "", true) })
	return p
}

func (r *relay) remove(id uint64, remote string, onlyUnconnected bool) {
	r.mu.Lock()
	p := r.peers[id]
	if p == nil || (remote != "" && p.remote != remote) || (onlyUnconnected && p.connectedAt != 0) {
		r.mu.Unlock()
		return
	}
	delete(r.peers, id)
	if r.probe == id {
		r.probe = 0
	}
	p.expires.Stop()
	r.mu.Unlock()
	go p.pc.Close()
}

//export LanRTCOffer
func LanRTCOffer(handle C.uint64_t, request, remote, device, label *C.char, route C.double, answer **C.char) C.uint64_t {
	r := instance(handle)
	ip := net.ParseIP(C.GoString(remote)).To4()
	if r == nil || ip == nil {
		return 0
	}
	offer, ok := parseOffer(C.GoString(request))
	if !ok {
		return 0
	}
	settings := webrtc.SettingEngine{}
	settings.SetLite(true)
	settings.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	settings.SetICEMulticastDNSMode(ice.MulticastDNSModeDisabled)
	settings.SetIncludeLoopbackCandidate(ip.IsLoopback())
	settings.SetInterfaceFilter(isLANInterface)
	settings.SetIPFilter(func(candidate net.IP) bool { return ip.IsLoopback() == candidate.IsLoopback() })
	settings.SetRemoteIPFilter(ip.Equal)
	settings.SetICEUDPMux(r.muxt)
	engine, interceptors := &webrtc.MediaEngine{}, &interceptor.Registry{}
	if engine.RegisterCodec(webrtc.RTPCodecParameters{RTPCodecCapability: opus, PayloadType: 111}, webrtc.RTPCodecTypeAudio) != nil ||
		webrtc.ConfigureRTCPReports(interceptors) != nil {
		return 0
	}
	api := webrtc.NewAPI(webrtc.WithSettingEngine(settings), webrtc.WithMediaEngine(engine), webrtc.WithInterceptorRegistry(interceptors))
	pc, err := api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		return 0
	}
	track, err := webrtc.NewTrackLocalStaticRTP(opus, "audio", "lancast")
	if err != nil {
		_ = pc.Close()
		return 0
	}
	p := r.register(pc, track, ip.String(), C.GoString(device), C.GoString(label), float64(route))
	if p == nil {
		_ = pc.Close()
		return 0
	}
	joined := false
	defer func() {
		if !joined {
			r.remove(p.id, "", false)
		}
	}()
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed {
			r.remove(p.id, "", false)
			return
		}
		r.mu.Lock()
		defer r.mu.Unlock()
		p.connected = state == webrtc.PeerConnectionStateConnected
		if p.connected && p.connectedAt == 0 {
			p.connectedAt = int64(float64(C.hostMilliseconds()) / frameMS)
			p.expires.Stop()
		}
	})
	sender, err := pc.AddTrack(track)
	if err != nil || pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: offer}) != nil {
		return 0
	}
	go func() {
		var buffer [1500]byte
		for {
			if _, _, err := sender.Read(buffer[:]); err != nil {
				return
			}
		}
	}()
	description, err := pc.CreateAnswer(nil)
	if err != nil {
		return 0
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	if pc.SetLocalDescription(description) != nil {
		return 0
	}
	timer := time.NewTimer(2 * time.Second)
	defer timer.Stop()
	select {
	case <-gathered:
	case <-timer.C:
		return 0
	case <-r.done:
		return 0
	}
	local := pc.LocalDescription()
	if local == nil || !strings.Contains(local.SDP, "a=candidate:") {
		return 0
	}
	*answer = C.CString(local.SDP)
	joined = true
	return C.uint64_t(p.id)
}

//export LanRTCRemove
func LanRTCRemove(handle, id C.uint64_t, remote *C.char) {
	if r := instance(handle); r != nil {
		r.remove(uint64(id), C.GoString(remote), false)
	}
}

//export LanRTCCount
func LanRTCCount(handle C.uint64_t) C.int {
	r := instance(handle)
	if r == nil {
		return 0
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	var count C.int
	for _, p := range r.peers {
		if p.connected {
			count++
		}
	}
	return count
}

//export LanRTCTiming
func LanRTCTiming(handle, id C.uint64_t, remote *C.char, path C.double, kind, correction C.int, output C.double) *C.char {
	r := instance(handle)
	if r == nil {
		return nil
	}
	r.mu.Lock()
	p := r.peers[uint64(id)]
	if p == nil || p.remote != C.GoString(remote) {
		r.mu.Unlock()
		return nil
	}
	slot := int64(float64(C.hostMilliseconds()) / frameMS)
	p.timing.observe(float64(path), int(kind), int(correction), slot)
	p.timing.observeOutput(float64(output), slot)
	report := struct {
		Ready    bool `json:"ready"`
		Measured bool `json:"measured"`
		Acoustic bool `json:"acoustic"`
		Target   int  `json:"target"`
		Delay    int  `json:"delay"`
		Delta    int  `json:"delta"`
	}{Ready: p.timing.ready, Measured: p.timing.hasSamples(slot) && p.timing.stable(), Acoustic: p.timing.acoustic, Target: r.target,
		Delay: int(math.Round(p.timing.estimatedPath())) + p.timing.lag*frameMS}
	if p.timing.acoustic {
		report.Delay = int(math.Round(p.timing.effectiveRoute())) + p.timing.lag*frameMS
	}
	report.Delta = report.Delay - report.Target
	r.mu.Unlock()
	bytes, _ := json.Marshal(report)
	return C.CString(string(bytes))
}

//export LanRTCDevices
func LanRTCDevices(handle C.uint64_t) *C.char {
	r := instance(handle)
	if r == nil {
		return nil
	}
	type device struct {
		ID       uint64   `json:"id,string"`
		Device   string   `json:"device"`
		Label    string   `json:"label"`
		Ready    bool     `json:"ready"`
		Acoustic bool     `json:"acoustic"`
		Route    *float64 `json:"route,omitempty"`
	}
	r.mu.Lock()
	list := make([]device, 0, len(r.peers))
	for _, p := range r.peers {
		if p.connected && p.device != "" {
			var route *float64
			if p.timing.acoustic {
				effective := p.timing.effectiveRoute()
				route = &effective
			}
			list = append(list, device{p.id, p.device, p.label, p.timing.ready, p.timing.acoustic, route})
		}
	}
	r.mu.Unlock()
	bytes, _ := json.Marshal(list)
	return C.CString(string(bytes))
}

//export LanRTCProbeStart
func LanRTCProbeStart(handle, id C.uint64_t) C.int {
	r := instance(handle)
	if r == nil {
		return -1
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	p := r.peers[uint64(id)]
	if r.stopped || r.probe != 0 || p == nil || !p.connected || !p.timing.ready {
		return -1
	}
	r.probe = uint64(id)
	return C.int(p.timing.lag * frameMS)
}

//export LanRTCProbeEnd
func LanRTCProbeEnd(handle, id C.uint64_t) {
	if r := instance(handle); r != nil {
		r.mu.Lock()
		if r.probe == uint64(id) {
			r.probe = 0
		}
		r.mu.Unlock()
	}
}

//export LanRTCAlign
func LanRTCAlign(handle, id C.uint64_t, route C.double, target C.int) C.int {
	r := instance(handle)
	if r == nil || target < 100 || target > maxTarget {
		return 0
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.stopped || r.probe != 0 {
		return 0
	}
	slot := int64(float64(C.hostMilliseconds()) / frameMS)
	if id != 0 {
		p := r.peers[uint64(id)]
		if p == nil || !p.connected {
			return 0
		}
		p.timing.setAcoustic(float64(route), slot)
	}
	shifted := r.target != int(target)
	r.target = int(target)
	for _, p := range r.peers {
		if shifted || p.id == uint64(id) {
			p.timing.realign(slot, r.target)
		}
	}
	return 1
}

type delivery struct {
	track   *webrtc.TrackLocalStaticRTP
	number  uint16
	payload []byte
}

func (r *relay) deliver(slot int64, queued []delivery) []delivery {
	r.mu.Lock()
	for _, p := range r.peers {
		if !p.connected {
			continue
		}
		if p.id != r.probe {
			p.timing.step(slot, p.connectedAt, r.target)
		}
		payload := opusSilence
		if p.timing.ready {
			if retained := r.frames.forPeer(slot-int64(p.timing.lag), p.id, r.probe); retained != nil {
				payload = retained
			}
		}
		advance := int64(1)
		if p.lastSlot != 0 {
			advance = slot - p.lastSlot
		}
		p.number += uint16(advance)
		p.lastSlot = slot
		queued = append(queued, delivery{p.track, p.number, payload})
	}
	r.mu.Unlock()
	// Keep the RTP clock steady. Compensation changes which captured frame we read,
	// not when RTP is emitted; receiver jitter control therefore cannot undo the offset.
	stamp := wireTimestamp(slot)
	for _, d := range queued {
		_ = d.track.WriteRTP(&rtp.Packet{Header: rtp.Header{Version: 2, SequenceNumber: d.number, Timestamp: stamp}, Payload: d.payload})
	}
	return queued
}

func (r *relay) run() {
	last := int64(-1)
	queued := make([]delivery, 0, maxPeers)
	timer := time.NewTimer(0)
	defer timer.Stop()
	for {
		select {
		case <-r.done:
			return
		case <-timer.C:
			now := float64(C.hostMilliseconds())
			slot := int64(now / frameMS)
			if slot > last {
				// The timer can wake late under macOS scheduling. Emit every missed
				// 5 ms slot so RTP sequence numbers and receiver timelines stay continuous.
				start := last + 1
				if last < 0 || slot-start > int64(historyLen) {
					start = slot - int64(historyLen) + 1
				}
				for current := start; current <= slot; current++ {
					queued = r.deliver(current, queued[:0])
					clear(queued)
				}
				last = slot
			}
			wait := float64((slot+1)*frameMS) + 0.5 - float64(C.hostMilliseconds())
			timer.Reset(time.Duration(max(wait, 0.25) * float64(time.Millisecond)))
		}
	}
}

func main() {}
