package config

import (
	"errors"
	"fmt"
	"os"
	"path"
	"testing"

	"github.com/getsops/sops/v3/keys"
	"github.com/stretchr/testify/assert"
)

// This age-only build reads age recipients only. Upstream's version of this
// test uses KMS, PGP, GCP KMS, Azure Key Vault and Vault fixtures; the cases
// below keep the same rule-matching shapes with age recipients and add the
// rejection of the removed key types and the removed destination rules.

const (
	r1 = "age160f88ssyn0gep9mm4nrmcsw6wu2ll8mjdr3k886lh02d9zlfacaqlquhvy"
	r2 = "age14flnm6lv6hksqa85002sd4x2th6uvgyaurtj7h044a9qypeedp8sygdzxu"
	r3 = "age1j3pu4z4nh9jdw7yrtt65zn0za8akpcpkt4gyslnx4f5wa9vmccwqy9e50f"
	r4 = "age1pduj9v5x53s4sqhw5jpnvlfaknk2ycqjdrc2yxy9rjct7w2zt4aqj78nrv"
	r5 = "age1tu87phclt5qeex37xh59n2345mxwuqgh497f8t8wl5s8stxlusxsv7mpl8"
	r6 = "age179r4wqse47jqlnr06ppenz4zezxzpac2sh5gd6zhpz0kaxpma5ysn7ur4f"
	r7 = "age1hpfdnr3fvpqrxma2dj496jk5uzw5djegvfr5jt59dr3868tgmplqq3wqd5"
)

type mockFS struct {
	stat func(string) (os.FileInfo, error)
}

func (fs mockFS) Stat(name string) (os.FileInfo, error) {
	return fs.stat(name)
}

func TestFindConfigFileRecursive(t *testing.T) {
	expectedPath := path.Clean("./../../.sops.yaml")
	fs = mockFS{stat: func(name string) (os.FileInfo, error) {
		if name == expectedPath {
			return nil, nil
		}
		return nil, &os.PathError{}
	}}
	filepath, err := FindConfigFile(".")
	assert.Nil(t, err)
	assert.Equal(t, expectedPath, filepath)
}

func TestFindConfigFileCurrentDir(t *testing.T) {
	expectedPath := path.Clean(".sops.yaml")
	fs = mockFS{stat: func(name string) (os.FileInfo, error) {
		if name == expectedPath {
			return nil, nil
		}
		return nil, &os.PathError{}
	}}
	filepath, err := FindConfigFile(".")
	assert.Nil(t, err)
	assert.Equal(t, expectedPath, filepath)
}

var sampleConfig = []byte(`
creation_rules:
  - path_regex: foobar*
    age: ` + r1 + `
  - path_regex: ""
    age: ` + r2 + `
`)

var sampleConfigWithPath = []byte(`
creation_rules:
  - path_regex: foo/bar*
    age: ` + r1 + `
  - path_regex: somefilename.yml
    age: ` + r3 + `
  - path_regex: ""
    age: ` + r2 + `
`)

var sampleConfigWithAmbiguousPath = []byte(`
creation_rules:
  - path_regex: foo/*
    age: ` + r1 + `
`)

var sampleConfigWithGroups = []byte(`
creation_rules:
  - path_regex: foobar*
    age: ` + r1 + `
  - path_regex: ""
    key_groups:
    - age:
      - ` + r2 + `
      - ` + r3 + `
    - age:
      - ` + r4 + `
`)

var sampleConfigWithMergeType = []byte(`
creation_rules:
  - path_regex: ""
    key_groups:
    # key00
    - age:
      - ` + r1 + `
    - merge:
      - merge:
        - age:
          # key01
          - ` + r2 + `
          # key02
          - ` + r3 + `
        - age:
          # key03
          - ` + r4 + `
        age:
        # key04
        - ` + r5 + `
        # duplicate of key01
        - ` + r2 + `
      - age:
        # key05
        - ` + r7 + `
      age:
      # key06
      - ` + r6 + `
      # duplicate of key04
      - ` + r5 + `
`)

