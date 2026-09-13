package keys

import "fmt"

// UnsupportedKeyTypeError is returned when a file or a configuration names a
// master key type this build does not carry. This build is age-only: the
// KMS, GCP KMS, Azure Key Vault, HuaweiCloud KMS, HashiCorp Vault and PGP
// backends were removed. The file format still reserves their fields, so a
// file that carries one of them is rejected with this error instead of being
// read with fewer recipients than it declares.
type UnsupportedKeyTypeError struct {
	// KeyType is the identifier of the key type as it appears in the file or
	// configuration (for example "kms" or "pgp").
	KeyType string
}

func (e *UnsupportedKeyTypeError) Error() string {
	return fmt.Sprintf("unsupported key type %s (age-only build)", e.KeyType)
}
