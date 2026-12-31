package deny

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"log"
	"math/rand/v2"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/foxcpp/go-mockdns"
)

func TestRefusedEdges(t *testing.T) {
	// First and last address of each refused range, and the public neighbors.
	cases := []struct {
		addr    string
		refused bool
	}{
		{"0.0.0.0", true}, {"0.255.255.255", true}, {"1.0.0.0", false},
		{"9.255.255.255", false}, {"10.0.0.0", true}, {"10.255.255.255", true}, {"11.0.0.0", false},
		{"100.63.255.255", false}, {"100.64.0.0", true}, {"100.127.255.255", true}, {"100.128.0.0", false},
		{"126.255.255.255", false}, {"127.0.0.0", true}, {"127.255.255.255", true}, {"128.0.0.0", false},
		{"168.63.129.15", false}, {"168.63.129.16", true}, {"168.63.129.17", false},
		{"192.31.195.255", false}, {"192.31.196.0", true}, {"192.31.196.255", true}, {"192.31.197.0", false},
		{"192.52.192.255", false}, {"192.52.193.0", true}, {"192.52.193.255", true}, {"192.52.194.0", false},
		{"192.175.47.255", false}, {"192.175.48.0", true}, {"192.175.48.255", true}, {"192.175.49.0", false},
		{"192.88.98.255", false}, {"192.88.99.0", true}, {"192.88.99.255", true}, {"192.88.100.0", false},
		{"169.253.255.255", false}, {"169.254.0.0", true}, {"169.254.255.255", true}, {"169.255.0.0", false},
		{"172.15.255.255", false}, {"172.16.0.0", true}, {"172.31.255.255", true}, {"172.32.0.0", false},
		{"191.255.255.255", false}, {"192.0.0.0", true}, {"192.0.0.255", true}, {"192.0.1.0", false},
		{"192.0.1.255", false}, {"192.0.2.0", true}, {"192.0.2.255", true}, {"192.0.3.0", false},
		{"192.167.255.255", false}, {"192.168.0.0", true}, {"192.168.255.255", true}, {"192.169.0.0", false},
		{"198.17.255.255", false}, {"198.18.0.0", true}, {"198.19.255.255", true}, {"198.20.0.0", false},
		{"198.51.99.255", false}, {"198.51.100.0", true}, {"198.51.100.255", true}, {"198.51.101.0", false},
		{"203.0.112.255", false}, {"203.0.113.0", true}, {"203.0.113.255", true}, {"203.0.114.0", false},
		{"223.255.255.255", false}, {"224.0.0.0", true}, {"239.255.255.255", true},
		{"240.0.0.0", true}, {"255.255.255.255", true},

		{"::", true}, {"::1", true}, {"::2", false},
		{"::fffe:ffff:ffff", false}, {"::ffff:0.0.0.0", true}, {"::ffff:8.8.8.8", true}, {"::ffff:255.255.255.255", true}, {"::1:0:0:0", false},
		{"64:ff9a:ffff:ffff:ffff:ffff:ffff:ffff", false}, {"64:ff9b::", true}, {"64:ff9b::ffff:ffff", true}, {"64:ff9b::1:0:0", false},
		{"64:ff9b:0:ffff:ffff:ffff:ffff:ffff", false}, {"64:ff9b:1::", true}, {"64:ff9b:1:ffff:ffff:ffff:ffff:ffff", true}, {"64:ff9b:2::", false},
		{"2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff", false}, {"2001::", true}, {"2001:1ff:ffff:ffff:ffff:ffff:ffff:ffff", true}, {"2001:200::", false},
		{"2001:ffff:ffff:ffff:ffff:ffff:ffff:ffff", false}, {"2002::", true}, {"2002:ffff:ffff:ffff:ffff:ffff:ffff:ffff", true}, {"2003::", false},
		{"fbff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", false}, {"fc00::", true}, {"fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", true},
		{"fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff", false}, {"fe80::", true}, {"febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff", true}, {"fec0::", false},
		{"feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", false}, {"ff00::", true}, {"ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", true},

		{"1.1.1.1", false}, {"140.82.112.3", false}, {"2606:4700:4700::1111", false},
	}
	for _, c := range cases {
		if got := Refused(netip.MustParseAddr(c.addr)); got != c.refused {
			t.Errorf("Refused(%s) = %v, want %v", c.addr, got, c.refused)
		}
	}
	if !Refused(netip.Addr{}) {
		t.Error("the zero address is not refused")
	}
}

