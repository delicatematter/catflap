package names

import (
	"encoding/binary"
	"io"
	"net"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// resolver stands in for the Mac's and keeps what it was asked.
func resolver(t *testing.T, found []record, code dnsmessage.RCode) *[]string {
	t.Helper()
	saved := lookup
	t.Cleanup(func() { lookup = saved })
	asked := &[]string{}
	lookup = func(name string, _ dnsmessage.Type) ([]record, dnsmessage.RCode) {
		*asked = append(*asked, name)
		return found, code
	}
	return asked
}

// question is a message as a guest sends it; room is what it says it takes over UDP, 0 for nothing.
func question(t *testing.T, name string, kind dnsmessage.Type, room int) []byte {
	t.Helper()
	m := dnsmessage.Message{
		Header:    dnsmessage.Header{ID: 77, RecursionDesired: true},
		Questions: []dnsmessage.Question{{Name: dnsmessage.MustNewName(name), Type: kind, Class: dnsmessage.ClassINET}},
	}
	if room > 0 {
		var h dnsmessage.ResourceHeader
		if err := h.SetEDNS0(room, 0, false); err != nil {
			t.Fatal(err)
		}
		m.Additionals = []dnsmessage.Resource{{Header: h, Body: &dnsmessage.OPTResource{}}}
	}
	out, err := m.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func read(t *testing.T, a []byte) dnsmessage.Message {
	t.Helper()
	var m dnsmessage.Message
	if err := m.Unpack(a); err != nil {
		t.Fatal(err)
	}
	if m.ID != 77 || !m.Response || len(m.Questions) != 1 {
		t.Fatalf("not the reply to the question: %+v", m.Header)
	}
	return m
}

func a(ip ...byte) record {
	return record{name: "build.example.com.", kind: dnsmessage.TypeA, ttl: 60, data: ip}
}

func TestALookupGetsTheMacsAnswerWithTheNamesOnTheWay(t *testing.T) {
	alias := record{name: "www.example.com.", kind: dnsmessage.TypeCNAME, ttl: 300, data: []byte("\x05build\x07example\x03com\x00")}
	resolver(t, []record{alias, a(1, 2, 3, 4)}, dnsmessage.RCodeSuccess)
	m := read(t, answer(question(t, "www.example.com.", dnsmessage.TypeA, 0), false))
	if len(m.Answers) != 2 || m.RCode != dnsmessage.RCodeSuccess {
		t.Fatalf("%+v", m)
	}
	if c, ok := m.Answers[0].Body.(*dnsmessage.CNAMEResource); !ok || c.CNAME.String() != "build.example.com." {
		t.Errorf("the alias is %+v", m.Answers[0])
	}
	if r, ok := m.Answers[1].Body.(*dnsmessage.AResource); !ok || r.A != [4]byte{1, 2, 3, 4} || m.Answers[1].Header.TTL != 60 {
		t.Errorf("the address is %+v", m.Answers[1])
	}
}

func TestALocalAddressIsLeftOutOfTheAnswer(t *testing.T) {
	resolver(t, []record{a(192, 168, 1, 20), a(127, 0, 0, 1), a(1, 2, 3, 4)}, dnsmessage.RCodeSuccess)
	m := read(t, answer(question(t, "build.example.com.", dnsmessage.TypeA, 0), false))
	if len(m.Answers) != 1 || m.Answers[0].Body.(*dnsmessage.AResource).A != [4]byte{1, 2, 3, 4} {
		t.Fatalf("%+v", m.Answers)
	}
}

func TestANameOfTheLocalNetworkIsNeverAsked(t *testing.T) {
	asked := resolver(t, []record{a(1, 2, 3, 4)}, dnsmessage.RCodeSuccess)
	for _, name := range []string{"printer.local.", "PRINTER.Local.", "local."} {
		if m := read(t, answer(question(t, name, dnsmessage.TypeA, 0), false)); m.RCode != dnsmessage.RCodeNameError || len(m.Answers) != 0 {
			t.Errorf("%s: %+v", name, m)
		}
	}
	// An IPv6 address would be of no use to the guest.
	if m := read(t, answer(question(t, "example.com.", dnsmessage.TypeAAAA, 0), false)); m.RCode != dnsmessage.RCodeSuccess || len(m.Answers) != 0 {
		t.Errorf("%+v", m)
	}
	if len(*asked) != 0 {
		t.Errorf("the Mac was asked for %v", *asked)
	}
}

func TestAMissingNameAndAFailureAreTold(t *testing.T) {
	for _, code := range []dnsmessage.RCode{dnsmessage.RCodeNameError, dnsmessage.RCodeServerFailure} {
		resolver(t, nil, code)
		if m := read(t, answer(question(t, "example.com.", dnsmessage.TypeA, 0), false)); m.RCode != code {
			t.Errorf("%v, want %v", m.RCode, code)
		}
	}
}

func TestALongAnswerIsCutOverUDPAndWholeOverTCP(t *testing.T) {
	var many []record
	for i := range 60 {
		many = append(many, a(1, 2, 3, byte(i)))
	}
	resolver(t, many, dnsmessage.RCodeSuccess)
	name := "build.example.com."
	if m := read(t, answer(question(t, name, dnsmessage.TypeA, 0), false)); !m.Truncated || len(m.Answers) != 0 {
		t.Errorf("over UDP: %d answers, cut %v", len(m.Answers), m.Truncated)
	}
	if m := read(t, answer(question(t, name, dnsmessage.TypeA, 1232), false)); m.Truncated || len(m.Answers) != 60 {
		t.Errorf("for a guest that takes more: %d answers, cut %v", len(m.Answers), m.Truncated)
	}

	guest, relay := net.Pipe()
	defer guest.Close()
	go func() {
		ServeTCP(relay)
		relay.Close()
	}()
	_ = guest.SetDeadline(time.Now().Add(5 * time.Second))
	q := question(t, name, dnsmessage.TypeA, 0)
	// Two questions on one connection.
	for range 2 {
		if _, err := guest.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(q))), q...)); err != nil {
			t.Fatal(err)
		}
		var size [2]byte
		if _, err := io.ReadFull(guest, size[:]); err != nil {
			t.Fatal(err)
		}
		whole := make([]byte, binary.BigEndian.Uint16(size[:]))
		if _, err := io.ReadFull(guest, whole); err != nil {
			t.Fatal(err)
		}
		if m := read(t, whole); m.Truncated || len(m.Answers) != 60 {
			t.Errorf("over TCP: %d answers, cut %v", len(m.Answers), m.Truncated)
		}
	}
}

func FuzzAnythingAGuestSends(f *testing.F) {
	lookup = func(string, dnsmessage.Type) ([]record, dnsmessage.RCode) { return nil, dnsmessage.RCodeSuccess }
	f.Add([]byte{})
	f.Add([]byte{0, 77, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 'a', 0, 0, 1, 0, 1})
	f.Fuzz(func(t *testing.T, message []byte) {
		if out := answer(message, false); len(out) > largest {
			t.Errorf("%d bytes back", len(out))
		}
	})
}
