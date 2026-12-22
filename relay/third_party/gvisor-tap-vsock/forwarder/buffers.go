// Catflap's own: see ../NOTICE.

package forwarder

import (
	"errors"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

const (
	// tcpBuffer is each TCP connection's send and receive buffer, and it does
	// not grow. gvisor's start at 1 MiB and grow to 4 MiB each way.
	tcpBuffer = 256 << 10
	// udpBuffer is the datagrams a UDP flow queues for the host. gvisor's
	// default is 212 KiB.
	udpBuffer = 64 << 10
)

// SetBuffers bounds what each flow can buffer on s, so the flow caps bound
// the relay's memory too.
func SetBuffers(s *stack.Stack) error {
	if err := s.SetTransportProtocolOption(tcp.ProtocolNumber, &tcpip.TCPSendBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tcpBuffer}); err != nil {
		return errors.New(err.String())
	}
	if err := s.SetTransportProtocolOption(tcp.ProtocolNumber, &tcpip.TCPReceiveBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tcpBuffer}); err != nil {
		return errors.New(err.String())
	}
	if err := s.SetOption(tcpip.ReceiveBufferSizeOption{Min: stack.MinBufferSize, Default: udpBuffer, Max: udpBuffer}); err != nil {
		return errors.New(err.String())
	}
	return nil
}
