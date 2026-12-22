// Catflap's own: see ../NOTICE.

package forwarder

import (
	"bytes"
	"io"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// The memory bound in docs/architecture/limits.md rests on these sizes. The
// TCP connection carries a few MiB first, so a buffer that grows would show.
func TestTheRelaysFlowsKeepTheirBuffersSmall(t *testing.T) {
	relay, guest, _ := relayAndGuest(t, newSlots(1), newSlots(1), time.Minute, nil)
	c, err := connect(guest)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	data := bytes.Repeat([]byte("catflap!"), 512<<10)
	go func() { _, _ = c.Write(data) }()
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	got := make([]byte, len(data))
	if _, err := io.ReadFull(c, got); err != nil {
		t.Fatal(err)
	}
	if !echoes(flow(t, guest), 5*time.Second) {
		t.Fatal("the UDP flow carried nothing")
	}

	sizes := map[tcpip.TransportProtocolNumber]bool{}
	for _, e := range relay.RegisteredEndpoints() {
		ep, ok := e.(tcpip.Endpoint)
		if !ok {
			continue
		}
		info, ok := ep.Info().(*stack.TransportEndpointInfo)
		if !ok || info.ID.LocalAddress != internet.Addr {
			continue
		}
		o := ep.SocketOptions()
		switch info.TransProto {
		case header.TCPProtocolNumber:
			if r, s := o.GetReceiveBufferSize(), o.GetSendBufferSize(); r != tcpBuffer || s != tcpBuffer {
				t.Errorf("a TCP connection buffers %d in and %d out, want %d each", r, s, tcpBuffer)
			}
		case header.UDPProtocolNumber:
			if r := o.GetReceiveBufferSize(); r != udpBuffer {
				t.Errorf("a UDP flow buffers %d, want %d", r, udpBuffer)
			}
		}
		sizes[info.TransProto] = true
	}
	if !sizes[header.TCPProtocolNumber] || !sizes[header.UDPProtocolNumber] {
		t.Fatalf("found the relay's endpoints for %v, want TCP and UDP", sizes)
	}
}