var sampleConfigWithSuffixParameters = []byte(`
creation_rules:
  - path_regex: foobar*
    age: ` + r1 + `
    unencrypted_suffix: _unencrypted
  - path_regex: bar?foo$
    encrypted_suffix: _enc
    key_groups:
      - age:
        - ` + r2 + `
    `)

var sampleConfigWithEncryptedRegexParameters = []byte(`
creation_rules:
  - path_regex: barbar*
    age: ` + r1 + `
    encrypted_regex: "^enc:"
    `)

var sampleConfigWithUnencryptedRegexParameters = []byte(`
creation_rules:
  - path_regex: barbar*
    age: ` + r1 + `
    unencrypted_regex: "^dec:"
    `)

var sampleConfigWithMACOnlyEncrypted = []byte(`
creation_rules:
  - path_regex: barbar*
    age: ` + r1 + `
    mac_only_encrypted: true
    `)

var sampleConfigWithEncryptedCommentRegexParameters = []byte(`
creation_rules:
  - path_regex: barbar*
    age: ` + r1 + `
    encrypted_comment_regex: "sops:enc"
    `)

var sampleConfigWithUnencryptedCommentRegexParameters = []byte(`
creation_rules:
  - path_regex: barbar*
    age: ` + r1 + `
    unencrypted_comment_regex: "sops:dec"
    `)

var sampleConfigWithInvalidParameters = []byte(`
creation_rules:
  - path_regex: foobar*
    age: ` + r1 + `
    unencrypted_suffix: _unencrypted
    encrypted_suffix: _enc
    `)

var sampleConfigWithNoMatchingRules = []byte(`
creation_rules:
  - path_regex: notexisting
    age: ` + r1 + `
`)

var sampleEmptyConfig = []byte(``)

var sampleConfigWithEmptyCreationRules = []byte(`
creation_rules:
`)

// destination_rules belong to upstream's publish command, which this build
// does not carry. They are not parsed; a config that has only them behaves
// like an empty config.
var sampleConfigWithOnlyDestinationRules = []byte(`
destination_rules:
  - path_regex: ""
    s3_bucket: "foobar"
    s3_prefix: "test/"
    recreation_rule:
      pgp: newpgp
`)

var sampleConfigWithInvalidComplicatedRegexp = []byte(`
creation_rules:
  - path_regex: "[ ]\\K(?<!\\d )(?="
    age: ` + r1 + `
`)

var sampleConfigWithComplicatedRegexp = []byte(`
creation_rules:
  - path_regex: "stage/dev/feature-.*"
    age: ` + r2 + `
  - path_regex: "stage/dev/.*"
    age: ` + r3 + `
  - path_regex: "stage/staging/.*"
    age: ` + r4 + `
  - path_regex: "stage/.*/.*"
    age: ` + r1 + `
`)

func parseConfigFile(confBytes []byte, t *testing.T) *configFile {
	conf := &configFile{}
	err := conf.load(confBytes)
	assert.Nil(t, err)
	return conf
}

func TestLoadConfigFile(t *testing.T) {
	expected := configFile{
		CreationRules: []creationRule{
			{
				PathRegex: "foobar*",
				Age:       r1,
			},
			{
				PathRegex: "",
				Age:       r2,
			},
		},
	}

	conf := configFile{}
	err := conf.load(sampleConfig)
	assert.Nil(t, err)
	assert.Equal(t, expected, conf)
}

func TestLoadConfigFileWithGroups(t *testing.T) {
	expected := configFile{
		CreationRules: []creationRule{
			{
				PathRegex: "foobar*",
				Age:       r1,
			},
			{
				PathRegex: "",
				KeyGroups: []keyGroup{
					{
						Age: []string{r2, r3},
					},
					{
						Age: []string{r4},
					},
				},
			},
		},
	}

	conf := configFile{}
	err := conf.load(sampleConfigWithGroups)
	assert.Nil(t, err)
	assert.Equal(t, expected, conf)
}

