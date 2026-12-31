// Catflap's own: see ../NOTICE.

package forwarder

import (
	"bytes"
	"context"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/delicatematter/catflap/relay/deny"
	log "github.com/sirupsen/logrus"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

func TestATCPConnectionKeepsItsPlaceUntilTheGuestTookItsData(t *testing.T) {
	live := newSlots(1)
	guest, _ := guestBehindRelay(t, live, newSlots(1), time.Minute, nil)
	// The guest takes little, so most of the answer waits in the relay.
	small := tcpip.TCPReceiveBufferSizeRangeOption{Min: 4096, Default: 4096, Max: 4096}
	if err := guest.SetTransportProtocolOption(tcp.ProtocolNumber, &small); err != nil {
		t.Fatal(err)
	}
	c, err := connect(guest)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	sent := bytes.Repeat([]byte("x"), 200<<10)
	if _, err := c.Write(sent); err != nil {
		t.Fatal(err)
	}
	if err := c.(*gonet.TCPConn).CloseWrite(); err != nil {
		t.Fatal(err)
	}
	for end := time.Now().Add(time.Second); time.Now().Before(end); time.Sleep(10 * time.Millisecond) {
		if len(live) == 0 {
			t.Fatal("the connection lost its place with data still to deliver")
		}
	}
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	got, err := io.ReadAll(c)
	if err != nil || !bytes.Equal(got, sent) {
		t.Fatalf("got %d bytes of %d, error %v", len(got), len(sent), err)
	}
	waitFor(t, "the place to free", 5*time.Second, func() bool { return len(live) == 0 })
}

// lockedBuffer is a log two goroutines may use.
type lockedBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (l *lockedBuffer) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.Write(p)
}

func (l *lockedBuffer) String() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.b.String()
}

func TestADatagramWithNoWayBackLogsNothing(t *testing.T) {
	relay, guest, _ := relayAndGuest(t, newSlots(1), newSlots(1), time.Minute, nil)
	// As in network/: the relay routes only to the VM's own network.
	relay.SetRouteTable([]tcpip.Route{{Destination: tcpip.AddressWithPrefix{
		Address: tcpip.AddrFrom4([4]byte{192, 168, 127, 0}), PrefixLen: 24}.Subnet(), NIC: 1}})
	other := tcpip.AddrFrom4([4]byte{198, 51, 100, 9})
	if err := guest.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: other.WithPrefix()}, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	var out lockedBuffer
	level := log.GetLevel()
	log.SetOutput(&out)
	log.SetLevel(log.WarnLevel) // the relay's own
	defer func() {
		log.SetOutput(os.Stderr)
		log.SetLevel(level)
	}()
	c, err := gonet.DialUDP(guest, &tcpip.FullAddress{NIC: 1, Addr: other}, &internet, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := c.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	waitFor(t, "the datagram to arrive", 5*time.Second, func() bool { return relay.Stats().IP.PacketsDelivered.Value() > 0 })
	time.Sleep(200 * time.Millisecond)
	if s := out.String(); s != "" {
		t.Errorf("logged %d lines, the first: %s", strings.Count(s, "\n"), strings.SplitN(s, "\n", 2)[0])
	}
}

// standInDial replaces the forwarders' dial for one test.
func standInDial(t *testing.T, dial dialFunc) {
	saved := hostDial
	t.Cleanup(func() { hostDial = saved })
	hostDial = dial
}

func TestSelfTestPassesWithTheDenyCheck(t *testing.T) {
	if err := SelfTest(); err != nil {
		t.Fatal(err)
	}
}

func TestSelfTestFailsIfOneProtocolIsNotRefused(t *testing.T) {
	for _, open := range []string{"tcp", "udp"} {
		standInDial(t, func(ctx context.Context, network, address string) (net.Conn, error) {
			if network == open {
				c, _ := net.Pipe()
				return c, nil
			}
			return deny.Dial(ctx, network, address)
		})
		if err := SelfTest(); err == nil || !strings.HasPrefix(err.Error(), open) {
			t.Errorf("with %s open: %v", open, err)
		}
	}
}

func TestBothForwardersUseTheDialTheSelfTestChecks(t *testing.T) {
	dialed := make(chan string, 16)
	standInDial(t, func(_ context.Context, network, _ string) (net.Conn, error) {
		dialed <- network
		return nil, deny.ErrRefused
	})
	relay, guest, _ := relayAndGuest(t, newSlots(1), newSlots(1), time.Minute, nil)
	relay.SetTransportProtocolHandler(tcp.ProtocolNumber, TCP(relay).HandlePacket)
	relay.SetTransportProtocolHandler(udp.ProtocolNumber, UDP(relay).HandlePacket)
	if c, err := connect(guest); err == nil {
		c.Close()
		t.Error("a refused connection opened")
	}
	if _, err := flow(t, guest).Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"tcp", "udp"} {
		select {
		case got := <-dialed:
			if got != want {
				t.Errorf("dialed %s, want %s", got, want)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("the %s forwarder did not use the dial", want)
		}
	}
}
