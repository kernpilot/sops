package keyservice

import "context"

// The request and response types below are plain Go structs. Upstream
// generates them from keyservice.proto and serves them over gRPC; this
// age-only build has no remote key service, so the Protocol Buffers and
// gRPC code was removed and only the local client remains. The field names
// match the generated code so callers compile unchanged.

// Key is a master key that can be used to encrypt or decrypt a data key.
type Key struct {
	KeyType isKey_KeyType
}

type isKey_KeyType interface {
	isKey_KeyType()
}

// Key_AgeKey wraps an age recipient.
type Key_AgeKey struct {
	AgeKey *AgeKey
}

// Key_UnsupportedKey names a master key type this build does not carry.
// KeyFromMasterKey returns it for any keys.MasterKey that is not an age key,
// so the server can reject the request with a clear error.
type Key_UnsupportedKey struct {
	TypeName string
}

func (*Key_AgeKey) isKey_KeyType()         {}
func (*Key_UnsupportedKey) isKey_KeyType() {}

// AgeKey is an age recipient.
type AgeKey struct {
	Recipient string
}

// EncryptRequest asks the key service to encrypt a plaintext data key with
// the given master key.
type EncryptRequest struct {
	Key       *Key
	Plaintext []byte
}

// EncryptResponse carries the data key encrypted by the master key.
type EncryptResponse struct {
	Ciphertext []byte
}

// DecryptRequest asks the key service to decrypt an encrypted data key with
// the given master key.
type DecryptRequest struct {
	Key        *Key
	Ciphertext []byte
}

// DecryptResponse carries the decrypted data key.
type DecryptResponse struct {
	Plaintext []byte
}

// KeyServiceClient is the client side of the key service.
type KeyServiceClient interface {
	Encrypt(ctx context.Context, in *EncryptRequest) (*EncryptResponse, error)
	Decrypt(ctx context.Context, in *DecryptRequest) (*DecryptResponse, error)
}

// KeyServiceServer is the server side of the key service.
type KeyServiceServer interface {
	Encrypt(context.Context, *EncryptRequest) (*EncryptResponse, error)
	Decrypt(context.Context, *DecryptRequest) (*DecryptResponse, error)
}
