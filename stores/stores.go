/*
Package stores acts as a layer between the internal representation of encrypted files and the encrypted files
themselves.

Subpackages implement serialization and deserialization to multiple formats.

This package defines the structure SOPS files should have and conversions to and from the internal representation. Part
of the purpose of this package is to make it easy to change the SOPS file format while remaining backwards-compatible.
*/
package stores

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/getsops/sops/v3"
	"github.com/getsops/sops/v3/age"
	"github.com/getsops/sops/v3/keys"
)

const (
	// SopsMetadataKey is the key used to store SOPS metadata at in SOPS encrypted files.
	SopsMetadataKey = "sops"
)

// Metadata is stored in SOPS encrypted files, and it contains the information necessary to decrypt the file.
// This struct is just used for serialization, and SOPS uses another struct internally, sops.Metadata. It exists
// in order to allow the binary format to stay backwards compatible over time, but at the same time allow the internal
// representation SOPS uses to change over time.
//
// This age-only build keeps the file format of upstream. The fields of the
// key types it does not carry (kms, gcp_kms, hckms, azure_kv, hc_vault, pgp)
// are still decoded so that a file which carries one of them is rejected
// with keys.UnsupportedKeyTypeError instead of being read with fewer
// recipients than it declares. They are never written.
type metadata struct {
	ShamirThreshold           int              `mapstructure:"shamir_threshold,omitempty"`
	KeyGroups                 []keygroup       `mapstructure:"key_groups,omitempty,deep"`
	KMSKeys                   []unsupportedkey `mapstructure:"kms,omitempty"`
	GCPKMSKeys                []unsupportedkey `mapstructure:"gcp_kms,omitempty"`
	HCKmsKeys                 []unsupportedkey `mapstructure:"hckms,omitempty"`
	AzureKeyVaultKeys         []unsupportedkey `mapstructure:"azure_kv,omitempty"`
	VaultKeys                 []unsupportedkey `mapstructure:"hc_vault,omitempty"`
	AgeKeys                   []agekey         `mapstructure:"age,omitempty,deep"`
	LastModified              string           `mapstructure:"lastmodified"`
	MessageAuthenticationCode string           `mapstructure:"mac"`
	PGPKeys                   []unsupportedkey `mapstructure:"pgp,omitempty"`
	UnencryptedSuffix         string           `mapstructure:"unencrypted_suffix,omitempty"`
	EncryptedSuffix           string           `mapstructure:"encrypted_suffix,omitempty"`
	UnencryptedRegex          string           `mapstructure:"unencrypted_regex,omitempty"`
	EncryptedRegex            string           `mapstructure:"encrypted_regex,omitempty"`
	UnencryptedCommentRegex   string           `mapstructure:"unencrypted_comment_regex,omitempty"`
	EncryptedCommentRegex     string           `mapstructure:"encrypted_comment_regex,omitempty"`
	MACOnlyEncrypted          bool             `mapstructure:"mac_only_encrypted,omitempty"`
	Version                   string           `mapstructure:"version"`
}

type keygroup struct {
	PGPKeys           []unsupportedkey `mapstructure:"pgp,omitempty"`
	KMSKeys           []unsupportedkey `mapstructure:"kms,omitempty"`
	GCPKMSKeys        []unsupportedkey `mapstructure:"gcp_kms,omitempty"`
	HCKmsKeys         []unsupportedkey `mapstructure:"hckms,omitempty"`
	AzureKeyVaultKeys []unsupportedkey `mapstructure:"azure_kv,omitempty"`
	VaultKeys         []unsupportedkey `mapstructure:"hc_vault,omitempty"`
	AgeKeys           []agekey         `mapstructure:"age,deep"`
}

// unsupportedkey is the entry of a key type this build does not carry. The
// content is not interpreted; a non-empty list is enough to reject the file.
type unsupportedkey map[string]interface{}

type agekey struct {
	Recipient        string `mapstructure:"recipient"`
	EncryptedDataKey string `mapstructure:"enc"`
}

// metadataFromInternal converts an internal SOPS metadata representation to a
// representation appropriate for storage.
func metadataFromInternal(sopsMetadata sops.Metadata) metadata {
	var m metadata
	m.LastModified = sopsMetadata.LastModified.Format(time.RFC3339)
	m.UnencryptedSuffix = sopsMetadata.UnencryptedSuffix
	m.EncryptedSuffix = sopsMetadata.EncryptedSuffix
	m.UnencryptedRegex = sopsMetadata.UnencryptedRegex
	m.EncryptedRegex = sopsMetadata.EncryptedRegex
	m.UnencryptedCommentRegex = sopsMetadata.UnencryptedCommentRegex
	m.EncryptedCommentRegex = sopsMetadata.EncryptedCommentRegex
	m.MessageAuthenticationCode = sopsMetadata.MessageAuthenticationCode
	m.MACOnlyEncrypted = sopsMetadata.MACOnlyEncrypted
	m.Version = sopsMetadata.Version
	m.ShamirThreshold = sopsMetadata.ShamirThreshold
	if len(sopsMetadata.KeyGroups) == 1 {
		group := sopsMetadata.KeyGroups[0]
		m.AgeKeys = ageKeysFromGroup(group)
	} else {
		for _, group := range sopsMetadata.KeyGroups {
			m.KeyGroups = append(m.KeyGroups, keygroup{
				AgeKeys: ageKeysFromGroup(group),
			})
		}
	}
	return m
}

