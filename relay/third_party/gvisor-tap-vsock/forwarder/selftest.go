// Catflap's own: see ../NOTICE.

package forwarder

import (
	"context"
	"errors"
	"fmt"
	"net"
	"time"

	"github.com/delicatematter/catflap/relay/deny"
)

// hostDial opens every flow's host side, TCP and UDP. A variable so tests can
// stand in a dial.
var hostDial dialFunc = deny.Dial

// SelfTest dials addresses no VM may reach, the Mac's own among them, over TCP
// and UDP, through the dial the forwarders use. It is an error if any is not
// refused. A refused dial sends nothing.
func SelfTest() error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	mac, err := deny.MacAddresses()
	if err != nil {
		return err
	}
	addresses := []string{"127.0.0.1", "10.0.0.1", "100.100.100.100", "169.254.169.254", "::1"}
	for _, a := range mac {
		addresses = append(addresses, a.String())
	}
	for _, network := range []string{"tcp", "udp"} {
		for _, a := range addresses {
			address := net.JoinHostPort(a, "9")
			c, err := hostDial(ctx, network, address)
			if err == nil {
				c.Close()
			}
			if !errors.Is(err, deny.ErrRefused) {
				return fmt.Errorf("%s to %s was not refused: %v", network, address, err)
			}
		}
	}
	return nil
}
