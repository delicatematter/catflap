// Catflap's own: see ../NOTICE.

package forwarder

import (
	"context"
	"net"
)

// dialFunc opens a flow's host side.
type dialFunc func(ctx context.Context, network, address string) (net.Conn, error)

// slots counts a forwarder's live flows. A flow takes a slot before it opens
// anything on the Mac, and frees it once its host socket is closed.
type slots chan struct{}

func newSlots(n int) slots { return make(slots, n) }

// take reports false if every slot is in use.
func (s slots) take() bool {
	select {
	case s <- struct{}{}:
		return true
	default:
		return false
	}
}

func (s slots) free() { <-s }
