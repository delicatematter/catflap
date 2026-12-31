package deny

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// Loopback is a second interface every Mac has: these dials take the real
// routing table and the real kernel, with the ranges and the Mac's networks
// stood out of the way.
func onlyTheRoutes(t *testing.T) {
	t.Helper()
	savedRefused, savedAddrs := refused, macAddrs
	t.Cleanup(func() { refused, macAddrs = savedRefused, savedAddrs })
	refused = nil
	macAddrs = func() ([]net.Addr, error) { return nil, nil }
}

func TestTheKernelsRouteThroughLoopbackIsRefused(t *testing.T) {
	onlyTheRoutes(t)
	port := listen(t)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if _, err := Dial(ctx, "tcp", "127.0.0.1:"+port); !errors.Is(err, ErrRefused) {
		t.Errorf("dial routed through loopback: %v, want ErrRefused", err)
	}
}

func TestTheSocketIsBoundToTheWayOut(t *testing.T) {
	out, err := wayOut()
	if err != nil {
		t.Skipf("this Mac has no default route: %v", err)
	}
	onlyTheRoutes(t)
	saved := route
	t.Cleanup(func() { route = saved })
	// The lookup says every address leaves the way out, as a route that
	// changed after the lookup would.
	route = func(netip.Prefix) (hop, error) { return out, nil }
	port := listen(t)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if c, err := Dial(ctx, "tcp", "127.0.0.1:"+port); err == nil {
		c.Close()
		t.Error("a socket bound to the way out connected through loopback")
	}
}

func TestTheWayOutHasTheDefaultRoutesGateway(t *testing.T) {
	text, err := exec.Command("/sbin/route", "-n", "get", "default").Output()
	if err != nil {
		t.Skipf("this Mac has no default route: %v", err)
	}
	_, after, found := strings.Cut(string(text), "gateway: ")
	if !found {
		t.Skip("this Mac's default route has no gateway")
	}
	line, _, _ := strings.Cut(after, "\n")
	want, err := netip.ParseAddr(line)
	if err != nil || !want.Is4() {
		t.Skip("the default route's gateway is not an IPv4 address")
	}
	got, err := route(defaultRoute)
	if err != nil || got.gateway != want {
		t.Errorf("the default route's gateway does not match route's (error %v)", err)
	}
}
