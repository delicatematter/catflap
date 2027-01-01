package names

import (
	"testing"

	"golang.org/x/net/dns/dnsmessage"
)

// macOS answers localhost itself, so this needs no network.
func TestTheMacsResolverAnswers(t *testing.T) {
	found, code := ask("localhost.", dnsmessage.TypeA)
	if code != dnsmessage.RCodeSuccess || len(found) != 1 || string(found[0].data) != "\x7f\x00\x00\x01" {
		t.Fatalf("%v %+v", code, found)
	}
}
