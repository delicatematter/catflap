//go:build !darwin

package names

import "golang.org/x/net/dns/dnsmessage"

// The relay runs on macOS only; elsewhere its tests stand in a resolver.
func ask(string, dnsmessage.Type) ([]record, dnsmessage.RCode) {
	return nil, dnsmessage.RCodeServerFailure
}