func id(key keys.MasterKey) string {
	return fmt.Sprintf("%s: %s", key.TypeToIdentifier(), key.ToString())
}

func ids(keys []keys.MasterKey) []string {
	result := make([]string, 0, len(keys))
	for _, key := range keys {
		result = append(result, id(key))
	}
	return result
}

func TestLoadConfigFileWithMerge(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithMergeType, t), "/conf/path", "whatever", nil)
	assert.Nil(t, err)
	assert.Equal(t, 2, len(conf.KeyGroups))
	assert.Equal(t, []string{
		"age: " + r1, // key00
	}, ids(conf.KeyGroups[0]))
	assert.Equal(t, []string{
		"age: " + r2, // key01
		"age: " + r3, // key02
		"age: " + r4, // key03
		"age: " + r5, // key04
		"age: " + r7, // key05
		"age: " + r6, // key06
	}, ids(conf.KeyGroups[1]))
}

func TestLoadConfigFileWithNoMatchingRules(t *testing.T) {
	_, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithNoMatchingRules, t), "/conf/path", "foobar2000", nil)
	assert.NotNil(t, err)
}

func TestLoadConfigFileWithInvalidComplicatedRegexp(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithInvalidComplicatedRegexp, t), "/conf/path", "stage/prod/api.yml", nil)
	assert.Equal(t, "can not compile regexp: error parsing regexp: invalid escape sequence: `\\K`", err.Error())
	assert.Nil(t, conf)
}

func TestLoadConfigFileWithComplicatedRegexp(t *testing.T) {
	for filePath, k := range map[string]string{
		"stage/prod/api.yml":        r1,
		"stage/dev/feature-foo.yml": r2,
		"stage/dev/api.yml":         r3,
	} {
		conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithComplicatedRegexp, t), "/conf/path", filePath, nil)
		assert.Nil(t, err)
		assert.Equal(t, k, conf.KeyGroups[0][0].ToString())
	}
}

func TestLoadEmptyConfigFile(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleEmptyConfig, t), "/conf/path", "foobar2000", nil)
	assert.Nil(t, conf)
	assert.Nil(t, err)
}

func TestLoadConfigFileWithEmptyCreationRules(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithEmptyCreationRules, t), "/conf/path", "foobar2000", nil)
	assert.Nil(t, conf)
	assert.Nil(t, err)
}

func TestLoadConfigFileWithOnlyDestinationRules(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithOnlyDestinationRules, t), "/conf/path", "foobar2000", nil)
	assert.Nil(t, conf)
	assert.Nil(t, err)
}

func TestKeyGroupsForFile(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfig, t), "/conf/path", "foobar2000", nil)
	assert.Nil(t, err)
	assert.Equal(t, r1, conf.KeyGroups[0][0].ToString())
	conf, err = parseCreationRuleForFile(parseConfigFile(sampleConfig, t), "/conf/path", "whatever", nil)
	assert.Nil(t, err)
	assert.Equal(t, r2, conf.KeyGroups[0][0].ToString())
}

func TestKeyGroupsForFileWithPath(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithPath, t), "/conf/path", "foo/bar2000", nil)
	assert.Nil(t, err)
	assert.Equal(t, r1, conf.KeyGroups[0][0].ToString())
	conf, err = parseCreationRuleForFile(parseConfigFile(sampleConfigWithPath, t), "/conf/path", "somefilename.yml", nil)
	assert.Nil(t, err)
	assert.Equal(t, r3, conf.KeyGroups[0][0].ToString())
	conf, err = parseCreationRuleForFile(parseConfigFile(sampleConfig, t), "/conf/path", "whatever", nil)
	assert.Nil(t, err)
	assert.Equal(t, r2, conf.KeyGroups[0][0].ToString())
}

