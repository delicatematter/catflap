// Changed for Catflap: see ../NOTICE.

package forwarder

import (
	"context"
	"net"
	"strconv"
	"time"

	"github.com/delicatematter/catflap/relay/names"
	log "github.com/sirupsen/logrus"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

const (
	// MaxUDPFlows is the most UDP flows one relay carries at once. Past it a
	// new flow's datagrams are dropped.
	MaxUDPFlows = 1024
	// udpIdle ends a flow that carried nothing either way for this long.
	udpIdle = 30 * time.Second
	// A name lookup opens a flow or two of its own, and a build does
	// thousands. A flow to port 53 ends dnsDone after its last question is
	// answered, or dnsIdle after one that is not.
	dnsIdle = 5 * time.Second
	dnsDone = 500 * time.Millisecond
	// udpDialTimeout bounds a UDP dial, which holds its flow's lock.
	udpDialTimeout = 5 * time.Second
)

// gateway is the relay's own address in the guest's network.
var gateway = tcpip.AddrFrom4([4]byte{192, 168, 127, 1})

// forNames reports whether the guest opened this flow to ask the relay for a name.
func forNames(id stack.TransportEndpointID) bool {
	return id.LocalAddress == gateway && id.LocalPort == 53
}

func UDP(s *stack.Stack) *udp.Forwarder {
	return udpForwarder(s, newSlots(MaxUDPFlows), udpIdle, hostDial)
}

func udpForwarder(s *stack.Stack, live slots, idle time.Duration, dial dialFunc) *udp.Forwarder {
	return udp.NewForwarder(s, func(r *udp.ForwarderRequest) bool {
		target := net.JoinHostPort(r.ID().LocalAddress.String(), strconv.Itoa(int(r.ID().LocalPort)))

		var wq waiter.Queue
		ep, tcpErr := r.CreateEndpoint(&wq)
		if tcpErr != nil {
			if _, ok := tcpErr.(*tcpip.ErrConnectionRefused); ok {
				// transient error
				log.Debugf("r.CreateEndpoint() = %v", tcpErr)
			} else {
				log.Debugf("r.CreateEndpoint() = %v", tcpErr)
			}
			return false
		}
		// Taken after the endpoint, which holds nothing on the Mac, so a
		// failed one has no place to give back.
		if !live.take() {
			log.Debugf("udp: %d flows open, dropped one to %s", cap(live), target)
			ep.Close()
			return false
		}

		if forNames(r.ID()) {
			guest := gonet.NewUDPConn(&wq, ep)
			go func() {
				names.ServeUDP(guest)
				guest.Close()
				live.free()
			}()
			return true
		}

		idle, done := idle, idle
		if r.ID().LocalPort == 53 {
			idle, done = dnsIdle, dnsDone
		}
		p, _ := NewUDPProxy(gonet.NewUDPConn(&wq, ep), idle, done, func(_ net.Addr) (net.Conn, error) {
			// It waits only for the deny check: it sends nothing.
			ctx, cancel := context.WithTimeout(context.Background(), udpDialTimeout)
			defer cancel()
			return dial(ctx, "udp", target)
		})
		go func() {
			p.Run()

			// Packets the VM sends on this flow are dropped from here until a
			// new forwarder request. Close shuts the host socket now, not when
			// its reply loop times out, so the slot frees with it.
			p.Close()
			live.free()
		}()
		return true
	})
}
