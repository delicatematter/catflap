// Package deny keeps a VM off the Mac and every local network: only public
// internet addresses may be dialed.
package deny

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"syscall"
)

// ErrRefused is returned by Dial for a destination that is not the public internet.
var ErrRefused = errors.New("destination refused")

var refused = func() []netip.Prefix {
	var out []netip.Prefix
	for _, s := range []string{
		"0.0.0.0/8",        // "this network"; 0.0.0.0 reaches the Mac's own listeners
		"10.0.0.0/8",       // private
		"100.64.0.0/10",    // CGNAT, used by Tailscale
		"127.0.0.0/8",      // loopback
		"169.254.0.0/16",   // link-local, cloud metadata
		"172.16.0.0/12",    // private
		"192.0.0.0/24",     // IETF protocol assignments
		"192.0.2.0/24",     // documentation
		"192.168.0.0/16",   // private
		"198.18.0.0/15",    // benchmarking
		"198.51.100.0/24",  // documentation
		"203.0.113.0/24",   // documentation
		"224.0.0.0/4",      // multicast, mDNS
		"240.0.0.0/4",      // reserved, broadcast
		"168.63.129.16/32", // Azure host services
		"192.88.99.0/24",   // 6to4 relay anycast
		"::/128",           // unspecified; like 0.0.0.0 it reaches local listeners
		"::1/128",          // loopback
		"::ffff:0:0/96",    // IPv4-mapped: a way to dial an IPv4 address past an IPv4 check
		"64:ff9b::/96",     // NAT64, which may map to a private IPv4 address
		"64:ff9b:1::/48",   // local-use NAT64, same reason
		"2001::/32",        // Teredo, which embeds an IPv4 address
		"2002::/16",        // 6to4, which embeds an IPv4 address
		"fc00::/7",         // unique local
		"fe80::/10",        // link-local
		"ff00::/8",         // multicast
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

// The Mac's own addresses, read at every dial since they change. A variable
// so tests can stand in an interface list.
var macAddrs = func() ([]net.Addr, error) { return net.InterfaceAddrs() }

// mac reports whether addr is assigned to one of the Mac's interfaces, which
// covers a public IPv4 or a global IPv6 address the ranges above miss. If the
// list cannot be read, every address counts as the Mac's.
func mac(addr netip.Addr) bool {
	addrs, err := macAddrs()
	if err != nil {
		return true
	}
	for _, a := range addrs {
		if p, err := netip.ParsePrefix(a.String()); err == nil && p.Addr().Unmap() == addr.Unmap() {
			return true
		}
	}
	return false
}

var dialer = net.Dialer{Control: control}

// Dial connects like net.Dialer.DialContext. The check runs on the address the
// socket is about to connect to, after any name lookup, so a name or an alias
// that leads to a refused address is refused too.
func Dial(ctx context.Context, network, address string) (net.Conn, error) {
	return dialer.DialContext(ctx, network, address)
}

// Allowed is the whole check: not in a refused range and not the Mac's own.
func Allowed(addr netip.Addr) bool { return !Refused(addr) && !mac(addr) }

func control(_, address string, _ syscall.RawConn) error {
	ap, err := netip.ParseAddrPort(address)
	if err != nil || !Allowed(ap.Addr()) {
		return ErrRefused
	}
	return nil
}