func TestKeyGroupsForFileWithGroups(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithGroups, t), "/conf/path", "whatever", nil)
	assert.Nil(t, err)
	assert.Equal(t, r2, conf.KeyGroups[0][0].ToString())
	assert.Equal(t, r3, conf.KeyGroups[0][1].ToString())
	assert.Equal(t, r4, conf.KeyGroups[1][0].ToString())
}

func TestLoadConfigFileWithUnencryptedSuffix(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithSuffixParameters, t), "/conf/path", "foobar", nil)
	assert.Nil(t, err)
	assert.Equal(t, "_unencrypted", conf.UnencryptedSuffix)
}

func TestLoadConfigFileWithEncryptedSuffix(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithSuffixParameters, t), "/conf/path", "barfoo", nil)
	assert.Nil(t, err)
	assert.Equal(t, "_enc", conf.EncryptedSuffix)
}

func TestLoadConfigFileWithUnencryptedRegex(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithUnencryptedRegexParameters, t), "/conf/path", "barbar", nil)
	assert.Equal(t, nil, err)
	assert.Equal(t, "^dec:", conf.UnencryptedRegex)
}

func TestLoadConfigFileWithEncryptedRegex(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithEncryptedRegexParameters, t), "/conf/path", "barbar", nil)
	assert.Equal(t, nil, err)
	assert.Equal(t, "^enc:", conf.EncryptedRegex)
}

func TestLoadConfigFileWithMACOnlyEncrypted(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithMACOnlyEncrypted, t), "/conf/path", "barbar", nil)
	assert.Equal(t, nil, err)
	assert.Equal(t, true, conf.MACOnlyEncrypted)
}

func TestLoadConfigFileWithUnencryptedCommentRegex(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithUnencryptedCommentRegexParameters, t), "/conf/path", "barbar", nil)
	assert.Equal(t, nil, err)
	assert.Equal(t, "sops:dec", conf.UnencryptedCommentRegex)
}

func TestLoadConfigFileWithEncryptedCommentRegex(t *testing.T) {
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithEncryptedCommentRegexParameters, t), "/conf/path", "barbar", nil)
	assert.Equal(t, nil, err)
	assert.Equal(t, "sops:enc", conf.EncryptedCommentRegex)
}

func TestLoadConfigFileWithInvalidParameters(t *testing.T) {
	_, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithInvalidParameters, t), "/conf/path", "foobar", nil)
	assert.NotNil(t, err)
}

func TestLoadConfigFileWithAmbiguousPath(t *testing.T) {
	config := parseConfigFile(sampleConfigWithAmbiguousPath, t)
	_, err := parseCreationRuleForFile(config, "/foo/config", "/foo/foo/bar", nil)
	assert.Nil(t, err)
	_, err = parseCreationRuleForFile(config, "/foo/config", "/foo/fuu/bar", nil)
	assert.NotNil(t, err)
}

func TestCreationRuleNativeKeyLists(t *testing.T) {
	var sampleConfigWithNativeKeyLists = []byte(`
creation_rules:
  - path_regex: native_list*
    age:
      - "` + r1 + `"  # name@email.com
      - "` + r2 + `"  # server_XYZ
`)
	conf, err := parseCreationRuleForFile(parseConfigFile(sampleConfigWithNativeKeyLists, t), "/conf/path", "native_list_test", nil)
	assert.Nil(t, err)
	if conf == nil {
		t.Fatal("Expected configuration but got nil")
	}

	assert.True(t, len(conf.KeyGroups) == 1)
	assert.True(t, len(conf.KeyGroups[0]) == 2)

	keyTypeCounts := make(map[string]int)
	for _, key := range conf.KeyGroups[0] {
		keyTypeCounts[key.TypeToIdentifier()]++
	}

	assert.Equal(t, 2, keyTypeCounts["age"])
}