func ageKeysFromGroup(group sops.KeyGroup) (keys []agekey) {
	for _, key := range group {
		switch key := key.(type) {
		case *age.MasterKey:
			keys = append(keys, agekey{
				Recipient:        key.Recipient,
				EncryptedDataKey: key.EncryptedKey,
			})
		}
	}
	return
}

// ToInternal converts a storage-appropriate Metadata struct to a SOPS internal representation
func (m *metadata) ToInternal() (sops.Metadata, error) {
	lastModified, err := time.Parse(time.RFC3339, m.LastModified)
	if err != nil {
		return sops.Metadata{}, err
	}
	groups, err := m.internalKeygroups()
	if err != nil {
		return sops.Metadata{}, err
	}

	cryptRuleCount := 0
	if m.UnencryptedSuffix != "" {
		cryptRuleCount++
	}
	if m.EncryptedSuffix != "" {
		cryptRuleCount++
	}
	if m.UnencryptedRegex != "" {
		cryptRuleCount++
	}
	if m.EncryptedRegex != "" {
		cryptRuleCount++
	}
	if m.UnencryptedCommentRegex != "" {
		cryptRuleCount++
	}
	if m.EncryptedCommentRegex != "" {
		cryptRuleCount++
	}

	if cryptRuleCount > 1 {
		return sops.Metadata{}, fmt.Errorf("Cannot use more than one of encrypted_suffix, unencrypted_suffix, encrypted_regex, unencrypted_regex, encrypted_comment_regex, or unencrypted_comment_regex in the same file")
	}

	if cryptRuleCount == 0 {
		m.UnencryptedSuffix = sops.DefaultUnencryptedSuffix
	}
	return sops.Metadata{
		KeyGroups:                 groups,
		ShamirThreshold:           m.ShamirThreshold,
		Version:                   m.Version,
		MessageAuthenticationCode: m.MessageAuthenticationCode,
		UnencryptedSuffix:         m.UnencryptedSuffix,
		EncryptedSuffix:           m.EncryptedSuffix,
		UnencryptedRegex:          m.UnencryptedRegex,
		EncryptedRegex:            m.EncryptedRegex,
		UnencryptedCommentRegex:   m.UnencryptedCommentRegex,
		EncryptedCommentRegex:     m.EncryptedCommentRegex,
		MACOnlyEncrypted:          m.MACOnlyEncrypted,
		LastModified:              lastModified,
	}, nil
}

// unsupportedKeyTypes lists the key types this build does not carry, in the
// order upstream converts them, so the error names the first one found.
type unsupportedKeyTypes struct {
	kms, gcpkms, hckms, azkv, vault, pgp []unsupportedkey
}

func (u unsupportedKeyTypes) check() error {
	for _, entry := range []struct {
		name string
		keys []unsupportedkey
	}{
		{"kms", u.kms},
		{"gcp_kms", u.gcpkms},
		{"hckms", u.hckms},
		{"azure_kv", u.azkv},
		{"hc_vault", u.vault},
		{"pgp", u.pgp},
	} {
		if len(entry.keys) > 0 {
			return &keys.UnsupportedKeyTypeError{KeyType: entry.name}
		}
	}
	return nil
}

func (u unsupportedKeyTypes) any() bool {
	return len(u.kms) > 0 || len(u.gcpkms) > 0 || len(u.hckms) > 0 || len(u.azkv) > 0 || len(u.vault) > 0 || len(u.pgp) > 0
}

func internalGroupFrom(unsupported unsupportedKeyTypes, ageKeys []agekey) (sops.KeyGroup, error) {
	if err := unsupported.check(); err != nil {
		return nil, err
	}
	var internalGroup sops.KeyGroup
	for _, ageKey := range ageKeys {
		k, err := ageKey.toInternal()
		if err != nil {
			return nil, err
		}
		internalGroup = append(internalGroup, k)
	}
	return internalGroup, nil
}

