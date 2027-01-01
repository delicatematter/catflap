// Package names answers a guest's name lookups with the Mac's own resolver,
// as any app on the Mac gets them, so a VPN's and a company's names resolve.
package names

import (
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"strings"
	"time"

	"github.com/delicatematter/catflap/relay/deny"
	"golang.org/x/net/dns/dnsmessage"
)

const (
	// idle ends a flow with no question for this long; done, one that was answered.
	idle = 5 * time.Second
	done = 500 * time.Millisecond
	// A longer answer over UDP is cut, and the guest asks again over TCP. A
	// guest that takes more says so, up to what fits in one frame.
	smallest, largest = 512, 1232
)

// record is one answer as the Mac's resolver gives it.
type record struct {
	name string
	kind dnsmessage.Type
	ttl  uint32
	data []byte
}

// lookup asks the Mac's resolver. A variable so tests can stand in a resolver.
var lookup = ask

// ServeUDP answers the questions of one flow in turn.
func ServeUDP(c net.PacketConn) {
	buf := make([]byte, 1500)
	wait := idle
	for {
		_ = c.SetReadDeadline(time.Now().Add(wait))
		n, from, err := c.ReadFrom(buf)
		if err != nil {
			return
		}
		wait = done
		if a := answer(buf[:n], false); a != nil {
			_, _ = c.WriteTo(a, from)
		}
	}
}

// ServeTCP answers the questions of one connection in turn. Each message has
// its length before it.
func ServeTCP(c net.Conn) {
	for {
		_ = c.SetDeadline(time.Now().Add(idle))
		var size [2]byte
		if _, err := io.ReadFull(c, size[:]); err != nil {
			return
		}
		question := make([]byte, binary.BigEndian.Uint16(size[:]))
		if _, err := io.ReadFull(c, question); err != nil {
			return
		}
		a := answer(question, true)
		if a == nil {
			return
		}
		_ = c.SetDeadline(time.Now().Add(idle))
		if _, err := c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(a))), a...)); err != nil {
			return
		}
	}
}

// answer returns the reply to one DNS message, or nil if it is no question.
func answer(message []byte, whole bool) []byte {
	var p dnsmessage.Parser
	h, err := p.Start(message)
	if err != nil || h.Response {
		return nil
	}
	q, err := p.Question()
	if err != nil {
		return nil
	}
	out := dnsmessage.Header{ID: h.ID, Response: true, RecursionDesired: h.RecursionDesired, RecursionAvailable: true}
	var found []record
	switch name := strings.ToLower(q.Name.String()); {
	case h.OpCode != 0 || q.Class != dnsmessage.ClassINET:
		out.RCode = dnsmessage.RCodeNotImplemented
	// macOS would ask the devices on the local network for these.
	case name == "local." || strings.HasSuffix(name, ".local."):
		out.RCode = dnsmessage.RCodeNameError
	// The guest has no IPv6.
	case q.Type == dnsmessage.TypeAAAA:
	default:
		found, out.RCode = lookup(q.Name.String(), q.Type)
	}
	limit := 1 << 16
	if !whole {
		limit = room(&p)
	}
	if a := build(out, q, found); len(a) < limit {
		return a
	}
	out.Truncated = true
	return build(out, q, nil)
}

// room is how long an answer over UDP the guest takes.
func room(p *dnsmessage.Parser) int {
	if p.SkipAllQuestions() != nil || p.SkipAllAnswers() != nil || p.SkipAllAuthorities() != nil {
		return smallest
	}
	for {
		h, err := p.AdditionalHeader()
		if err != nil {
			return smallest
		}
		if h.Type == dnsmessage.TypeOPT {
			return max(smallest, min(largest, int(h.Class)))
		}
		if p.SkipAdditional() != nil {
			return smallest
		}
	}
}

func build(h dnsmessage.Header, q dnsmessage.Question, found []record) []byte {
	b := dnsmessage.NewBuilder(nil, h)
	b.EnableCompression()
	if b.StartQuestions() != nil || b.Question(q) != nil || b.StartAnswers() != nil {
		return nil
	}
	for _, r := range found {
		if a, ok := netip.AddrFromSlice(r.data); r.kind == dnsmessage.TypeA && ok && deny.Refused(a) {
			// The guest could not reach it, and need not know it.
			continue
		}
		name, err := dnsmessage.NewName(r.name)
		if err != nil {
			continue
		}
		_ = b.UnknownResource(
			dnsmessage.ResourceHeader{Name: name, Class: dnsmessage.ClassINET, TTL: r.ttl},
			dnsmessage.UnknownResource{Type: r.kind, Data: r.data})
	}
	out, err := b.Finish()
	if err != nil {
		return nil
	}
	return out
}
