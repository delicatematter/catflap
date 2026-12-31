//go:build !darwin

package deny

import (
	"net/netip"
	"syscall"
)

// The relay runs only on macOS. Elsewhere there is no routing table to ask,
// so no address has a way out and every dial is refused.
func kernelRoute(netip.Prefix) (hop, error) { return hop{}, errNoRoute }

func bindTo(syscall.RawConn, int) error { return errNoRoute }
