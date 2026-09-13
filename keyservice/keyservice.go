/*
Package keyservice implements the local key service SOPS uses to encrypt and
decrypt the data key with master keys. This age-only build serves age keys
only; the gRPC transport and the other key backends were removed.
*/
package keyservice

import (
	"github.com/getsops/sops/v3/age"
	"github.com/getsops/sops/v3/keys"
)

// KeyFromMasterKey converts a SOPS internal MasterKey to a key service Key.
// A MasterKey of a type this build does not carry becomes a Key_UnsupportedKey,
// which the server rejects with keys.UnsupportedKeyTypeError.
func KeyFromMasterKey(mk keys.MasterKey) Key {
	switch mk := mk.(type) {
	case *age.MasterKey:
		return Key{
			KeyType: &Key_AgeKey{
				AgeKey: &AgeKey{
					Recipient: mk.Recipient,
				},
			},
		}
	default:
		return Key{
			KeyType: &Key_UnsupportedKey{
				TypeName: mk.TypeToIdentifier(),
			},
		}
	}
}
