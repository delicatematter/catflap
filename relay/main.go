// catflap-relay is the network of one VM. File descriptor 3 is the VM's end
// of a datagram socket pair. With -bake, only for a macOS base build,
// descriptor 4 is a stream the relay joins to the guest's SSH port (package
// bake). The relay
// exits when stdin closes or its parent changes, so it dies with the process
// that started it.
package main

import (
	"context"
	"flag"
	"io"
	"net"
	"os"
	"time"

	"github.com/delicatematter/catflap/relay/bake"
	"github.com/delicatematter/catflap/relay/third_party/gvisor-tap-vsock/network"
	log "github.com/sirupsen/logrus"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

func main() {
	// At start, so a parent gone before the watch begins is still seen.
	parent := os.Getppid()
	baking := flag.Bool("bake", false, "serve DHCP and join descriptor 4 to the guest's SSH port")
	flag.Parse()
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
	ctx := context.Background()
	var with []func(*stack.Stack)
	// Without -bake, descriptor 4 may be the Go runtime's own: never touch it.
	if *baking {
		app, err := net.FileConn(os.NewFile(4, "bake"))
		if err != nil {
			log.Fatalf("fd 4: %v", err)
		}
		with = append(with, func(s *stack.Stack) { bake.Serve(ctx, s, app) })
	}
	log.Fatal(network.Serve(ctx, conn, with...))
}

// watchParent returns at the first tick on which parent() is no longer start.
func watchParent(start int, parent func() int, tick <-chan time.Time) {
	for range tick {
		if parent() != start {
			return
		}
	}
}