// TestCreationRuleRejectsUnsupportedKeyTypes covers the key fields of a
// creation rule this build does not carry. A rule that names one of them
// fails with keys.UnsupportedKeyTypeError; it is never read with fewer
// recipients than it declares.
func TestCreationRuleRejectsUnsupportedKeyTypes(t *testing.T) {
	assertUnsupported := func(t *testing.T, confBytes []byte, keyType string) {
		t.Helper()
		conf, err := parseCreationRuleForFile(parseConfigFile(confBytes, t), "/conf/path", "secrets.yaml", nil)
		var unsupported *keys.UnsupportedKeyTypeError
		if assert.True(t, errors.As(err, &unsupported), "got %v", err) {
			assert.Equal(t, keyType, unsupported.KeyType)
			assert.Equal(t, "unsupported key type "+keyType+" (age-only build)", err.Error())
		}
		assert.Nil(t, conf)
	}

	for keyType, value := range map[string]string{
		"pgp":                  `"85D77543B3D624B63CEA9E6DBC17301B491B3F21"`,
		"kms":                  `"arn:aws:kms:us-east-1:123456789012:key/12345678-1234-1234-1234-123456789012"`,
		"gcp_kms":              `"projects/test-project/locations/global/keyRings/test-ring/cryptoKeys/test-key"`,
		"hckms":                `["tr-west-1:test-key-1"]`,
		"azure_keyvault":       `"https://foo.vault.azure.net/keys/foo-key/fooversion"`,
		"hc_vault_transit_uri": `"https://vault.example.com:8200/v1/transit/keys/key1"`,
	} {
		t.Run("flat/"+keyType, func(t *testing.T) {
			// Alongside an age recipient: the rule is still rejected.
			assertUnsupported(t, []byte(`
creation_rules:
  - path_regex: ""
    age: `+r1+`
    `+keyType+`: `+value+`
`), keyType)
			// Alone: rejected with the same error, not read as "no keys".
			assertUnsupported(t, []byte(`
creation_rules:
  - path_regex: ""
    `+keyType+`: `+value+`
`), keyType)
		})
	}

	for keyType, value := range map[string]string{
		"pgp":            `["85D77543B3D624B63CEA9E6DBC17301B491B3F21"]`,
		"kms":            `[{arn: "arn:aws:kms:us-east-1:123456789012:key/1234", aws_profile: bar}]`,
		"gcp_kms":        `[{resource_id: foo}]`,
		"hckms":          `[{key_id: "tr-west-1:test-key-1"}]`,
		"azure_keyvault": `[{vaultUrl: "https://foo.vault.azure.net", key: foo-key, version: fooversion}]`,
		"hc_vault":       `["https://foo.vault:8200/v1/foo/keys/foo-key"]`,
	} {
		t.Run("key_groups/"+keyType, func(t *testing.T) {
			assertUnsupported(t, []byte(`
creation_rules:
  - path_regex: ""
    key_groups:
    - age: ["`+r1+`"]
    - age: ["`+r2+`"]
      `+keyType+`: `+value+`
`), keyType)
		})
		t.Run("merge/"+keyType, func(t *testing.T) {
			assertUnsupported(t, []byte(`
creation_rules:
  - path_regex: ""
    key_groups:
    - merge:
      - age: ["`+r1+`"]
      - `+keyType+`: `+value+`
      age: ["`+r2+`"]
`), keyType)
		})
	}

	// A rule that does not match the file is not inspected: the error stays
	// scoped to the rule the file selects.
	conf, err := parseCreationRuleForFile(parseConfigFile([]byte(`
creation_rules:
  - path_regex: other.*
    kms: "arn:aws:kms:us-east-1:123456789012:key/1234"
  - path_regex: ""
    age: `+r1+`
`), t), "/conf/path", "secrets.yaml", nil)
	assert.Nil(t, err)
	assert.Equal(t, r1, conf.KeyGroups[0][0].ToString())
}
