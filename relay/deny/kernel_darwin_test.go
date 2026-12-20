package deny

import (
	"context"
	"errors"
	"net"
	"net/netip"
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
	route = func(netip.Prefix) (int, error) { return out, nil }
	port := listen(t)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if c, err := Dial(ctx, "tcp", "127.0.0.1:"+port); err == nil {
		c.Close()
		t.Error("a socket bound to the way out connected through loopback")
	}
}
