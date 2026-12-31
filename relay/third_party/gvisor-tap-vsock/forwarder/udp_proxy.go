// Changed for Catflap: see ../NOTICE.

package forwarder

// Modified version of https://github.com/moby/moby/blob/master/cmd/docker-proxy/udp_proxy.go and
// https://github.com/moby/vpnkit/blob/master/go/pkg/libproxy/udp_proxy.go

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"sync"
	"syscall"
	"time"

	log "github.com/sirupsen/logrus"
)

const (
	// UDPBufSize is the buffer size for the UDP proxy
	UDPBufSize = 65507
)

// A net.Addr where the IP is split into two fields so you can use it as a key
// in a map:
type connTrackKey struct {
	IPHigh uint64
	IPLow  uint64
	Port   int
}

func newConnTrackKey(addr *net.UDPAddr) *connTrackKey {
	if len(addr.IP) == net.IPv4len {
		return &connTrackKey{
			IPHigh: 0,
			IPLow:  uint64(binary.BigEndian.Uint32(addr.IP)),
			Port:   addr.Port,
		}
	}
	return &connTrackKey{
		IPHigh: binary.BigEndian.Uint64(addr.IP[:8]),
		IPLow:  binary.BigEndian.Uint64(addr.IP[8:]),
		Port:   addr.Port,
	}
}

type connTrackMap map[connTrackKey]net.Conn

// UDPProxy is proxy for which handles UDP datagrams. It implements the Proxy
// interface to handle UDP traffic forwarding between the frontend and backend
// addresses.
type UDPProxy struct {
	listener       udpConn
	dialer         func(from net.Addr) (net.Conn, error)
	connTrackTable connTrackMap
	connTrackLock  sync.Mutex
	idle           time.Duration
}

// NewUDPProxy creates a new UDPProxy. It stops once nothing crossed the
// listener for idle, or for done once each datagram from the VM has had one back.
func NewUDPProxy(listener udpConn, idle, done time.Duration, dialer func(from net.Addr) (net.Conn, error)) (*UDPProxy, error) {
	return &UDPProxy{
		listener:       &autoStoppingListener{underlying: listener, idle: idle, done: done},
		connTrackTable: make(connTrackMap),
		dialer:         dialer,
		idle:           idle,
	}, nil
}

func (proxy *UDPProxy) replyLoop(proxyConn net.Conn, clientAddr net.Addr, clientKey *connTrackKey) {
	defer func() {
		// Closed before it leaves the table, so a new dial never runs beside it.
		proxyConn.Close()
		proxy.connTrackLock.Lock()
		delete(proxy.connTrackTable, *clientKey)
		proxy.connTrackLock.Unlock()
	}()

	readBuf := make([]byte, UDPBufSize)
	for {
		_ = proxyConn.SetReadDeadline(time.Now().Add(proxy.idle))
	again:
		read, err := proxyConn.Read(readBuf)
		if read == 0 && err == nil {
			// treat this condition same as EOF
			return
		}
		if err != nil {
			if err, ok := err.(*net.OpError); ok && err.Err == syscall.ECONNREFUSED {
				// This will happen if the last write failed
				// (e.g: nothing is actually listening on the
				// proxied port on the container), ignore it
				// and continue until the idle time passes:
				goto again
			}
			return
		}
		for i := 0; i != read; {
			written, err := proxy.listener.WriteTo(readBuf[i:read], clientAddr)
			if err != nil {
				return
			}
			i += written
		}
	}
}

// Run starts forwarding the traffic using UDP.
func (proxy *UDPProxy) Run() {
	readBuf := make([]byte, UDPBufSize)
	for {
		read, from, err := proxy.listener.ReadFrom(readBuf)
		if err != nil {
			// NOTE: Apparently ReadFrom doesn't return
			// ECONNREFUSED like Read do (see comment in
			// UDPProxy.replyLoop)
			if !errors.Is(err, net.ErrClosed) {
				log.Debugf("Stopping udp proxy (%s)", err)
			}
			break
		}

		fromKey := newConnTrackKey(from.(*net.UDPAddr))
		proxy.connTrackLock.Lock()
		proxyConn, hit := proxy.connTrackTable[*fromKey]
		if !hit {
			proxyConn, err = proxy.dialer(from)
			if err != nil {
				log.Debugf("Can't proxy a datagram to udp: %s\n", err)
				// With nothing tracked, stop: else every datagram the VM
				// sends to a refused address keeps the flow's place.
				empty := len(proxy.connTrackTable) == 0
				proxy.connTrackLock.Unlock()
				if empty {
					break
				}
				continue
			}
			proxy.connTrackTable[*fromKey] = proxyConn
			go proxy.replyLoop(proxyConn, from, fromKey)
		}
		proxy.connTrackLock.Unlock()
		for i := 0; i != read; {
			_ = proxyConn.SetReadDeadline(time.Now().Add(proxy.idle))
			written, err := proxyConn.Write(readBuf[i:read])
			if err != nil {
				log.Debugf("Can't proxy a datagram to udp: %s\n", err)
				break
			}
			i += written
		}
	}
}

// Close stops forwarding the traffic.
func (proxy *UDPProxy) Close() error {
	proxy.listener.Close()
	proxy.connTrackLock.Lock()
	defer proxy.connTrackLock.Unlock()
	for _, conn := range proxy.connTrackTable {
		conn.Close()
	}
	return nil
}

type udpConn interface {
	ReadFrom(b []byte) (int, net.Addr, error)
	WriteTo(b []byte, addr net.Addr) (int, error)
	SetReadDeadline(t time.Time) error
	io.Closer
}

type autoStoppingListener struct {
	underlying udpConn
	idle, done time.Duration

	mu           sync.Mutex
	asked, given int
}

// extend moves the deadline to idle from now, or to done if nothing is owed.
func (l *autoStoppingListener) extend() {
	d := l.idle
	if l.asked > 0 && l.given >= l.asked {
		d = l.done
	}
	_ = l.underlying.SetReadDeadline(time.Now().Add(d))
}

func (l *autoStoppingListener) ReadFrom(b []byte) (int, net.Addr, error) {
	l.mu.Lock()
	l.extend()
	l.mu.Unlock()
	n, from, err := l.underlying.ReadFrom(b)
	if err == nil {
		l.mu.Lock()
		l.asked++
		l.mu.Unlock()
	}
	return n, from, err
}

func (l *autoStoppingListener) WriteTo(b []byte, addr net.Addr) (int, error) {
	l.mu.Lock()
	l.given++
	l.extend()
	l.mu.Unlock()
	return l.underlying.WriteTo(b, addr)
}

func (l *autoStoppingListener) SetReadDeadline(t time.Time) error {
	return l.underlying.SetReadDeadline(t)
}

func (l *autoStoppingListener) Close() error {
	return l.underlying.Close()
}
