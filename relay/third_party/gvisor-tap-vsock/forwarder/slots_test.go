// Catflap's own: see ../NOTICE.

package forwarder

import (
	"context"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/delicatematter/catflap/relay/deny"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/pipe"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

// The internet the forwarders reach in these tests: one echo server per
// protocol on loopback, whatever address the guest asked for.
var internet = tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4([4]byte{203, 0, 113, 1}), Port: 7}

func echoTCP(t *testing.T) string {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				_, _ = io.Copy(c, c)
				c.Close()
			}()
		}
	}()
	return ln.Addr().String()
}

func echoUDP(t *testing.T) string {
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { pc.Close() })
	go func() {
		buf := make([]byte, 1500)
		for {
			n, from, err := pc.ReadFrom(buf)
			if err != nil {
				return
			}
			_, _ = pc.WriteTo(buf[:n], from)
		}
	}()
	return pc.LocalAddr().String()
}

// udpSocket ignores read deadlines, so its reply loop ends only when the relay
// closes it.
type udpSocket struct {
	net.Conn
	closed atomic.Bool
}

func (u *udpSocket) SetReadDeadline(time.Time) error { return nil }

func (u *udpSocket) Close() error {
	u.closed.Store(true)
	return u.Conn.Close()
}

// guestBehindRelay returns a guest stack whose only link leads to a relay
// stack running the forwarders with the given slots and UDP idle time, and a
// count of the relay's open UDP sockets. A non-nil gate runs before each dial,
// and an error from it fails the dial.
func guestBehindRelay(t *testing.T, tcpLive, udpLive slots, idle time.Duration, gate func(network string) error) (*stack.Stack, func() int) {
	_, guest, openUDP := relayAndGuest(t, tcpLive, udpLive, idle, gate)
	return guest, openUDP
}

// relayAndGuest is guestBehindRelay that also returns the relay's stack.
func relayAndGuest(t *testing.T, tcpLive, udpLive slots, idle time.Duration, gate func(network string) error) (*stack.Stack, *stack.Stack, func() int) {
	to := map[string]string{"tcp": echoTCP(t), "udp": echoUDP(t)}
	var mu sync.Mutex
	var sockets []*udpSocket
	dial := func(ctx context.Context, network, _ string) (net.Conn, error) {
		if gate != nil {
			if err := gate(network); err != nil {
				return nil, err
			}
		}
		var d net.Dialer
		c, err := d.DialContext(ctx, network, to[network])
		if err != nil || network != "udp" {
			return c, err
		}
		u := &udpSocket{Conn: c}
		mu.Lock()
		sockets = append(sockets, u)
		mu.Unlock()
		return u, nil
	}
	openUDP := func() (n int) {
		mu.Lock()
		defer mu.Unlock()
		for _, u := range sockets {
			if !u.closed.Load() {
				n++
			}
		}
		return n
	}
	opts := stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	}
	relay, guest := stack.New(opts), stack.New(opts)
	relayLink, guestLink := pipe.New("", "", 1500)
	for _, side := range []struct {
		s    *stack.Stack
		link stack.LinkEndpoint
		addr [4]byte
	}{{relay, relayLink, [4]byte{192, 168, 127, 1}}, {guest, guestLink, [4]byte{192, 168, 127, 2}}} {
		if err := side.s.CreateNIC(1, side.link); err != nil {
			t.Fatal(err)
		}
		if err := side.s.AddProtocolAddress(1, tcpip.ProtocolAddress{
			Protocol:          ipv4.ProtocolNumber,
			AddressWithPrefix: tcpip.AddrFrom4(side.addr).WithPrefix(),
		}, stack.AddressProperties{}); err != nil {
			t.Fatal(err)
		}
		side.s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	}
	if err := SetBuffers(relay); err != nil {
		t.Fatal(err)
	}
	relay.SetSpoofing(1, true)
	relay.SetPromiscuousMode(1, true)
	relay.SetTransportProtocolHandler(tcp.ProtocolNumber, tcpForwarder(relay, tcpLive, dial).HandlePacket)
	relay.SetTransportProtocolHandler(udp.ProtocolNumber, udpForwarder(relay, udpLive, idle, dial).HandlePacket)
	t.Cleanup(func() {
		guest.Close()
		relay.Close()
		guest.Wait()
		relay.Wait()
	})
	return relay, guest, openUDP
}

