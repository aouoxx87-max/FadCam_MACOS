package main

import (
	"bytes"
	"crypto/hmac"
	"encoding/binary"
	"time"
)

const screenFMTP = "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=420028"
const maxAccessUnit = 2 << 20

func (s *session) codecFMTP() string {
	if s.screen {
		return screenFMTP
	}
	return fmtp
}
func (s *session) transportReady() bool {
	return s.localReady && s.otherReady && s.localBound && s.otherBound && s.path()
}

// Accept only Annex B baseline AVC. No opaque encoder descriptors, STAP/FU packets, audio or files.
func screenAU(b []byte) (valid, idr bool) {
	if len(b) < 5 || len(b) > maxAccessUnit {
		return
	}
	sep := []byte{0, 0, 1}
	first, rest, found := bytes.Cut(b, sep)
	if !found || len(bytes.Trim(first, "\x00")) != 0 {
		return
	}
	vcl := false
	config := false
	for count := 0; ; count++ {
		if count > 256 {
			return false, false
		}
		raw, next, more := bytes.Cut(rest, sep)
		n := bytes.TrimRight(raw, "\x00")
		if len(n) < 2 || n[0]&128 != 0 {
			return false, false
		}
		switch n[0] & 31 {
		case 7:
			if len(n) < 5 || n[1] != 66 || n[3] > 40 {
				return false, false
			}
			config = true
		case 8:
			config = true
		case 5:
			idr = true
			vcl = true
		case 1:
			vcl = true
		case 6, 9:
		default:
			return false, false
		}
		if !more {
			break
		}
		rest = next
	}
	return vcl && ((!idr && !config) || (idr && independentAU(b))), idr
}
func (s *session) queueScreen(b []byte, ts uint32, dropped uint16) bool {
	valid, key := screenAU(b)
	if !valid || dropped != 0 || len(s.screenQueue) == cap(s.screenQueue) {
		s.awaitIDR = true
		for len(s.screenQueue) > 0 {
			select {
			case <-s.screenQueue:
			default:
			}
		}
		if !valid || dropped != 0 || !key {
			return false
		}
	}
	if !s.enabled.Load() || s.awaitIDR && !key {
		return false
	}
	if key {
		s.awaitIDR = false
	}
	out := binary.BigEndian.AppendUint32(nil, ts)
	out = append(out, b...)
	select {
	case s.screenQueue <- out:
		s.receivedBytes.Add(uint64(len(b)))
		return true
	default:
		s.awaitIDR = true
		return false
	}
}

// 12 is reachable on the phone only after the nonexported projection service consumes
// its OS grant. Receiver independently checks that proof and returns a direction-bound ACK.
func (s *session) screenCommand(op uint32, b []byte) ([]byte, error) {
	if op == 19 && s.screen {
		s.enabled.Store(false)
		s.broken.Store(true)
		if s.sock != nil {
			s.sock.cut()
		}
		return nil, nil
	}
	if !s.screen || !s.transportReady() {
		return nil, refused
	}
	switch op {
	case 13:
		if s.granted {
			return nil, refused
		}
		p, e := s.proof("PROJECTION-GRANTED", false)
		if e != nil || !hmac.Equal(p, b) {
			return nil, refused
		}
		s.granted = true
		s.arm()
		return s.proof("PROJECTION-ACK", true)
	case 16:
		if !s.enabled.Load() {
			return nil, refused
		}
		select {
		case au := <-s.screenQueue:
			return au, nil
		default:
			return nil, nil
		}
	case 17:
		return []byte{1}, nil
	case 18:
		if !s.enabled.Load() {
			return nil, refused
		}
		var rtt uint64
		if v, ok := s.dtls.ICETransport().GetSelectedCandidatePairStats(); ok {
			rtt = uint64(v.CurrentRoundTripTime * float64(time.Second/time.Millisecond))
		}
		var out []byte
		for _, v := range []uint64{s.sentBytes.Load(), s.receivedBytes.Load(), s.pli.Load(), uint64(s.loss.Load()), rtt} {
			out = binary.BigEndian.AppendUint64(out, v)
		}
		return out, nil
	}
	return nil, refused
}
