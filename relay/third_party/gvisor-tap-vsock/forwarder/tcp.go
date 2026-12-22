// Changed for Catflap: see ../NOTICE.

package forwarder

import (
	"context"
	"fmt"
	"net"
	"time"

	"github.com/delicatematter/catflap/relay/deny"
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
	// MaxTCPFlows is the most TCP connections one relay carries at once,
	// handshakes included. Past it a new connection gets a reset.
	MaxTCPFlows = 1024
)

func TCP(s *stack.Stack) *tcp.Forwarder {
	return tcpForwarder(s, newSlots(MaxTCPFlows), deny.Dial)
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
				log.Errorf("r.CreateEndpoint() = %v", tcpErr)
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
	})
}
