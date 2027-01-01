// Package bake is what a macOS base build's relay adds: a DHCP answer with
// the guest's fixed address, and the app's stream joined to the guest's SSH
// port. A job's relay never has it.
package bake

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"sync"
	"time"

	log "github.com/sirupsen/logrus"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

// The relay's network, as in ../third_party/gvisor-tap-vsock/network.
var (
	gateway = net.IPv4(192, 168, 127, 1).To4()
	guest   = net.IPv4(192, 168, 127, 2).To4()
	cookie  = []byte{99, 130, 83, 99}
)

// Serve answers the guest's DHCP and joins app to the guest's port 22 once
// it accepts. Both end with ctx.
func Serve(ctx context.Context, s *stack.Stack, app net.Conn) {
	go func() {
		if err := serveDHCP(ctx, s); err != nil {
			log.Errorf("dhcp: %v", err)
		}
	}()
	go connect(ctx, s, app)
}

func serveDHCP(ctx context.Context, s *stack.Stack) error {
	var wq waiter.Queue
	ep, terr := s.NewEndpoint(udp.ProtocolNumber, ipv4.ProtocolNumber, &wq)
	if terr != nil {
		return errors.New(terr.String())
	}
	ep.SocketOptions().SetBroadcast(true)
	if terr := ep.Bind(tcpip.FullAddress{NIC: 1, Port: 67}); terr != nil {
		ep.Close()
		return errors.New(terr.String())
	}
	conn := gonet.NewUDPConn(&wq, ep)
	go func() {
		<-ctx.Done()
		conn.Close()
	}()
	buf := make([]byte, 1500)
	for {
		n, _, err := conn.ReadFrom(buf)
		if err != nil {
			return err
		}
		if r := reply(buf[:n]); r != nil {
			_, _ = conn.WriteTo(r, &net.UDPAddr{IP: net.IPv4bcast, Port: 68})
		}
	}
}

// reply answers a discover with an offer and a request with an ack, both
// for the guest's fixed address, and the gateway, which also answers
// its name lookups. Anything else gets nil.
func reply(req []byte) []byte {
	if len(req) < 240 || req[0] != 1 || !bytes.Equal(req[236:240], cookie) {
		return nil
	}
	var kind byte
	for o := req[240:]; len(o) > 0 && o[0] != 255; {
		if o[0] == 0 {
			o = o[1:]
			continue
		}
		if len(o) < 2 || len(o) < 2+int(o[1]) {
			return nil
		}
		if o[0] == 53 && o[1] == 1 {
			kind = o[2]
		}
		o = o[2+int(o[1]):]
	}
	answer := map[byte]byte{1: 2, 3: 5}[kind]
	if answer == 0 {
		return nil
	}
	r := make([]byte, 240, 300)
	r[0], r[1], r[2] = 2, req[1], req[2]
	copy(r[4:8], req[4:8])     // transaction id
	copy(r[10:12], req[10:12]) // flags
	copy(r[16:20], guest)
	copy(r[28:44], req[28:44]) // client hardware address
	copy(r[236:240], cookie)
	r = append(r, 53, 1, answer)
	r = append(append(r, 54, 4), gateway...)
	r = append(r, 51, 4, 0, 1, 0x51, 0x80) // a day
	r = append(r, 1, 4, 255, 255, 255, 0)
	r = append(append(r, 3, 4), gateway...)
	r = append(append(r, 6, 4), gateway...)
	r = append(r, 255)
	for len(r) < 300 {
		r = append(r, 0)
	}
	return r
}

// connect tries the guest's port 22 each second until it accepts, then
// copies both ways until either side ends.
func connect(ctx context.Context, s *stack.Stack, app net.Conn) {
	defer app.Close()
	to := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4Slice(guest), Port: 22}
	for ctx.Err() == nil {
		dctx, cancel := context.WithTimeout(ctx, 2*time.Second)
		c, err := gonet.DialContextTCP(dctx, s, to, ipv4.ProtocolNumber)
		cancel()
		if err != nil {
			time.Sleep(time.Second)
			continue
		}
		join(app, c)
		return
	}
}

func join(a, b net.Conn) {
	var once sync.Once
	end := func() { once.Do(func() { a.Close(); b.Close() }) }
	go func() {
		_, _ = io.Copy(a, b)
		end()
	}()
	_, _ = io.Copy(b, a)
	end()
}