func connect(guest *stack.Stack) (net.Conn, error) {
	return connectWithin(guest, 5*time.Second)
}

func connectWithin(guest *stack.Stack, d time.Duration) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	return gonet.DialContextTCP(ctx, guest, internet, ipv4.ProtocolNumber)
}

func flow(t *testing.T, guest *stack.Stack) net.Conn {
	t.Helper()
	c, err := gonet.DialUDP(guest, nil, &internet, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// echoes reports whether a message sent on c comes back within wait.
func echoes(c net.Conn, wait time.Duration) bool {
	if _, err := c.Write([]byte("ping")); err != nil {
		return false
	}
	_ = c.SetReadDeadline(time.Now().Add(wait))
	buf := make([]byte, 4)
	_, err := io.ReadFull(c, buf)
	return err == nil && string(buf) == "ping"
}

func waitFor(t *testing.T, what string, within time.Duration, done func() bool) {
	t.Helper()
	for end := time.Now().Add(within); !done(); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("waited %v for %s", within, what)
		}
	}
}

func TestATCPConnectionPastTheCapIsResetAndOpenOnesGoOn(t *testing.T) {
	live := newSlots(2)
	guest, _ := guestBehindRelay(t, live, newSlots(1), time.Minute, nil)
	var open []net.Conn
	for range 2 {
		c, err := connect(guest)
		if err != nil {
			t.Fatalf("a connection under the cap: %v", err)
		}
		t.Cleanup(func() { c.Close() })
		if !echoes(c, 5*time.Second) {
			t.Fatal("a connection under the cap carried nothing")
		}
		open = append(open, c)
	}

	if c, err := connect(guest); err == nil {
		c.Close()
		t.Fatal("a third connection was let in past a cap of 2")
	}
	for _, c := range open {
		if !echoes(c, 5*time.Second) {
			t.Fatal("an open connection stopped after one was refused")
		}
	}
	if len(live) != 2 {
		t.Fatalf("%d slots in use, want 2", len(live))
	}
}

func TestAClosedTCPConnectionFreesItsPlace(t *testing.T) {
	live := newSlots(1)
	guest, _ := guestBehindRelay(t, live, newSlots(1), time.Minute, nil)
	first, err := connect(guest)
	if err != nil || !echoes(first, 5*time.Second) {
		t.Fatalf("the first connection: %v", err)
	}
	if c, err := connect(guest); err == nil {
		c.Close()
		t.Fatal("a second connection was let in past a cap of 1")
	}

	first.Close()
	waitFor(t, "the closed connection's slot", 5*time.Second, func() bool { return len(live) == 0 })
	second, err := connect(guest)
	if err != nil {
		t.Fatalf("a connection after the first closed: %v", err)
	}
	defer second.Close()
	if !echoes(second, 5*time.Second) {
		t.Fatal("the connection after the first closed carried nothing")
	}
}

func TestAUDPFlowPastTheCapIsDroppedAndOpenOnesGoOn(t *testing.T) {
	live := newSlots(2)
	guest, _ := guestBehindRelay(t, newSlots(1), live, time.Minute, nil)
	open := []net.Conn{flow(t, guest), flow(t, guest)}
	for _, c := range open {
		if !echoes(c, 5*time.Second) {
			t.Fatal("a flow under the cap carried nothing")
		}
	}

	// Only a wait can show that nothing comes back.
	if echoes(flow(t, guest), 300*time.Millisecond) {
		t.Fatal("a third flow was carried past a cap of 2")
	}
	for _, c := range open {
		if !echoes(c, 5*time.Second) {
			t.Fatal("an open flow stopped after one was dropped")
		}
	}
	if len(live) != 2 {
		t.Fatalf("%d slots in use, want 2", len(live))
	}
}

func TestAnIdleUDPFlowFreesItsPlace(t *testing.T) {
	live := newSlots(1)
	guest, openUDP := guestBehindRelay(t, newSlots(1), live, 2*time.Second, nil)
	if !echoes(flow(t, guest), 5*time.Second) {
		t.Fatal("the first flow carried nothing")
	}

	waitFor(t, "the idle flow's slot", 10*time.Second, func() bool { return len(live) == 0 })
	if n := openUDP(); n != 0 {
		t.Fatalf("the slot freed with %d host sockets still open", n)
	}
	if !echoes(flow(t, guest), 5*time.Second) {
		t.Fatal("a flow after the first went idle carried nothing")
	}
}

