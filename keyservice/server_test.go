package keyservice

import (
	"context"
	"errors"
	"testing"

	"github.com/getsops/sops/v3/keys"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// fakeMasterKey is a keys.MasterKey of a type this build does not carry.
type fakeMasterKey struct{ keys.MasterKey }

func (fakeMasterKey) TypeToIdentifier() string { return "kms" }

func TestKeyFromMasterKeyUnsupported(t *testing.T) {
	key := KeyFromMasterKey(fakeMasterKey{})
	unsupported, ok := key.KeyType.(*Key_UnsupportedKey)
	require.True(t, ok, "expected Key_UnsupportedKey, got %T", key.KeyType)
	assert.Equal(t, "kms", unsupported.TypeName)
}

func TestServerRejectsUnsupportedKeyType(t *testing.T) {
	key := KeyFromMasterKey(fakeMasterKey{})
	server := Server{}

	_, err := server.Encrypt(context.Background(), &EncryptRequest{Key: &key, Plaintext: []byte("x")})
	var unsupported *keys.UnsupportedKeyTypeError
	require.True(t, errors.As(err, &unsupported), "encrypt: expected UnsupportedKeyTypeError, got %v", err)
	assert.Equal(t, "unsupported key type kms (age-only build)", err.Error())

	_, err = server.Decrypt(context.Background(), &DecryptRequest{Key: &key, Ciphertext: []byte("x")})
	require.True(t, errors.As(err, &unsupported), "decrypt: expected UnsupportedKeyTypeError, got %v", err)
	assert.Equal(t, "unsupported key type kms (age-only build)", err.Error())
}

func TestServerRejectsMissingKey(t *testing.T) {
	server := Server{}
	_, err := server.Encrypt(context.Background(), &EncryptRequest{})
	assert.EqualError(t, err, "Must provide a key")
	_, err = server.Decrypt(context.Background(), &DecryptRequest{Key: &Key{}})
	assert.EqualError(t, err, "Must provide a key")
}