// listen returns a loopback listener that fails the test if anything connects.
func listen(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go func() {
		if c, err := ln.Accept(); err == nil {
			c.Close()
			t.Error("a refused dial reached the listener")
		}
	}()
	_, port, _ := net.SplitHostPort(ln.Addr().String())
	return port
}

func TestDialRefusesAddressItConnectsTo(t *testing.T) {
	port := listen(t)
	srv, err := mockdns.NewServerWithLogger(map[string]mockdns.Zone{
		"lan.example.":      {A: []string{"192.168.1.10"}},
		"loop.example.":     {A: []string{"127.0.0.1"}},
		"mapped.example.":   {AAAA: []string{"::ffff:127.0.0.1"}},
		"metadata.example.": {A: []string{"169.254.169.254"}},
		"cgnat.example.":    {A: []string{"100.100.100.100"}},
	}, log.New(io.Discard, "", 0), false)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	srv.PatchNet(net.DefaultResolver)
	defer mockdns.UnpatchNet(net.DefaultResolver)

	for _, target := range []string{
		"127.0.0.1", "::ffff:127.0.0.1", "localhost", "0.0.0.0",
		"loop.example", "mapped.example", "lan.example", "metadata.example", "cgnat.example",
	} {
		for _, network := range []string{"tcp", "udp"} {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			c, err := Dial(ctx, network, net.JoinHostPort(target, port))
			cancel()
			if err == nil {
				c.Close()
				t.Errorf("%s %s: dial succeeded", network, target)
			} else if !errors.Is(err, ErrRefused) {
				t.Errorf("%s %s: %v, want ErrRefused", network, target, err)
			}
		}
	}
}

// standIn replaces the Mac's interfaces with prefixes and its routing table
// with routes, each a prefix and an interface index, for one test. A lookup
// gets the longest route that covers the asked prefix, as the kernel answers.
func standIn(t *testing.T, prefixes []string, routes map[string]int) {
	t.Helper()
	savedAddrs, savedRoute := macAddrs, route
	t.Cleanup(func() { macAddrs, route = savedAddrs, savedRoute })
	var addrs []net.Addr
	for _, s := range prefixes {
		ip, n, err := net.ParseCIDR(s)
		if err != nil {
			t.Fatal(err)
		}
		n.IP = ip
		addrs = append(addrs, n)
	}
	macAddrs = func() ([]net.Addr, error) { return addrs, nil }
	route = func(dst netip.Prefix) (hop, error) {
		best, out := -1, 0
		for s, i := range routes {
			r := netip.MustParsePrefix(s)
			if r.Bits() <= dst.Bits() && r.Bits() > best && r.Contains(dst.Addr()) {
				best, out = r.Bits(), i
			}
		}
		if best < 0 {
			return hop{}, errNoRoute
		}
		return hop{ifIndex: out}, nil
	}
}

// oneWayOut is a Mac whose every route leaves through interface 7, IPv6 too,
// so only the rule against IPv6 refuses an IPv6 address.
var oneWayOut = map[string]int{"0.0.0.0/0": 7, "::/0": 7}