func lookupFlow(t *testing.T, guest *stack.Stack) net.Conn {
	t.Helper()
	to := internet
	to.Port = 53
	c, err := gonet.DialUDP(guest, nil, &to, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// A build looks up far more names than there are places for flows that stay idle.
func TestAnAnsweredLookupFreesItsPlaceWhileAnotherFlowStays(t *testing.T) {
	live := newSlots(2)
	guest, openUDP := guestBehindRelay(t, newSlots(1), live, time.Minute, nil)
	other := flow(t, guest)
	if !echoes(other, 5*time.Second) {
		t.Fatal("the other flow carried nothing")
	}
	for range 3 {
		lookup := lookupFlow(t, guest)
		// Two questions on one flow, as glibc asks for both address families.
		for range 2 {
			if !echoes(lookup, 5*time.Second) {
				t.Fatal("a lookup got no answer")
			}
		}
		waitFor(t, "the answered lookup's place", dnsIdle/2, func() bool { return len(live) == 1 })
		if n := openUDP(); n != 1 {
			t.Fatalf("%d host sockets open, want the other flow's", n)
		}
		// A resolver that keeps its socket asks again later.
		if !echoes(lookup, 5*time.Second) {
			t.Fatal("a question after the flow ended got no answer")
		}
		waitFor(t, "the lookup's place again", dnsIdle/2, func() bool { return len(live) == 1 })
	}
	if !echoes(other, 5*time.Second) || len(live) != 1 {
		t.Fatal("the other flow ended with the lookups")
	}
}

func TestAFailedTCPDialGivesItsPlaceBack(t *testing.T) {
	live := newSlots(1)
	guest, _ := guestBehindRelay(t, live, newSlots(1), time.Minute, func(string) error {
		return deny.ErrRefused
	})
	if c, err := connect(guest); err == nil {
		c.Close()
		t.Fatal("a connection was let in past a failed dial")
	}
	waitFor(t, "the failed connection's slot", 5*time.Second, func() bool { return len(live) == 0 })
}

func TestATCPConnectionTheGuestGaveUpOnGivesItsPlaceBack(t *testing.T) {
	live := newSlots(1)
	dialing, release := make(chan struct{}), make(chan struct{})
	var once sync.Once
	letDial := func() { once.Do(func() { close(release) }) }
	guest, _ := guestBehindRelay(t, live, newSlots(1), time.Minute, func(string) error {
		close(dialing)
		<-release
		return nil
	})
	// Registered after the relay's, so it runs before the relay stops.
	t.Cleanup(letDial)
	// The guest gives up while the relay dials, so the handshake the relay
	// then answers with fails and no endpoint is made.
	done := make(chan error, 1)
	go func() {
		c, err := connectWithin(guest, 300*time.Millisecond)
		if err == nil {
			c.Close()
		}
		done <- err
	}()
	<-dialing
	if err := <-done; err == nil {
		t.Fatal("the guest connected while the relay was still dialing")
	}
	letDial()
	waitFor(t, "the abandoned connection's slot", 5*time.Second, func() bool { return len(live) == 0 })
}

func TestARefusedUDPFlowGivesItsPlaceBackAtOnce(t *testing.T) {
	live := newSlots(1)
	var refuse atomic.Bool
	var refused atomic.Int32
	refuse.Store(true)
	guest, _ := guestBehindRelay(t, newSlots(1), live, time.Minute, func(string) error {
		if refuse.Load() {
			refused.Add(1)
			return deny.ErrRefused
		}
		return nil
	})
	c := flow(t, guest)
	for n := int32(1); n <= 2; n++ {
		if _, err := c.Write([]byte("ping")); err != nil {
			t.Fatal(err)
		}
		// Well inside the minute of idle time.
		waitFor(t, "the refused flow's slot", 5*time.Second, func() bool {
			return refused.Load() >= n && len(live) == 0
		})
	}

	refuse.Store(false)
	if !echoes(flow(t, guest), 5*time.Second) {
		t.Fatal("a flow after the refused one carried nothing")
	}
}
