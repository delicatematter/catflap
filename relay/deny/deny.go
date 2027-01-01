// Package deny keeps a VM off the Mac and every local network: only public
// internet addresses may be dialed.
package deny

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"syscall"
)

// ErrRefused is returned by Dial for a destination that is not the public internet.
var ErrRefused = errors.New("destination refused")

var refused = func() []netip.Prefix {
	var out []netip.Prefix
	for _, s := range []string{
		"0.0.0.0/8",         // "this network"; 0.0.0.0 reaches the Mac's own listeners
		"10.0.0.0/8",        // private
		"100.64.0.0/10",     // CGNAT, used by Tailscale
		"127.0.0.0/8",       // loopback
		"169.254.0.0/16",    // link-local, cloud metadata
		"172.16.0.0/12",     // private
		"192.0.0.0/24",      // IETF protocol assignments
		"192.0.2.0/24",      // documentation
		"192.31.196.0/24",   // AS112
		"192.52.193.0/24",   // AMT
		"192.175.48.0/24",   // AS112 direct delegation
		"192.168.0.0/16",    // private
		"198.18.0.0/15",     // benchmarking
		"198.51.100.0/24",   // documentation
		"203.0.113.0/24",    // documentation
		"224.0.0.0/4",       // multicast, mDNS
		"240.0.0.0/4",       // reserved, broadcast
		"168.63.129.16/32",  // Azure host services
		"192.88.99.0/24",    // 6to4 relay anycast
		"::/128",            // unspecified; like 0.0.0.0 it reaches local listeners
		"::1/128",           // loopback
		"::ffff:0:0/96",     // IPv4-mapped: a way to dial an IPv4 address past an IPv4 check
		"64:ff9b::/96",      // NAT64, which may map to a private IPv4 address
		"64:ff9b:1::/48",    // local-use NAT64, same reason
		"100::/64",          // discard-only
		"100:0:0:1::/64",    // dummy prefix
		"2001::/23",         // IETF protocol assignments, Teredo among them, which embeds an IPv4 address
		"2001:db8::/32",     // documentation
		"2002::/16",         // 6to4, which embeds an IPv4 address
		"2620:4f:8000::/48", // AS112 direct delegation
		"3fff::/20",         // documentation
		"5f00::/16",         // SRv6 segment IDs
		"fc00::/7",          // unique local
		"fe80::/10",         // link-local
		"ff00::/8",          // multicast
	} {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}()

// Refused reports whether a VM may not reach addr. An invalid address is refused.
func Refused(addr netip.Addr) bool {
	if !addr.IsValid() {
		return true
	}
	for _, p := range refused {
		if p.Contains(addr) {
			return true
		}
	}
	return false
}

// The Mac's interfaces, read at every dial since they change. A variable so
// tests can stand in a list.
var macAddrs = func() ([]net.Addr, error) { return net.InterfaceAddrs() }

// MacAddresses is every address of the Mac's interfaces.
func MacAddresses() ([]netip.Addr, error) {
	addrs, err := macAddrs()
	if err != nil {
		return nil, err
	}
	var out []netip.Addr
	for _, a := range addrs {
		p, err := netip.ParsePrefix(a.String())
		if err != nil {
			return nil, err
		}
		out = append(out, p.Addr())
	}
	return out, nil
}

// onLink reports whether addr is on one of the Mac's own networks: the whole
// prefix of each interface, so the Mac's address and every device beside it,
// public or not. If the list cannot be read, every address is on-link.
func onLink(addr netip.Addr) bool {
	addrs, err := macAddrs()
	if err != nil {
		return true
	}
	for _, a := range addrs {
		n, ok := a.(*net.IPNet)
		if !ok {
			return true
		}
		ip, ok := netip.AddrFromSlice(n.IP)
		ones, bits := n.Mask.Size()
		if !ok || bits == 0 {
			return true
		}
		if ip.Is4In6() && bits == 128 {
			ones -= 96
		}
		if p, err := ip.Unmap().Prefix(ones); err != nil || p.Contains(addr) {
			return true
		}
	}
	return false
}

var errNoRoute = errors.New("no route")

// MaxRouteSockets is the most dials that check routes at once, so the relay's
// open files stay countable. A dial holds one routing socket at a time, each
// for a second at most. A dial past the count waits, until its context ends.
const MaxRouteSockets = 64

// routePermits is a variable so tests can stand in a smaller count.
var routePermits = make(chan struct{}, MaxRouteSockets)

// hop is where a route leads: the interface it leaves through, and its gateway
// there, invalid if it has none.
type hop struct {
	ifIndex int
	gateway netip.Addr
}

// The kernel's routing table: where its route for dst leads. A /32 asks for the
// route the kernel would use for that address, a shorter prefix for exactly
// that route. A variable so tests can stand in a table.
var route = kernelRoute

var (
	defaultRoute = netip.MustParsePrefix("0.0.0.0/0")
	lowerHalf    = netip.MustParsePrefix("0.0.0.0/1")
	upperHalf    = netip.MustParsePrefix("128.0.0.0/1")
)

// wayOut is where the Mac's default route leads. A tunnel that takes the
// whole internet with two half routes, as many VPNs do, is the way out instead.
func wayOut() (hop, error) {
	lo, errLo := route(lowerHalf)
	hi, errHi := route(upperHalf)
	if errLo == nil && errHi == nil && lo == hi {
		return lo, nil
	}
	return route(defaultRoute)
}

// leaves returns the interface a dial to addr must leave through, or false if
// it is refused. The guest network has no IPv6, so every IPv6 address is
// refused; the IPv6 ranges above wait for the day it does.
func leaves(addr netip.Addr) (int, bool) {
	addr = addr.Unmap()
	if !addr.Is4() || Refused(addr) || onLink(addr) {
		return 0, false
	}
	out, err := wayOut()
	if err != nil {
		return 0, false
	}
	// A route through any other interface, like a VPN or a bridge, or through
	// another gateway reaches what only that network reaches.
	if via, err := route(netip.PrefixFrom(addr, 32)); err != nil || via != out {
		return 0, false
	}
	return out.ifIndex, true
}

var dialer = net.Dialer{ControlContext: control}

// Dial connects like net.Dialer.DialContext. The check runs on the address the
// socket is about to connect to, after any name lookup, so a name or an alias
// that leads to a refused address is refused too.
func Dial(ctx context.Context, network, address string) (net.Conn, error) {
	return dialer.DialContext(ctx, network, address)
}

// Allowed is the whole check: a public IPv4 address, not on any of the Mac's
// networks, that the Mac routes out its one way out.
func Allowed(addr netip.Addr) bool {
	_, ok := leaves(addr)
	return ok
}

func control(ctx context.Context, _, address string, c syscall.RawConn) error {
	ap, err := netip.ParseAddrPort(address)
	if err != nil {
		return ErrRefused
	}
	select {
	case routePermits <- struct{}{}:
	case <-ctx.Done():
		return fmt.Errorf("%w: %w", ErrRefused, ctx.Err())
	}
	out, ok := leaves(ap.Addr())
	<-routePermits
	if !ok {
		return ErrRefused
	}
	// The route can change between the lookup and the connect; the binding holds.
	if err := bindTo(c, out); err != nil {
		return fmt.Errorf("%w: %v", ErrRefused, err)
	}
	return nil
}
