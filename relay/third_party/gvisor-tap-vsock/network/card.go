// Catflap's own: see ../NOTICE.

package network

import (
	"errors"
	"net"
	"syscall"
	"time"
)

const headerSize = 14 // of an Ethernet frame

// card is the VM's end as the switch sees it, held to one address: the switch
// remembers every source address and never forgets one.
type card struct {
	net.Conn
	mac   [6]byte
	known bool
}

// Read returns the next frame from the first source address seen, and drops
// every other.
func (c *card) Read(b []byte) (int, error) {
	for {
		n, err := c.Conn.Read(b)
		if err != nil {
			return n, err
		}
		if n < headerSize {
			continue
		}
		src := [6]byte(b[6:12])
		if !c.known {
			c.mac, c.known = src, true
		}
		if src == c.mac {
			return n, nil
		}
	}
}

// Write drops the frame if the VM takes none for about 10 ms. The switch
// itself would try again without a pause, for as long as the VM waits.
func (c *card) Write(b []byte) (int, error) {
	for wait := 50 * time.Microsecond; ; wait *= 2 {
		n, err := c.Conn.Write(b)
		if !errors.Is(err, syscall.ENOBUFS) {
			return n, err
		}
		if wait > 6*time.Millisecond {
			return len(b), nil
		}
		time.Sleep(wait)
	}
}