func (m *metadata) internalKeygroups() ([]sops.KeyGroup, error) {
	var internalGroups []sops.KeyGroup
	flat := unsupportedKeyTypes{m.KMSKeys, m.GCPKMSKeys, m.HCKmsKeys, m.AzureKeyVaultKeys, m.VaultKeys, m.PGPKeys}
	if flat.any() || len(m.AgeKeys) > 0 {
		internalGroup, err := internalGroupFrom(flat, m.AgeKeys)
		if err != nil {
			return nil, err
		}
		internalGroups = append(internalGroups, internalGroup)
		return internalGroups, nil
	} else if len(m.KeyGroups) > 0 {
		for _, group := range m.KeyGroups {
			nested := unsupportedKeyTypes{group.KMSKeys, group.GCPKMSKeys, group.HCKmsKeys, group.AzureKeyVaultKeys, group.VaultKeys, group.PGPKeys}
			internalGroup, err := internalGroupFrom(nested, group.AgeKeys)
			if err != nil {
				return nil, err
			}
			internalGroups = append(internalGroups, internalGroup)
		}
		return internalGroups, nil
	} else {
		return nil, fmt.Errorf("No keys found in file")
	}
}

func (ageKey *agekey) toInternal() (*age.MasterKey, error) {
	return &age.MasterKey{
		EncryptedKey: ageKey.EncryptedDataKey,
		Recipient:    ageKey.Recipient,
	}, nil
}

// ExampleComplexTree is an example sops.Tree object exhibiting complex relationships
var ExampleComplexTree = sops.Tree{
	Branches: sops.TreeBranches{
		sops.TreeBranch{
			sops.TreeItem{
				Key:   "hello",
				Value: `Welcome to SOPS! Edit this file as you please!`,
			},
			sops.TreeItem{
				Key:   "example_key",
				Value: "example_value",
			},
			sops.TreeItem{
				Key:   sops.Comment{Value: " Example comment"},
				Value: nil,
			},
			sops.TreeItem{
				Key: "example_array",
				Value: []interface{}{
					"example_value1",
					"example_value2",
				},
			},
			sops.TreeItem{
				Key:   "example_number",
				Value: 1234.56789,
			},
			sops.TreeItem{
				Key:   "example_booleans",
				Value: []interface{}{true, false},
			},
		},
	},
}

// ExampleSimpleTree is an example sops.Tree object exhibiting only simple relationships
// with only one nested branch and only simple string values
var ExampleSimpleTree = sops.Tree{
	Branches: sops.TreeBranches{
		sops.TreeBranch{
			sops.TreeItem{
				Key: "Welcome!",
				Value: sops.TreeBranch{
					sops.TreeItem{
						Key:   sops.Comment{Value: " This is an example file."},
						Value: nil,
					},
					sops.TreeItem{
						Key:   "hello",
						Value: "Welcome to SOPS! Edit this file as you please!",
					},
					sops.TreeItem{
						Key:   "example_key",
						Value: "example_value",
					},
				},
			},
		},
	},
}

// ExampleFlatTree is an example sops.Tree object exhibiting only simple relationships
// with no nested branches and only simple string values
var ExampleFlatTree = sops.Tree{
	Branches: sops.TreeBranches{
		sops.TreeBranch{
			sops.TreeItem{
				Key:   sops.Comment{Value: " This is an example file."},
				Value: nil,
			},
			sops.TreeItem{
				Key:   "hello",
				Value: "Welcome to SOPS! Edit this file as you please!",
			},
			sops.TreeItem{
				Key:   "example_key",
				Value: "example_value",
			},
			sops.TreeItem{
				Key:   "example_multiline",
				Value: "foo\nbar\nbaz",
			},
		},
	},
}

// HasSopsTopLevelKey returns true if the given branch has a top-level key called "sops".
func HasSopsTopLevelKey(branch sops.TreeBranch) bool {
	for _, b := range branch {
		if b.Key == SopsMetadataKey {
			return true
		}
	}
	return false
}

// IsComplexValue returns true if the given value is an array or dictionary/hash.
func IsComplexValue(v interface{}) bool {
	switch v.(type) {
	case []interface{}:
		return true
	case sops.TreeBranch:
		return true
	}
	return false
}

// ValToString converts a simple value to a string.
// It does not handle complex values (arrays and mappings).
func ValToString(v interface{}) string {
	switch v := v.(type) {
	case float64:
		result := strconv.FormatFloat(v, 'G', -1, 64)
		// If the result can be confused with an integer, make sure we have at least one decimal digit
		if !strings.ContainsRune(result, '.') && !strings.ContainsRune(result, 'E') {
			result = strconv.FormatFloat(v, 'f', 1, 64)
		}
		return result
	case bool:
		return strconv.FormatBool(v)
	case time.Time:
		return v.Format(time.RFC3339)
	case fmt.Stringer:
		return v.String()
	default:
		return fmt.Sprintf("%v", v)
	}
}