func TestTheMacsOwnNetworksAreRefusedWhateverTheirRange(t *testing.T) {
	standIn(t, []string{"8.8.4.4/24", "2606:4700::6810:1/64", "198.51.100.7/24"}, oneWayOut)
	for addr, want := range map[string]bool{
		"8.8.4.4": false, "::ffff:8.8.4.4": false, "8.8.4.0": false, "8.8.4.5": false, "8.8.4.255": false,
		"8.8.3.255": true, "8.8.5.0": true, "1.1.1.1": true, "::ffff:1.1.1.1": true,
	} {
		if got := Allowed(netip.MustParseAddr(addr)); got != want {
			t.Errorf("Allowed(%s) = %v, want %v", addr, got, want)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, err := Dial(ctx, "tcp", "8.8.4.5:53"); !errors.Is(err, ErrRefused) {
		t.Errorf("dial to a device beside the Mac: %v, want ErrRefused", err)
	}

	macAddrs = func() ([]net.Addr, error) { return nil, errors.New("no list") }
	if Allowed(netip.MustParseAddr("1.1.1.1")) {
		t.Error("an unreadable interface list allowed a dial")
	}
}

func TestEveryIPv6AddressIsRefused(t *testing.T) {
	standIn(t, nil, oneWayOut)
	for _, addr := range []string{"2606:4700:4700::1111", "2620:fe::fe", "2a00:1450:4001::1", "::2"} {
		if Allowed(netip.MustParseAddr(addr)) {
			t.Errorf("Allowed(%s) = true", addr)
		}
	}
}

func TestARouteThroughAnyOtherInterfaceIsRefused(t *testing.T) {
	// A VPN on interface 9 takes one public network.
	standIn(t, nil, map[string]int{"0.0.0.0/0": 7, "1.2.3.0/24": 9, "5.6.7.8/32": 9})
	for addr, want := range map[string]bool{"1.2.3.4": false, "5.6.7.8": false, "1.2.4.1": true, "5.6.7.9": true} {
		if got := Allowed(netip.MustParseAddr(addr)); got != want {
			t.Errorf("Allowed(%s) = %v, want %v", addr, got, want)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, err := Dial(ctx, "tcp", "1.2.3.4:443"); !errors.Is(err, ErrRefused) {
		t.Errorf("dial routed through the VPN: %v, want ErrRefused", err)
	}

	// A VPN that takes the whole internet with two half routes is the way out.
	standIn(t, nil, map[string]int{"0.0.0.0/0": 7, "0.0.0.0/1": 9, "128.0.0.0/1": 9, "1.2.3.0/24": 7})
	for addr, want := range map[string]bool{"1.1.1.1": true, "200.1.1.1": true, "1.2.3.4": false} {
		if got := Allowed(netip.MustParseAddr(addr)); got != want {
			t.Errorf("full tunnel: Allowed(%s) = %v, want %v", addr, got, want)
		}
	}

	standIn(t, nil, nil)
	if Allowed(netip.MustParseAddr("1.1.1.1")) {
		t.Error("a Mac with no route allowed a dial")
	}
}

// IANA's special-purpose address registries, every entry, from
// https://www.iana.org/assignments/iana-ipv4-special-registry and
// https://www.iana.org/assignments/iana-ipv6-special-registry.
var ianaSpecial = []string{
	"0.0.0.0/8", "0.0.0.0/32", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
	"172.16.0.0/12", "192.0.0.0/24", "192.0.0.0/29", "192.0.0.8/32", "192.0.0.9/32", "192.0.0.10/32",
	"192.0.0.170/32", "192.0.0.171/32", "192.0.2.0/24", "192.31.196.0/24", "192.52.193.0/24",
	"192.88.99.0/24", "192.88.99.2/32", "192.168.0.0/16", "192.175.48.0/24", "198.18.0.0/15",
	"198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4", "255.255.255.255/32",

	"::1/128", "::/128", "::ffff:0:0/96", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64", "100:0:0:1::/64",
	"2001::/23", "2001::/32", "2001:1::1/128", "2001:1::2/128", "2001:1::3/128", "2001:2::/48", "2001:3::/32",
	"2001:4:112::/48", "2001:10::/28", "2001:20::/28", "2001:30::/28", "2001:db8::/32", "2002::/16",
	"2620:4f:8000::/48", "3fff::/20", "5f00::/16", "fc00::/7", "fe80::/10",
}

// last is the highest address in p.
func last(p netip.Prefix) netip.Addr {
	b := p.Masked().Addr().AsSlice()
	for i := p.Bits(); i < len(b)*8; i++ {
		b[i/8] |= 0x80 >> (i % 8)
	}
	a, _ := netip.AddrFromSlice(b)
	return a
}

func TestEveryIANASpecialPurposeBlockIsRefused(t *testing.T) {
	standIn(t, nil, oneWayOut)
	for _, s := range ianaSpecial {
		p := netip.MustParsePrefix(s)
		for _, a := range []netip.Addr{p.Addr(), last(p)} {
			// The range alone, for the day IPv6 is added, and the whole check.
			if !Refused(a) || Allowed(a) {
				t.Errorf("%s: %s: Refused %v, Allowed %v", s, a, Refused(a), Allowed(a))
			}
		}
	}
}

func TestAnAllowedAddressIsPublicIPv4OffTheMacsNetworks(t *testing.T) {
	onLink := []string{"8.8.4.4/24", "77.1.0.9/16", "2606:4700::6810:1/64"}
	standIn(t, onLink, oneWayOut)
	special := ianaSpecial
	for _, s := range onLink {
		special = append(special, netip.MustParsePrefix(s).Masked().String())
	}
	r := rand.New(rand.NewPCG(1, 2))
	allowed := 0
	for range 200_000 {
		var b []byte
		switch r.IntN(4) {
		case 0, 1: // any IPv4
			b = binary.BigEndian.AppendUint32(nil, r.Uint32())
		case 2: // any IPv6
			b = binary.BigEndian.AppendUint64(binary.BigEndian.AppendUint64(nil, r.Uint64()), r.Uint64())
		case 3: // beside the Mac
			b = netip.MustParsePrefix(onLink[r.IntN(2)]).Masked().Addr().AsSlice()
			b[3] = byte(r.Uint32())
		}
		a, _ := netip.AddrFromSlice(b)
		if !Allowed(a) {
			continue
		}
		allowed++
		if !a.Is4() || !a.IsGlobalUnicast() || a.IsPrivate() {
			t.Fatalf("allowed %s, which is not public IPv4", a)
		}
		for _, s := range special {
			if netip.MustParsePrefix(s).Contains(a) {
				t.Fatalf("allowed %s, which is in %s", a, s)
			}
		}
	}
	if allowed == 0 {
		t.Fatal("no address was allowed: the test proves nothing")
	}
}

func TestADialThatWaitsTooLongForARouteCheckIsRefused(t *testing.T) {
	saved := routePermits
	t.Cleanup(func() { routePermits = saved })
	routePermits = make(chan struct{}, 1)
	routePermits <- struct{}{}
	looked := false
	standIn(t, nil, oneWayOut)
	route = func(netip.Prefix) (hop, error) {
		looked = true
		return hop{ifIndex: 7}, nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	start := time.Now()
	c, err := Dial(ctx, "udp", "1.1.1.1:53")
	if err == nil {
		c.Close()
		t.Fatal("the dial went through without a route check")
	}
	if !errors.Is(err, ErrRefused) {
		t.Errorf("%v, want ErrRefused", err)
	}
	if looked {
		t.Error("the route was looked up past the permits")
	}
	if waited := time.Since(start); waited > 2*time.Second {
		t.Errorf("the dial waited %v past its context", waited)
	}
}

func TestARouteThroughAnotherGatewayIsRefused(t *testing.T) {
	// Both gateways are on the way out's interface.
	standIn(t, nil, nil)
	first, second := netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("192.0.2.2")
	behindSecond := netip.MustParsePrefix("1.2.3.0/24")
	route = func(dst netip.Prefix) (hop, error) {
		if behindSecond.Contains(dst.Addr()) {
			return hop{7, second}, nil
		}
		return hop{7, first}, nil
	}
	for addr, want := range map[string]bool{"1.2.3.4": false, "1.2.4.1": true} {
		if got := Allowed(netip.MustParseAddr(addr)); got != want {
			t.Errorf("Allowed(%s) = %v, want %v", addr, got, want)
		}
	}
}
