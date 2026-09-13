package keyservice

import (
	"context"
	"errors"
	"fmt"

	"github.com/getsops/sops/v3/age"
	"github.com/getsops/sops/v3/keys"
)

// Server is a key service server that uses SOPS MasterKeys to fulfill requests
type Server struct {
	// Prompt indicates whether the server should prompt before decrypting or encrypting data
	Prompt bool
}

func (ks *Server) encryptWithAge(key *AgeKey, plaintext []byte) ([]byte, error) {
	ageKey := age.MasterKey{
		Recipient: key.Recipient,
	}

	if err := ageKey.Encrypt(plaintext); err != nil {
		return nil, err
	}

	return []byte(ageKey.EncryptedKey), nil
}

func (ks *Server) decryptWithAge(key *AgeKey, ciphertext []byte) ([]byte, error) {
	ageKey := age.MasterKey{
		Recipient: key.Recipient,
	}
	ageKey.EncryptedKey = string(ciphertext)
	plaintext, err := ageKey.Decrypt()
	return []byte(plaintext), err
}

// Encrypt takes an encrypt request and encrypts the provided plaintext with the provided key, returning the encrypted
// result
func (ks Server) Encrypt(ctx context.Context,
	req *EncryptRequest) (*EncryptResponse, error) {
	key := req.Key
	if key == nil {
		return nil, errors.New("Must provide a key")
	}
	var response *EncryptResponse
	switch k := key.KeyType.(type) {
	case *Key_AgeKey:
		ciphertext, err := ks.encryptWithAge(k.AgeKey, req.Plaintext)
		if err != nil {
			return nil, err
		}
		response = &EncryptResponse{
			Ciphertext: ciphertext,
		}
	case nil:
		return nil, errors.New("Must provide a key")
	default:
		return nil, unsupportedKeyType(key)
	}
	if ks.Prompt {
		err := ks.prompt(key, "encrypt")
		if err != nil {
			return nil, err
		}
	}
	return response, nil
}

func keyToString(key *Key) string {
	switch k := key.KeyType.(type) {
	case *Key_AgeKey:
		return fmt.Sprintf("age key with recipient %s", k.AgeKey.Recipient)
	case *Key_UnsupportedKey:
		return fmt.Sprintf("unsupported key type %s", k.TypeName)
	default:
		return "Unknown key type"
	}
}

// unsupportedKeyType names the key type in the error so the caller learns
// which recipient this age-only build cannot serve.
func unsupportedKeyType(key *Key) error {
	switch k := key.KeyType.(type) {
	case *Key_UnsupportedKey:
		return &keys.UnsupportedKeyTypeError{KeyType: k.TypeName}
	default:
		return &keys.UnsupportedKeyTypeError{KeyType: fmt.Sprintf("%T", key.KeyType)}
	}
}

func (ks Server) prompt(key *Key, requestType string) error {
	keyString := keyToString(key)
	var response string
	for response != "y" && response != "n" {
		fmt.Printf("\nReceived %s request using %s. Respond to request? (y/n): ", requestType, keyString)
		_, err := fmt.Scanln(&response)
		if err != nil {
			return err
		}
	}
	if response == "n" {
		return errors.New("Request rejected by user")
	}
	return nil
}

// Decrypt takes a decrypt request and decrypts the provided ciphertext with the provided key, returning the decrypted
// result
func (ks Server) Decrypt(ctx context.Context,
	req *DecryptRequest) (*DecryptResponse, error) {
	key := req.Key
	if key == nil {
		return nil, errors.New("Must provide a key")
	}
	var response *DecryptResponse
	switch k := key.KeyType.(type) {
	case *Key_AgeKey:
		plaintext, err := ks.decryptWithAge(k.AgeKey, req.Ciphertext)
		if err != nil {
			return nil, err
		}
		response = &DecryptResponse{
			Plaintext: plaintext,
		}
	case nil:
		return nil, errors.New("Must provide a key")
	default:
		return nil, unsupportedKeyType(key)
	}
	if ks.Prompt {
		err := ks.prompt(key, "decrypt")
		if err != nil {
			return nil, err
		}
	}
	return response, nil
}
