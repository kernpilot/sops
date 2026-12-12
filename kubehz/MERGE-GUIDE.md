# Merge guide: the age-only fork of sops

Read this before you merge an upstream tag into this repository. It is
written for whoever does the merge, and it assumes no memory of why the
fork exists.

## What this fork is

`github.com/kernpilot/sops` is a GitHub fork of `github.com/getsops/sops`.
The branch `kubehz/age-only` is upstream tag `v3.13.3` with every key
backend except age removed. The module path in `go.mod` is unchanged:
`github.com/getsops/sops/v3`. Consumers point at this fork with a `replace`
directive, so the import paths in their code stay upstream's.

`main` is upstream's `main`. Do not push to it. All fork work happens on
`kubehz/age-only`. The default branch of the repository must be
`kubehz/age-only`: GitHub starts the schedule of the sync job (below) from
the default branch only, and Dependabot reads the dependency graph of the
default branch.

## Why

lok8s links sops as a library for `lo secrets` (age recipients only). The
upstream module pulls the AWS, GCP, Azure, HuaweiCloud and Vault SDKs,
gRPC, Protocol Buffers and their transitive graph into every binary that
imports it. Measured on lok8s: about 15 to 18 MB of a 48 MB `lo` binary,
and 468 of 1029 dependency packages. None of that code runs in lok8s.

The fork keeps the file format and the MAC code byte for byte. Files
encrypted by this fork decrypt with the upstream CLI, and the reverse holds
for files that carry age recipients only.

## What was deleted

Directories, relative to the repository root:

| Path | What it was |
|---|---|
| `kms/` | AWS KMS backend |
| `gcpkms/` | GCP KMS backend |
| `azkv/` | Azure Key Vault backend |
| `hckms/` | HuaweiCloud KMS backend |
| `hcvault/` | HashiCorp Vault transit backend |
| `pgp/` | PGP backend (gpg agent, go-crypto) |
| `publish/` | the `sops publish` destinations (S3, GCS, Vault) |
| `audit/` | the PostgreSQL audit log (`lib/pq`) |
| `cmd/sops/*.go`, `cmd/sops/subcommand/` | the CLI. `cmd/sops/common`, `cmd/sops/formats` and `cmd/sops/codes` stay because `decrypt` needs them |
| `stores/dotenv/`, `stores/ini/` | the two stores lok8s does not read |
| `keyservice/keyservice.proto`, `keyservice/*.pb.go` | the gRPC key service transport |
| `functional-tests/`, `rust-toolchain.toml` | the Rust tests that drive the CLI |
| `.github/workflows/*` (not the `kubehz-*` files) | upstream's CI and release workflows |

Edits inside packages that stay:

| File | Change |
|---|---|
| `sops.go` | `DefaultDecryptionOrder` lists age only. The `audit` and `pgp` imports and the two `audit.SubmitEvent` calls are gone. |
| `keys/unsupported.go` | New. `UnsupportedKeyTypeError` is the one error every trim below returns. |
| `keyservice/types.go` | New. Plain Go structs with the field names of the generated code: `Key`, `Key_AgeKey`, `AgeKey`, `EncryptRequest`, `EncryptResponse`, `DecryptRequest`, `DecryptResponse`, `KeyServiceClient`, `KeyServiceServer`. Plus `Key_UnsupportedKey`. The `...grpc.CallOption` variadic is gone from the client interface. |
| `keyservice/server.go` | Only the age case remains. Any other key type returns `UnsupportedKeyTypeError`. gRPC status errors became plain errors. |
| `keyservice/keyservice.go` | `KeyFromMasterKey` maps age; every other `keys.MasterKey` becomes `Key_UnsupportedKey` instead of a panic. |
| `stores/stores.go` | The `metadata` and `keygroup` structs keep the file-format fields `kms`, `gcp_kms`, `hckms`, `azure_kv`, `hc_vault` and `pgp`, typed as opaque maps. `internalKeygroups` rejects a non-empty one with `UnsupportedKeyTypeError`. They are never written. |
| `config/config.go` | `keyGroup` keeps upstream's field names typed as `[]interface{}`; `creationRule` is unchanged. A matched rule that names a removed key type is rejected with `UnsupportedKeyTypeError` (`unsupportedKeyGroupType`, `unsupportedCreationRuleType`). The `invalid %s key configuration` messages from `getKeysWithValidation` keep upstream's labels (`pgp`, `kms`, `gcpkms`, `azure_keyvault`, `vault`): the table in `unsupportedCreationRuleType` carries that label next to the field name the rejection error reports. `destination_rules`, `Config.Destination`, `Config.OmitExtensions`, `LoadDestinationRuleForFile` and the `Dotenv`/`INI` store configs are gone. |
| `cmd/sops/common/common.go` | The dotenv and INI store constructors, the AWS KMS encryption-context bug fix, the key diff printer and the `urfave/cli` dependency are gone. `NewExitError` returns a local `ExitError` with the same `Error()` and `ExitCode()` methods. |
| `cmd/sops/formats/formats.go` | `Dotenv` and `Ini` are gone from the `Format` enum. A `.env` or `.ini` path falls back to `Binary`. |
| `cmd/sops/formats/formats_test.go` | The `Dotenv` and `Ini` assertions now expect `Binary`; the explicit-format override case uses `json` instead of `ini`. |
| `decrypt/decrypt.go` | Comment only: the doc of `Data` lists `json`, `yaml` and `binary` as the format strings. No code change. |
| `version/version.go` | `PrintVersion` (the `urfave/cli` command) is gone. `Version` and `AIsNewerThanB` stay. |
| `README.rst` | A note at the top says what this fork is and points here. The rest of the file is upstream's. |

