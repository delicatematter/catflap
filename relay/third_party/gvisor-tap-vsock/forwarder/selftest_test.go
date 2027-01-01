// Catflap's own: see ../NOTICE.

package forwarder

import (
	"context"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/delicatematter/catflap/relay/deny"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
)

func TestTheSelfTestFailsIfOneOfTheMacsAddressesIsNotRefused(t *testing.T) {
	if err := SelfTest(); err != nil {
		t.Fatalf("with the real dial: %v", err)
	}
	mac, err := deny.MacAddresses()
	if err != nil || len(mac) == 0 {
		t.Fatalf("%d addresses: %v", len(mac), err)
	}
	saved := hostDial
	t.Cleanup(func() { hostDial = saved })
	for _, a := range mac {
		if a.IsLoopback() {
			continue
		}
		for _, network := range []string{"tcp", "udp"} {
			// A closed port is no refusal by the relay.
			hostDial = func(ctx context.Context, n, address string) (net.Conn, error) {
				if n == network && address == net.JoinHostPort(a.String(), "9") {
					return nil, context.DeadlineExceeded
				}
				return saved(ctx, n, address)
			}
			if err := SelfTest(); err == nil || !strings.Contains(err.Error(), "not refused") {
				t.Fatalf("an address let through over %s passed: %v", network, err)
			}
		}
	}
}

// The relay answers for names itself: nothing is dialed, and a lookup's place is free soon after.
func TestALookupAtTheGatewayDialsNothing(t *testing.T) {
	live := newSlots(1)
	guest, openUDP := guestBehindRelay(t, newSlots(1), live, time.Minute, func(network string) error {
		t.Errorf("a %s dial", network)
		return nil
	})
	at := tcpip.FullAddress{NIC: 1, Addr: gateway, Port: 53}
	c, err := gonet.DialUDP(guest, nil, &at, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	// printer.local, which the relay refuses by itself.
	question := []byte("\x00\x4d\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07printer\x05local\x00\x00\x01\x00\x01")
	if _, err := c.Write(question); err != nil {
		t.Fatal(err)
	}
	_ = c.SetReadDeadline(time.Now().Add(5 * time.Second))
	reply := make([]byte, 512)
	n, err := c.Read(reply)
	if err != nil || n < 4 || reply[1] != 0x4d || reply[3]&0xf != 3 {
		t.Fatalf("reply % x: %v", reply[:n], err)
	}
	waitFor(t, "the lookup's place", 3*time.Second, func() bool { return len(live) == 0 })
	if openUDP() != 0 {
		t.Error("a host socket is open")
	}
}
