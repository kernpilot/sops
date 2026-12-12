# trimmed-paths.sh: the paths that the fork removed (rule 1 of
# kubehz/MERGE-GUIDE.md). kubehz/sync-upstream.sh removes them again after a
# merge, and kubehz/verify-sync.sh accepts their removal. Source it; it
# defines one function and runs nothing.
#
# is_trimmed <path>: the path is one that the fork removed. Upstream's
# workflows are removed too: GitHub would run them when Actions is on.
is_trimmed() {
  case "$1" in
    kms/* | gcpkms/* | azkv/* | hckms/* | hcvault/* | pgp/* | publish/* | audit/*) return 0 ;;
    stores/dotenv/* | stores/ini/* | functional-tests/* | rust-toolchain.toml) return 0 ;;
    keyservice/keyservice.proto | keyservice/*.pb.go) return 0 ;;
    cmd/sops/common/* | cmd/sops/formats/* | cmd/sops/codes/*) return 1 ;;
    cmd/sops/*) return 0 ;;
    .github/workflows/kubehz-*) return 1 ;;
    .github/workflows/*) return 0 ;;
  esac
  return 1
}
