// catflap-relay is the network of one VM. File descriptor 3 is the VM's end
// of a datagram socket pair; it is the only socket the relay serves. The
// relay exits when stdin closes, so it dies with the process that started it.
package main

import (
	"context"
	"io"
	"net"
	"os"

	"github.com/delicatematter/catflap/relay/third_party/gvisor-tap-vsock/network"
	log "github.com/sirupsen/logrus"
)

func main() {
	log.SetLevel(log.WarnLevel)
	conn, err := net.FileConn(os.NewFile(3, "vm"))
	if err != nil {
		log.Fatalf("fd 3: %v", err)
	}
	go func() {
		_, _ = io.Copy(io.Discard, os.Stdin)
		os.Exit(0)
	}()
	log.Fatal(network.Serve(context.Background(), conn))
}
