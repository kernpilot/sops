package stores

import (
	"errors"
	"testing"
	"time"

	"github.com/getsops/sops/v3"
	"github.com/getsops/sops/v3/age"
	"github.com/getsops/sops/v3/keys"
	"github.com/stretchr/testify/assert"
)

// This age-only build carries the age key type only. Upstream's version of
// this test exercises every key type; the cases below keep the same shape
// (broken input, minimal, one crypt rule each, everything flat, everything in
// key_groups) with age keys, and add the rejection of the removed types.

func item(key string, value interface{}) sops.TreeItem {
	return sops.TreeItem{Key: key, Value: value}
}

func sopsMeta(items ...sops.TreeItem) sops.TreeBranch {
	return sops.TreeBranch{item("sops", sops.TreeBranch(items))}
}

func ageEntry(recipient, enc string) sops.TreeBranch {
	return sops.TreeBranch{item("recipient", recipient), item("enc", enc)}
}

func TestExtractMetadata(t *testing.T) {
	var (
		lastModified = item("lastmodified", "2025-03-23T10:20:30Z")
		modifiedAt   = time.Unix(1742725230, 0).UTC()
		oneAge       = item("age", []interface{}{ageEntry("age recipient", "ABCD")})
		oneAgeGroup  = []sops.KeyGroup{{&age.MasterKey{Recipient: "age recipient", EncryptedKey: "ABCD"}}}

		broken1 = sops.TreeBranch{item("foo", "bar")}
		broken2 = sops.TreeBranch{item("sops", "foo")}
		empty   = sops.TreeBranch{item("sops", sops.TreeBranch{})}

		minimal1 = sopsMeta(item("LastModified", "2025-03-23T10:20:30Z"))
		minimal2 = sopsMeta(lastModified, oneAge)

		multiple = sopsMeta(lastModified, oneAge,
			item("unencrypted_suffix", "foo"),
			item("encrypted_suffix", "bar"),
		)

		completeKeyGroup = sops.TreeBranch{
			item("age", []interface{}{
				ageEntry("age recipient (inner)", "ABCD age (inner)"),
				ageEntry("age recipient (second)", "ABCD age (second)"),
			}),
		}

		everything1 = sopsMeta(
			item("shamir_threshold", 2),
			lastModified,
			item("mac", "asdf"),
			item("encrypted_comment_regex", "bazbam"),
			item("mac_only_encrypted", true),
			item("version", "barbaz"),
			item("age", []interface{}{
				ageEntry("age recipient", "ABCD age"),
			}),
		)
		everything2 = sopsMeta(
			item("shamir_threshold", 2),
			lastModified,
			item("mac", "asdf"),
			item("encrypted_comment_regex", "bazbam"),
			item("mac_only_encrypted", true),
			item("version", "barbaz"),
			item("key_groups", []interface{}{
				completeKeyGroup,
				sops.TreeBranch{item("age", []interface{}{ageEntry("age recipient (third)", "ABCD age (third)")})},
			}),
		)
	)

	branches, metadata, err := ExtractMetadata([]sops.TreeBranch{broken1}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.NotNil(t, err)
	assert.Equal(t, sops.MetadataNotFound, err)
	assert.Nil(t, branches)
	assert.Equal(t, sops.Metadata{}, metadata)

	branches, metadata, err = ExtractMetadata([]sops.TreeBranch{broken2}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.NotNil(t, err)
	assert.Equal(t, "Found sops entry that is not a mapping", err.Error())
	assert.Nil(t, branches)
	assert.Equal(t, sops.Metadata{}, metadata)

	branches, metadata, err = ExtractMetadata([]sops.TreeBranch{empty}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.NotNil(t, err)
	assert.Equal(t, "parsing time \"\" as \"2006-01-02T15:04:05Z07:00\": cannot parse \"\" as \"2006\"", err.Error())
	assert.Nil(t, branches)
	assert.Equal(t, sops.Metadata{}, metadata)

	branches, metadata, err = ExtractMetadata([]sops.TreeBranch{minimal1}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.NotNil(t, err)
	assert.Equal(t, "No keys found in file", err.Error())
	assert.Nil(t, branches)
	assert.Equal(t, sops.Metadata{}, metadata)

	branches, metadata, err = ExtractMetadata([]sops.TreeBranch{minimal2}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.Nil(t, err)
	assert.Equal(t, sops.Metadata{
		LastModified:      modifiedAt,
		UnencryptedSuffix: "_unencrypted",
		KeyGroups:         oneAgeGroup,
	}, metadata)

	branches, metadata, err = ExtractMetadata([]sops.TreeBranch{multiple}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.NotNil(t, err)
	assert.Equal(t, "Cannot use more than one of encrypted_suffix, unencrypted_suffix, encrypted_regex, unencrypted_regex, encrypted_comment_regex, or unencrypted_comment_regex in the same file", err.Error())
	assert.Nil(t, branches)
	assert.Equal(t, sops.Metadata{}, metadata)

	// One crypt rule at a time.
	for _, tc := range []struct {
		key      string
		expected sops.Metadata
	}{
		{"unencrypted_suffix", sops.Metadata{UnencryptedSuffix: "foo"}},
		{"encrypted_suffix", sops.Metadata{EncryptedSuffix: "foo"}},
		{"unencrypted_regex", sops.Metadata{UnencryptedRegex: "foo"}},
		{"encrypted_regex", sops.Metadata{EncryptedRegex: "foo"}},
		{"unencrypted_comment_regex", sops.Metadata{UnencryptedCommentRegex: "foo"}},
		{"encrypted_comment_regex", sops.Metadata{EncryptedCommentRegex: "foo"}},
	} {
		single := sopsMeta(lastModified, oneAge, item(tc.key, "foo"))
		_, metadata, err := ExtractMetadata([]sops.TreeBranch{single}, MetadataOpts{Flatten: MetadataFlattenNone})
		assert.Nil(t, err, tc.key)
		tc.expected.LastModified = modifiedAt
		tc.expected.KeyGroups = oneAgeGroup
		assert.Equal(t, tc.expected, metadata, tc.key)
	}

	branches, metadata, err = ExtractMetadata([]sops.TreeBranch{everything1}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.Nil(t, err)
	assert.Equal(t, sops.Metadata{
		ShamirThreshold:           2,
		LastModified:              modifiedAt,
		MessageAuthenticationCode: "asdf",
		EncryptedCommentRegex:     "bazbam",
		MACOnlyEncrypted:          true,
		Version:                   "barbaz",
		KeyGroups: []sops.KeyGroup{
			{
				&age.MasterKey{
					Recipient:    "age recipient",
					EncryptedKey: "ABCD age",
				},
			},
		},
	}, metadata)

	branches, metadata, err = ExtractMetadata([]sops.TreeBranch{everything2}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.Nil(t, err)
	assert.Equal(t, sops.Metadata{
		ShamirThreshold:           2,
		LastModified:              modifiedAt,
		MessageAuthenticationCode: "asdf",
		EncryptedCommentRegex:     "bazbam",
		MACOnlyEncrypted:          true,
		Version:                   "barbaz",
		KeyGroups: []sops.KeyGroup{
			{
				&age.MasterKey{
					Recipient:    "age recipient (inner)",
					EncryptedKey: "ABCD age (inner)",
				},
				&age.MasterKey{
					Recipient:    "age recipient (second)",
					EncryptedKey: "ABCD age (second)",
				},
			},
			{
				&age.MasterKey{
					Recipient:    "age recipient (third)",
					EncryptedKey: "ABCD age (third)",
				},
			},
		},
	}, metadata)
}

// TestExtractMetadataRejectsUnsupportedKeyTypes covers the file-format
// fields of the key types this build does not carry. A file that names one
// of them fails with keys.UnsupportedKeyTypeError, never with a nil
// dereference and never by reading fewer recipients than it declares.
func TestExtractMetadataRejectsUnsupportedKeyTypes(t *testing.T) {
	lastModified := item("lastmodified", "2025-03-23T10:20:30Z")
	ageKey := item("age", []interface{}{ageEntry("age recipient", "ABCD")})
	entry := func(fields ...sops.TreeItem) []interface{} {
		return []interface{}{sops.TreeBranch(fields)}
	}
	unsupported := map[string][]interface{}{
		"kms":      entry(item("arn", "AWS KMS ARN"), item("enc", "ABCD"), item("created_at", "2025-03-23T10:20:29Z")),
		"gcp_kms":  entry(item("resource_id", "GCP KMS resource ID"), item("enc", "ABCD"), item("created_at", "2025-03-23T10:20:29Z")),
		"hckms":    entry(item("key_id", "HC KMS:key ID"), item("enc", "ABCD"), item("created_at", "2025-03-23T10:20:29Z")),
		"azure_kv": entry(item("vault_url", "AZKV vault URL"), item("name", "AZKV name"), item("version", "AZKV version"), item("enc", "ABCD"), item("created_at", "2025-03-23T10:20:29Z")),
		"hc_vault": entry(item("vault_address", "HC Vault address"), item("engine_path", "HC Vault engine path"), item("key_name", "HC Vault key name"), item("enc", "ABCD"), item("created_at", "2025-03-23T10:20:29Z")),
		"pgp":      entry(item("fp", "PGP fingerprint"), item("enc", "ABCD"), item("created_at", "2025-03-23T10:20:29Z")),
	}

	for keyType, value := range unsupported {
		t.Run("flat/"+keyType, func(t *testing.T) {
			flat := sopsMeta(lastModified, ageKey, item(keyType, value))
			branches, metadata, err := ExtractMetadata([]sops.TreeBranch{flat}, MetadataOpts{Flatten: MetadataFlattenNone})
			var unsupportedErr *keys.UnsupportedKeyTypeError
			if assert.True(t, errors.As(err, &unsupportedErr), "got %v", err) {
				assert.Equal(t, keyType, unsupportedErr.KeyType)
				assert.Equal(t, "unsupported key type "+keyType+" (age-only build)", err.Error())
			}
			assert.Nil(t, branches)
			assert.Equal(t, sops.Metadata{}, metadata)
		})

		t.Run("key_groups/"+keyType, func(t *testing.T) {
			grouped := sopsMeta(lastModified, item("key_groups", []interface{}{
				sops.TreeBranch{ageKey},
				sops.TreeBranch{ageKey, item(keyType, value)},
			}))
			branches, metadata, err := ExtractMetadata([]sops.TreeBranch{grouped}, MetadataOpts{Flatten: MetadataFlattenNone})
			var unsupportedErr *keys.UnsupportedKeyTypeError
			if assert.True(t, errors.As(err, &unsupportedErr), "got %v", err) {
				assert.Equal(t, keyType, unsupportedErr.KeyType)
			}
			assert.Nil(t, branches)
			assert.Equal(t, sops.Metadata{}, metadata)
		})
	}

	// A removed key type alone (no age key) is rejected the same way, not
	// reported as "No keys found in file".
	only := sopsMeta(lastModified, item("pgp", unsupported["pgp"]))
	_, _, err := ExtractMetadata([]sops.TreeBranch{only}, MetadataOpts{Flatten: MetadataFlattenNone})
	assert.EqualError(t, err, "unsupported key type pgp (age-only build)")
}

func TestSerializeMetadata(t *testing.T) {
	tree := sops.Tree{
		Branches: sops.TreeBranches{sops.TreeBranch{}},
		Metadata: sops.Metadata{
			LastModified: time.Unix(0, 0).UTC(),
			Version:      "3.0.0",
			KeyGroups: []sops.KeyGroup{
				{
					&age.MasterKey{
						Recipient:    "age recipient",
						EncryptedKey: "ABCD",
					},
				},
			},
		},
	}
	branches, err := SerializeMetadata(tree, MetadataOpts{Flatten: MetadataFlattenFull})
	assert.Nil(t, err)
	flattened := map[string]interface{}{}
	for _, item := range branches[0] {
		flattened[item.Key.(string)] = item.Value
	}
	assert.Equal(t, "age recipient", flattened["sops_age__list_0__map_recipient"])
	assert.Equal(t, "ABCD", flattened["sops_age__list_0__map_enc"])
	// The fields of the removed key types are never written.
	for key := range flattened {
		for _, removed := range []string{"sops_kms", "sops_gcp_kms", "sops_hckms", "sops_azure_kv", "sops_hc_vault", "sops_pgp"} {
			assert.NotContains(t, key, removed)
		}
	}

	// And the flattened form reads back to the same metadata.
	_, metadata, err := ExtractMetadata(branches, MetadataOpts{Flatten: MetadataFlattenFull})
	assert.Nil(t, err)
	expected := tree.Metadata
	expected.UnencryptedSuffix = sops.DefaultUnencryptedSuffix
	assert.Equal(t, expected, metadata)
}
