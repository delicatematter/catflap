// Changed for Catflap: see ../NOTICE.

package forwarder

import (
	"context"
	"fmt"
	"net"
	"time"

	"github.com/delicatematter/catflap/relay/names"
	"github.com/inetaf/tcpproxy"
	log "github.com/sirupsen/logrus"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/waiter"
)

const (
	tcpMaxInFlight    = 128
	tcpConnectTimeout = 30 * time.Second
	// drainPoll is how often a closed connection is checked for its end.
	drainPoll = 50 * time.Millisecond
	// MaxTCPFlows is the most TCP connections one relay carries at once,
	// handshakes included. Past it a new connection gets a reset.
	MaxTCPFlows = 1024
)

// over reports whether a closed endpoint has nothing left to deliver.
func over(ep tcpip.Endpoint) bool {
	switch tcp.EndpointState(ep.State()) {
	case tcp.StateClose, tcp.StateError, tcp.StateTimeWait:
		return true
	}
	return false
}

func TCP(s *stack.Stack) *tcp.Forwarder {
	return tcpForwarder(s, newSlots(MaxTCPFlows), hostDial)
}

func tcpForwarder(s *stack.Stack, live slots, dial dialFunc) *tcp.Forwarder {
	// The forwarder gives each connection this receive buffer, whatever the
	// stack's option says.
	return tcp.NewForwarder(s, tcpBuffer, tcpMaxInFlight, func(r *tcp.ForwarderRequest) {
		if !live.take() {
			log.Debugf("tcp: %d connections open, refused one", cap(live))
			r.Complete(true)
			return
		}
		defer live.free()

		if forNames(r.ID()) {
			var wq waiter.Queue
			ep, tcpErr := r.CreateEndpoint(&wq)
			r.Complete(tcpErr != nil)
			if tcpErr != nil {
				return
			}
			guest := gonet.NewTCPConn(&wq, ep)
			names.ServeTCP(guest)
			guest.Close()
			for !over(ep) {
				time.Sleep(drainPoll)
			}
			return
		}

		ctx, cancel := context.WithTimeout(context.Background(), tcpConnectTimeout)
		defer cancel()
		outbound, err := dial(ctx, "tcp", net.JoinHostPort(r.ID().LocalAddress.String(), fmt.Sprint(r.ID().LocalPort)))
		if err != nil {
			log.Tracef("dial = %v", err)
			r.Complete(true)
			return
		}

		var wq waiter.Queue
		ep, tcpErr := r.CreateEndpoint(&wq)
		r.Complete(false)
		if tcpErr != nil {
			outbound.Close()
			if _, ok := tcpErr.(*tcpip.ErrConnectionRefused); ok {
				// transient error
				log.Debugf("r.CreateEndpoint() = %v", tcpErr)
			} else {
				log.Debugf("r.CreateEndpoint() = %v", tcpErr)
			}
			return
		}

		remote := tcpproxy.DialProxy{
			DialContext: func(_ context.Context, _, _ string) (net.Conn, error) {
				return outbound, nil
			},
		}
		// Returns once both directions are done, with both sides closed.
		remote.HandleConn(gonet.NewTCPConn(&wq, ep))
		// The endpoint still holds what the VM has not taken, so the
		// connection keeps its place until it is gone.
		for !over(ep) {
			time.Sleep(drainPoll)
		}
	})
}
