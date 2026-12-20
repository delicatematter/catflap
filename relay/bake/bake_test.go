package bake

import (
	"bytes"
	"net"
	"testing"
)

// request builds a client's DHCP message of the given type, as macOS sends it.
func request(kind byte) []byte {
	m := make([]byte, 240)
	m[0], m[1], m[2] = 1, 1, 6
	copy(m[4:8], []byte{0xde, 0xad, 0xbe, 0xef})
	copy(m[28:34], []byte{0x5a, 1, 2, 3, 4, 5})
	copy(m[236:240], cookie)
	return append(m, 0, 53, 1, kind, 55, 2, 1, 3, 255)
}

// option returns the value of option code in a reply, or nil.
func option(r []byte, code byte) []byte {
	for o := r[240:]; len(o) > 1 && o[0] != 255; o = o[2+int(o[1]):] {
		if o[0] == code {
			return o[2 : 2+int(o[1])]
		}
	}
	return nil
}

func TestADiscoverGetsAnOfferAndARequestAnAckOfTheFixedAddress(t *testing.T) {
	for kind, want := range map[byte]byte{1: 2, 3: 5} {
		r := reply(request(kind))
		if r == nil {
			t.Fatalf("type %d got no reply", kind)
		}
		if r[0] != 2 || !bytes.Equal(r[4:8], []byte{0xde, 0xad, 0xbe, 0xef}) || !bytes.Equal(r[28:34], []byte{0x5a, 1, 2, 3, 4, 5}) {
			t.Fatalf("type %d: reply is not addressed to the client", kind)
		}
		if got := net.IP(r[16:20]).String(); got != "192.168.127.2" {
			t.Fatalf("type %d offers %s", kind, got)
		}
		if got := option(r, 53); !bytes.Equal(got, []byte{want}) {
			t.Fatalf("type %d answered as %v, want %d", kind, got, want)
		}
		if got := net.IP(option(r, 3)).String(); got != "192.168.127.1" {
			t.Fatalf("router %s", got)
		}
		if got := option(r, 6); !bytes.Equal(got, []byte{1, 1, 1, 1, 9, 9, 9, 9}) {
			t.Fatalf("resolvers %v", got)
		}
		if got := option(r, 1); !bytes.Equal(got, []byte{255, 255, 255, 0}) {
			t.Fatalf("mask %v", got)
		}
	}
}

func TestAnythingButADiscoverOrRequestGetsNoReply(t *testing.T) {
	release := request(7)
	inform := request(8)
	short := request(1)[:100]
	reply2 := request(1)
	reply2[0] = 2
	noCookie := request(1)
	noCookie[236] = 0
	truncated := append(request(1)[:240], 53, 9)
	for name, m := range map[string][]byte{
		"release": release, "inform": inform, "short": short, "a server's reply": reply2, "no cookie": noCookie, "truncated option": truncated,
	} {
		if reply(m) != nil {
			t.Errorf("%s got a reply", name)
		}
	}
}