Upstream's workflows are removed because GitHub runs them when Actions is
on: `release.yml` would start on each `v*-age.*` tag, and `codeql.yml` and
`docs.yml` have a schedule. They build and test the upstream CLI, which the
fork does not have. The workflows of the fork are named `kubehz-*`.

Kept untouched on purpose: `Makefile`, `.goreleaser.yaml`,
`.github/dependabot.yaml` and `docs/`. They still describe the upstream CLI
and its release. Taking upstream's side for them in a merge is always
correct.

Tests: `config/config_test.go` and `stores/metadata_test.go` were rewritten
with age fixtures because every upstream fixture used KMS or PGP. They keep
upstream's cases and add the rejection of each removed key type.
`sops_test.go` lost `TestSortKeyGroupIndices` (it ordered pgp and vault
keys). `keyservice/server_test.go` tests the rejection instead of the KMS
context conversion.

## The behaviour contract

1. A file that carries a `kms`, `gcp_kms`, `hckms`, `azure_kv`,
   `hc_vault` or `pgp` recipient fails with
   `unsupported key type <x> (age-only build)`. It never decrypts with a
   subset of its recipients and it never dereferences nil.
2. A `.sops.yaml` creation rule that matches the file and names one of
   those key types fails with the same error. Rules that do not match are
   not inspected.
3. `age` files and rules behave as in upstream.

`go test ./...` proves all three (`TestExtractMetadataRejectsUnsupportedKeyTypes`,
`TestCreationRuleRejectsUnsupportedKeyTypes`, `TestServerRejectsUnsupportedKeyType`).

## How to merge a new upstream tag

Work on `kubehz/age-only`. Use a merge commit, never a rebase, so the
history keeps the upstream tag reachable and the next merge is a
three-way merge with a real base.

```bash
git fetch upstream --tags                  # getsops/sops
git checkout kubehz/age-only
git merge --no-ff v3.X.Y
```

Resolve the conflicts with these rules:

1. Deleted directories come back as "added by them". Delete them again:
   `git rm -r kms gcpkms azkv hckms hcvault pgp publish audit stores/dotenv stores/ini functional-tests`
   and every file under `cmd/sops/` except `common/`, `formats/`, `codes/`.
   Delete `keyservice/keyservice.proto` and `keyservice/*.pb.go`, and each
   file under `.github/workflows/` that is not a `kubehz-*` file.
2. For the files in the second table above, take upstream's side for
   everything outside the described trim, then re-apply the trim. The trim
   is small in every file; reading the fork's version next to upstream's
   is faster than reading the diff.
3. If upstream adds a key backend, it lands in the same places: a
   directory, a case in `keyservice`, fields in `stores/stores.go`,
   `config/config.go` and `keyservice/keyservice.proto`. Delete the
   directory and add the new field name to the rejection lists in
   `stores/stores.go` (`unsupportedKeyTypes`) and `config/config.go`
   (`unsupportedKeyGroupType`, `unsupportedCreationRuleType`).
4. If upstream changes the metadata struct in `stores/stores.go`, keep
   the age fields and the opaque unsupported fields, and keep the
   file-format field names exactly as upstream spells them.
