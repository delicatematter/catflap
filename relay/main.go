// catflap-relay is the network of one VM. File descriptor 3 is the VM's end
// of a datagram socket pair; it is the only socket the relay serves. The
// relay exits when stdin closes or its parent changes, so it dies with the
// process that started it.
package main

import (
	"context"
	"io"
	"net"
	"os"
	"time"

	"github.com/delicatematter/catflap/relay/third_party/gvisor-tap-vsock/network"
	log "github.com/sirupsen/logrus"
)

func main() {
	// At start, so a parent gone before the watch begins is still seen.
	parent := os.Getppid()
	log.SetLevel(log.WarnLevel)
	conn, err := net.FileConn(os.NewFile(3, "vm"))
	if err != nil {
		log.Fatalf("fd 3: %v", err)
	}
	go func() {
		_, _ = io.Copy(io.Discard, os.Stdin)
		os.Exit(0)
	}()
	go func() {
		// Stdin stays open while any process holds the pipe, and the app
		// cannot signal an orphaned relay from inside its sandbox.
		watchParent(parent, os.Getppid, time.NewTicker(time.Second).C)
		os.Exit(0)
	}()
	log.Fatal(network.Serve(context.Background(), conn))
}

// watchParent returns at the first tick on which parent() is no longer start.
func watchParent(start int, parent func() int, tick <-chan time.Time) {
	for range tick {
		if parent() != start {
			return
		}
	}
}
