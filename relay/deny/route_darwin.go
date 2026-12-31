package deny

import (
	"encoding/binary"
	"errors"
	"net/netip"
	"os"
	"sync/atomic"
	"syscall"
	"time"
)

var routeSeq atomic.Int32

// kernelRoute asks the kernel's routing table over a routing socket, which the
// App Sandbox allows: it is what `route -n get` uses. A /32 asks which route
// the kernel would send that address by; a shorter prefix asks for the route
// of exactly that prefix.
func kernelRoute(dst netip.Prefix) (hop, error) {
	if !dst.Addr().Is4() {
		return hop{}, errNoRoute
	}
	fd, err := syscall.Socket(syscall.AF_ROUTE, syscall.SOCK_RAW, syscall.AF_UNSPEC)
	if err != nil {
		return hop{}, err
	}
	defer syscall.Close(fd)
	// One second for the whole lookup: the read timeout restarts on every
	// other process's message, so each read gets only what is left.
	deadline := time.Now().Add(time.Second)

	seq := routeSeq.Add(1)
	addrs := int32(syscall.RTA_DST | syscall.RTA_IFP)
	msg := make([]byte, syscall.SizeofRtMsghdr, syscall.SizeofRtMsghdr+2*16+20)
	msg = append(msg, sockaddrIn(dst.Addr())...)
	if dst.Bits() < 32 {
		addrs |= syscall.RTA_NETMASK
		var mask [4]byte
		for i := range mask {
			mask[i] = byte(0xff << (8 - max(0, min(8, dst.Bits()-8*i))))
		}
		msg = append(msg, sockaddrIn(netip.AddrFrom4(mask))...)
	}
	// An empty link-level address asks the kernel to name the route's interface.
	msg = append(msg, 20, syscall.AF_LINK)
	msg = append(msg, make([]byte, 18)...)
	binary.LittleEndian.PutUint16(msg[0:], uint16(len(msg)))
	msg[2] = syscall.RTM_VERSION
	msg[3] = syscall.RTM_GET
	binary.LittleEndian.PutUint32(msg[12:], uint32(addrs))
	binary.LittleEndian.PutUint32(msg[20:], uint32(seq))
	if _, err := syscall.Write(fd, msg); err != nil {
		// ESRCH: no route.
		return hop{}, err
	}

	pid := int32(os.Getpid())
	buf := make([]byte, 2048)
	for {
		left := time.Until(deadline)
		if left <= 0 {
			return hop{}, syscall.ETIMEDOUT
		}
		tv := syscall.NsecToTimeval(left.Nanoseconds())
		if err := syscall.SetsockoptTimeval(fd, syscall.SOL_SOCKET, syscall.SO_RCVTIMEO, &tv); err != nil {
			return hop{}, err
		}
		n, err := syscall.Read(fd, buf)
		if err != nil {
			return hop{}, err
		}
		// Every routing socket sees every process's messages: take only our answer.
		if n < syscall.SizeofRtMsghdr || buf[3] != syscall.RTM_GET ||
			int32(binary.LittleEndian.Uint32(buf[16:])) != pid || int32(binary.LittleEndian.Uint32(buf[20:])) != seq {
			continue
		}
		if e := binary.LittleEndian.Uint32(buf[24:]); e != 0 {
			return hop{}, syscall.Errno(e)
		}
		return replyHop(buf[:n])
	}
}

// replyHop reads the gateway and the index of the interface in an RTM_GET answer.
func replyHop(m []byte) (hop, error) {
	var h hop
	got := binary.LittleEndian.Uint32(m[12:])
	at := syscall.SizeofRtMsghdr
	for bit := uint32(1); bit <= syscall.RTA_IFP; bit <<= 1 {
		if got&bit == 0 {
			continue
		}
		if at >= len(m) {
			return hop{}, errNoRoute
		}
		size := int(m[at])
		switch bit {
		case syscall.RTA_GATEWAY:
			// A route with no gateway, like a tunnel's, has a link-level address here.
			if size >= 8 && at+8 <= len(m) && m[at+1] == syscall.AF_INET {
				h.gateway = netip.AddrFrom4([4]byte(m[at+4 : at+8]))
			}
		case syscall.RTA_IFP:
			if size < 4 || at+4 > len(m) || m[at+1] != syscall.AF_LINK {
				return hop{}, errNoRoute
			}
			if h.ifIndex = int(binary.LittleEndian.Uint16(m[at+2:])); h.ifIndex > 0 {
				return h, nil
			}
			return hop{}, errNoRoute
		}
		// Each sockaddr is padded to four bytes; an empty one takes four.
		if size == 0 {
			size = 4
		}
		at += (size + 3) &^ 3
	}
	return hop{}, errNoRoute
}

func sockaddrIn(a netip.Addr) []byte {
	b := make([]byte, 16)
	b[0], b[1] = 16, syscall.AF_INET
	ip := a.As4()
	copy(b[4:], ip[:])
	return b
}

// bindTo pins the socket to one interface: the kernel then sends it out that
// interface or not at all, whatever the routes say by the time it connects.
func bindTo(c syscall.RawConn, ifIndex int) error {
	var serr error
	if err := c.Control(func(fd uintptr) {
		serr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF, ifIndex)
	}); err != nil {
		return err
	}
	return errors.Join(serr)
}
