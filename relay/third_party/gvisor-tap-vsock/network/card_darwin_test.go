// Catflap's own: see ../NOTICE.

package network

import (
	"context"
	"errors"
	"net"
	"os"
	"syscall"
	"testing"
	"time"
)

// vm returns the VM's end of a running relay network.
func vm(t *testing.T) net.Conn {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	var ends [2]net.Conn
	for i, fd := range fds {
		if err := syscall.SetNonblock(fd, true); err != nil {
			t.Fatal(err)
		}
		f := os.NewFile(uintptr(fd), "vm")
		if ends[i], err = net.FileConn(f); err != nil {
			t.Fatal(err)
		}
		f.Close()
	}
	done := make(chan struct{})
	go func() {
		_ = Serve(context.Background(), ends[0])
		close(done)
	}()
	t.Cleanup(func() {
		ends[0].Close()
		ends[1].Close()
		<-done
	})
	return ends[1]
}

// ask is an ARP request for the gateway from the card address ending in last.
func ask(last byte) []byte {
	src := []byte{2, 0, 0, 0, 0, last}
	f := []byte{255, 255, 255, 255, 255, 255}
	f = append(f, src...)
	f = append(f, 8, 6, 0, 1, 8, 0, 6, 4, 0, 1)
	f = append(f, src...)
	f = append(f, 192, 168, 127, 2, 0, 0, 0, 0, 0, 0, 192, 168, 127, 1)
	return f
}

// answered reports whether the gateway answers an ARP request from last.
func answered(t *testing.T, c net.Conn, last byte) bool {
	t.Helper()
	if _, err := c.Write(ask(last)); err != nil {
		t.Fatal(err)
	}
	_ = c.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	b := make([]byte, 2048)
	for {
		n, err := c.Read(b)
		if err != nil {
			return false
		}
		if n >= 42 && b[5] == last && b[13] == 6 && b[21] == 2 {
			return true
		}
	}
}

func TestOnlyTheFirstCardAddressIsServed(t *testing.T) {
	c := vm(t)
	if !answered(t, c, 1) {
		t.Fatal("the first address got no answer")
	}
	if answered(t, c, 2) {
		t.Error("a second address got an answer")
	}
	if !answered(t, c, 1) {
		t.Error("the first address got no answer after a second was tried")
	}
}

func TestTheRelayGoesOnWhileTheVMTakesNoFrames(t *testing.T) {
	c := vm(t)
	// Each frame gets an answer that is never read, far more than the socket holds.
	end := time.Now().Add(20 * time.Second)
	for i := 0; i < 400; {
		_, err := c.Write(ask(1))
		switch {
		case err == nil:
			i++
		case !errors.Is(err, syscall.ENOBUFS):
			t.Fatal(err)
		case time.Now().After(end):
			t.Fatalf("the relay stopped after %d frames", i)
		default:
			time.Sleep(time.Millisecond)
		}
	}
}