5. Never touch `aes/`, `shamir/`, the MAC code in `sops.go` or the
   `stores/json` and `stores/yaml` emitters beyond what upstream changed.
   Cross-tool compatibility with the upstream CLI depends on them.

Then:

```bash
go mod tidy
gofmt -l .
go vet ./...
go test ./...
go list -deps ./... | grep -cE 'aws|cloud.google|azure|vault|grpc|protobuf|envoyproxy|opentelemetry|mongo'   # must print 0
```

Tag the result `v3.X.Y-age.N` (annotated), where `N` starts at 1 for each
upstream version and increases for a re-release on the same base. Push the
branch and the tag. Do not push `main`.

## The weekly sync job

`.github/workflows/kubehz-upstream-sync.yml` runs each Tuesday at 05:53
UTC, and by hand (an explicit tag, and a dry run). It needs Actions on and
`kubehz/age-only` as the default branch.

- The `test` job: `kubehz/sync-upstream.sh <tag>` makes `sync/<tag>` from
  `kubehz/age-only` and merges the newest upstream release tag. It does
  rule 1 above (it removes again each path that the fork removed, the list
  is in `kubehz/trimmed-paths.sh`), takes upstream's side for `go.mod` and
  `go.sum` and runs `go mod tidy`. Any other conflict stops it. Then it
  checks that the files of the fork are the same and that the three
  contract tests exist, and runs the commands above (gofmt, go vet, go
  test, the dependency gate). You can run the same script on a
  workstation. These commands run upstream code, so this job has read
  access only, no secret and no access to the Actions cache. It merges into
  the commit of `kubehz/age-only` that the first job of the run pinned, and
  keeps the merge commit as a git bundle.
- The `publish` job, on a new runner: `kubehz/verify-sync.sh` checks the
  bundle with git objects only (no checkout, no go). The commit must be the
  one that the test job reported, its parents the pinned commit of
  `kubehz/age-only` (not an older one) and the upstream tag. Each conflict
  of `git merge-tree` of the two parents must be on a removed path or on
  `go.mod` or `go.sum` (a conflict that names no path fails), the tree must
  be the tree of that merge except the
  removed paths and `go.mod` and `go.sum`, and no changed file may keep a
  conflict marker. `go.mod` must keep its module line and get no new
  replace directive. Only the steps after that check get the token. Then
  the job pushes `sync/<tag>` and opens a PR into
  `kubehz/age-only`. The PR waits for a person: read the upstream changes
  to the files of the second table (rules 2 to 5) and the diff of `go.mod`
  and `go.sum`, merge it as a merge commit, tag it, and bump lok8s.
- A conflict, a failed check, gate or verification, a refused push or PR,
  a sync PR that is open for 14 days or more, and a failed job: a comment
  on the one issue of the job (title "upstream-sync: the weekly sync needs
  a hand", label `ci-red:upstream-sync`), and a failed run. A maintainer
  watches both. The job uses an open issue only when `github-actions[bot]`
  opened it and its body starts with the marker
  `<!-- kubehz-upstream-sync -->`. While issues are off on this repository,
  the failed run is the only signal, and the job summaries have the report.

The push and the PR use the secret `UPSTREAM_SYNC_TOKEN` when it is set,
else `GITHUB_TOKEN`. The `permissions:` of a job do not limit a personal
access token: make `UPSTREAM_SYNC_TOKEN` a fine-grained token for this
repository only, with Contents and Pull requests write. A token without the
Workflows permission cannot push upstream commits that change
`.github/workflows`, and `GITHUB_TOKEN` cannot open a PR while "Allow
GitHub Actions to create and approve pull requests" is off. The job then
opens an issue with the step to do by hand. `kubehz/upstream-sync_test.sh`
tests the job against a fake origin, a fake upstream and a stub of the API.

## How lo consumes it

lok8s `go.mod` carries:

```
require github.com/getsops/sops/v3 v3.13.3
replace github.com/getsops/sops/v3 => github.com/kernpilot/sops/v3 v3.13.3-age.1
```

The `require` line keeps upstream's version so that `go mod tidy` and the
Go proxy resolve the original module graph; the `replace` line swaps the
source. To bump: change the tag in the `replace` line, run `go mod tidy`,
then the lok8s gates (`make build build-full`, both test tags, lint, the
parity harnesses, the cross-tool secrets tests against the pinned sops CLI).

A `replace` directive applies to the main module only. `go install
github.com/kernpilot/lok8s/cmd/lo@latest` builds against upstream sops and
is not supported. Build `lo` from a checkout (`make build`) or take a
release binary.
