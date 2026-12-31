// Changed for Catflap from pkg/virtualnetwork: see ../NOTICE.

// Package network is upstream's virtualnetwork cut down to a gateway and the
// forwarders: no DNS or DHCP server, no NAT table, no port forwards, no HTTP API.
package network

import (
	"context"
	"errors"
	"net"

	"github.com/containers/gvisor-tap-vsock/pkg/tap"
	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"github.com/delicatematter/catflap/relay/third_party/gvisor-tap-vsock/forwarder"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

const (
	mtu        = 1500
	subnet     = "192.168.127.0/24"
	gatewayIP  = "192.168.127.1"
	gatewayMAC = "5a:94:ef:e4:0c:dd"
)

// Serve runs the network for one VM over conn, a connected datagram socket
// carrying one Ethernet frame per message, until conn fails or ctx ends.
// Each of with gets the stack once it is ready.
func Serve(ctx context.Context, conn net.Conn, with ...func(*stack.Stack)) error {
	link, err := tap.NewLinkEndpoint(false, mtu, gatewayMAC, gatewayIP, nil)
	if err != nil {
		return err
	}
	sw := tap.NewSwitch(false)
	link.Connect(sw)
	sw.Connect(link)

	s := stack.New(stack.Options{
		// IPv4 only: the VM gets no IPv6 route. No ICMP: the App Sandbox
		// refuses the unprivileged ICMP socket a forwarder would need.
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	if err := s.CreateNIC(1, link); err != nil {
		return errors.New(err.String())
	}
	if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{
		Protocol:          ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddrFrom4Slice(net.ParseIP(gatewayIP).To4()).WithPrefix(),
	}, stack.AddressProperties{}); err != nil {
		return errors.New(err.String())
	}
	// Accept packets for any destination; that is what hands them to the forwarders.
	s.SetSpoofing(1, true)
	s.SetPromiscuousMode(1, true)

	_, parsed, err := net.ParseCIDR(subnet)
	if err != nil {
		return err
	}
	sn, err := tcpip.NewSubnet(tcpip.AddrFromSlice(parsed.IP), tcpip.MaskFromBytes(parsed.Mask))
	if err != nil {
		return err
	}
	s.SetRouteTable([]tcpip.Route{{Destination: sn, NIC: 1}})

	if err := forwarder.SetBuffers(s); err != nil {
		return err
	}
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, forwarder.TCP(s).HandlePacket)
	s.SetTransportProtocolHandler(udp.ProtocolNumber, forwarder.UDP(s).HandlePacket)

	for _, f := range with {
		f(s)
	}
	return sw.Accept(ctx, &card{Conn: conn}, types.VfkitProtocol)
}
