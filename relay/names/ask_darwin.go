package names

/*
#include <dns_sd.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct {
	char name[kDNSServiceMaxDomainName];
	uint16_t type, size;
	uint32_t ttl;
	unsigned char *data;
} record;

typedef struct {
	record *all;
	int count, done;
	uint16_t type;
	DNSServiceErrorType error;
} result;

static void got(DNSServiceRef ref, DNSServiceFlags flags, uint32_t interface, DNSServiceErrorType error,
	const char *name, uint16_t type, uint16_t class, uint16_t size, const void *data, uint32_t ttl, void *to) {
	result *r = to;
	if (error) {
		r->error = error;
		r->done = 1;
		return;
	}
	if (!(flags & kDNSServiceFlagsAdd)) return;
	record *all = realloc(r->all, (r->count + 1) * sizeof(record));
	unsigned char *copy = malloc(size ? size : 1);
	if (!all || !copy) {
		if (all) r->all = all;
		free(copy);
		r->error = kDNSServiceErr_NoMemory;
		r->done = 1;
		return;
	}
	memcpy(copy, data, size);
	r->all = all;
	record *n = &all[r->count++];
	strlcpy(n->name, name, sizeof n->name);
	n->type = type;
	n->size = size;
	n->ttl = ttl;
	n->data = copy;
	// The names on the way come first, then the records asked for.
	if (type == r->type && !(flags & kDNSServiceFlagsMoreComing)) r->done = 1;
}

static void look(const char *name, uint16_t type, int ms, result *r) {
	DNSServiceRef ref;
	r->type = type;
	r->error = DNSServiceQueryRecord(&ref, kDNSServiceFlagsReturnIntermediates, 0, name, type, kDNSServiceClass_IN, got, r);
	if (r->error) return;
	uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000 + ms;
	while (!r->done) {
		uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000;
		struct pollfd p = {.fd = DNSServiceRefSockFD(ref), .events = POLLIN};
		if (now >= end || poll(&p, 1, (int)(end - now)) == 0) {
			r->error = kDNSServiceErr_Timeout;
			break;
		}
		if (p.revents && (r->error = DNSServiceProcessResult(ref))) break;
	}
	DNSServiceRefDeallocate(ref);
}

static void drop(result *r) {
	for (int i = 0; i < r->count; i++) free(r->all[i].data);
	free(r->all);
}
*/
import "C"

import (
	"time"
	"unsafe"

	"golang.org/x/net/dns/dnsmessage"
)

// A guest's own resolver asks again after about five seconds.
const patience = 5 * time.Second

// ask gives the question to mDNSResponder, the Mac's resolver, which the App
// Sandbox allows. The relay itself connects to no resolver.
func ask(name string, kind dnsmessage.Type) ([]record, dnsmessage.RCode) {
	n := C.CString(name)
	defer C.free(unsafe.Pointer(n))
	r := (*C.result)(C.calloc(1, C.sizeof_result))
	defer C.free(unsafe.Pointer(r))
	C.look(n, C.uint16_t(kind), C.int(patience.Milliseconds()), r)
	defer C.drop(r)
	var out []record
	for _, c := range unsafe.Slice(r.all, int(r.count)) {
		out = append(out, record{
			name: C.GoString(&c.name[0]), kind: dnsmessage.Type(c._type), ttl: uint32(c.ttl),
			data: C.GoBytes(unsafe.Pointer(c.data), C.int(c.size)),
		})
	}
	switch r.error {
	case C.kDNSServiceErr_NoError, C.kDNSServiceErr_NoSuchRecord:
		return out, dnsmessage.RCodeSuccess
	case C.kDNSServiceErr_NoSuchName:
		return out, dnsmessage.RCodeNameError
	}
	return nil, dnsmessage.RCodeServerFailure
}
