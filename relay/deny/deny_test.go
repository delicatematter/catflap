package deny

import (
	"context"
	"errors"
	"io"
	"log"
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
		{"2000:ffff:ffff:ffff:ffff:ffff:ffff:ffff", false}, {"2001::", true}, {"2001:0:ffff:ffff:ffff:ffff:ffff:ffff", true}, {"2001:1::", false},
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

func TestTheMacsOwnAddressesAreRefusedWhateverTheirRange(t *testing.T) {
	saved := macAddrs
	defer func() { macAddrs = saved }()
	macAddrs = func() ([]net.Addr, error) {
		return []net.Addr{
			&net.IPNet{IP: net.ParseIP("198.51.100.7").To4(), Mask: net.CIDRMask(24, 32)},
			&net.IPNet{IP: net.ParseIP("8.8.4.4").To4(), Mask: net.CIDRMask(24, 32)},
			&net.IPNet{IP: net.ParseIP("2606:4700::6810:1"), Mask: net.CIDRMask(64, 128)},
		}, nil
	}
	for addr, want := range map[string]bool{
		"8.8.4.4": false, "::ffff:8.8.4.4": false, "2606:4700::6810:1": false,
		"8.8.4.5": true, "2606:4700::6810:2": true, "1.1.1.1": true,
	} {
		if got := Allowed(netip.MustParseAddr(addr)); got != want {
			t.Errorf("Allowed(%s) = %v, want %v", addr, got, want)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, err := Dial(ctx, "tcp", "8.8.4.4:53"); !errors.Is(err, ErrRefused) {
		t.Errorf("dial to the Mac's public address: %v, want ErrRefused", err)
	}

	macAddrs = func() ([]net.Addr, error) { return nil, errors.New("no list") }
	if Allowed(netip.MustParseAddr("1.1.1.1")) {
		t.Error("an unreadable interface list allowed a dial")
	}
}
