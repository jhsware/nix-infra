# Releasing

You need the GitHub CLI (`gh`, logged in), and for the macOS package the certificates that `.env` names (`DEV_*`). Run the commands in the root of the repository, all in one terminal.

1. Decide whether this release moves the [pin of nixos-infect](#moving-the-pin-of-nixos-infect). If it does, do that first.

2. Set the version in `pubspec.yaml`, give the entries under "Unreleased" in `CHANGELOG.md` that version, commit, and push `main`.

3. Tag that commit with `v` and the version, and push the tag. Both builds below refuse a commit without it:

```sh
tag="v$(awk '/^version:/ { print $2 }' pubspec.yaml)"
git tag -a "$tag" -m "$tag"
git push origin "$tag"
```

4. Build the Linux binaries. Start the [workflow](https://github.com/jhsware/nix-infra/actions/workflows/release-linux.yml) on the tag, not on `main`:

```sh
gh workflow run release-linux.yml --ref "$tag"
```

It runs the tests, builds the four binaries, signs their build provenance and makes a [draft release](https://github.com/jhsware/nix-infra/releases) with the binaries and `SHA256SUMS`. It stops when the tag is not the version in `pubspec.yaml`, or has a release or a draft already. To run it again, delete the draft first (`gh release delete "$tag"`, which keeps the tag).

5. Build, sign and notarise the macOS package, from the same commit:

```sh
./build.sh release-macos --env=./.env
```

It stops when the tree is not clean or the commit does not have the tag. It makes `bin/nix-infra-macos.pkg` and `bin/nix-infra-macos.pkg.sha256`.

6. Add the package and its checksum to the draft:

```sh
dir=$(mktemp -d)
gh release download "$tag" --pattern SHA256SUMS --dir "$dir"
cat bin/nix-infra-macos.pkg.sha256 >> "$dir/SHA256SUMS"
gh release upload "$tag" bin/nix-infra-macos.pkg "$dir/SHA256SUMS" --clobber
```

`SHA256SUMS` must have five lines, one for each file. If you repeat this step, remove the old line of the package.

7. Check the draft as a user does, with new downloads:

```sh
check=$(mktemp -d)
gh release download "$tag" --dir "$check"
(
  cd "$check" && cat SHA256SUMS && shasum -a 256 --check SHA256SUMS
  for file in nix-infra nix-infra-machine-mcp nix-infra-cluster-mcp nix-infra-dev-mcp; do
    gh attestation verify "$file" --repo jhsware/nix-infra --source-ref "refs/tags/$tag" || echo "FAILED: $file"
  done
  spctl --assess --type install --verbose nix-infra-macos.pkg
)
```

All five files must be `OK`, no line may start with `FAILED`, and the package must be `accepted` with `source=Notarized Developer ID`. If not, do not publish.

8. Write the release notes in the draft, and publish it.

Never move a tag that was published. For a correction, make a new version.

## Updating the actions of the workflow

`release-linux.yml` names every action by its full commit hash, with the version in a comment, because a tag can be moved to other code. For a new version, read its release notes, and get the hash from GitHub:

```sh
gh api repos/actions/checkout/git/ref/tags/v7.0.1 --jq '.object | .type + " " + .sha'
```

When this prints `tag` instead of `commit`, the hash is that of the tag object: ask for the commit with `gh api repos/actions/checkout/git/tags/<sha> --jq .object.sha`.

## Moving the pin of nixos-infect

A release runs one commit of [nixos-infect](https://github.com/jhsware/nixos-infect) and one version of the Nix installer, both named with their SHA-256 in `lib/nixos_infect.dart`. A push to nixos-infect reaches the users only when the pin moves, in a release of nix-infra. This also holds for a fix, such as the ones for NixOS 26.05 (backlog item fc2aa126).

1. Read the difference between the two commits. All of it runs as root on every new machine:
   `https://github.com/jhsware/nixos-infect/compare/<old commit>...<new commit>`
   Look for new downloads and for changes in how `NIX_INSTALL_URL`, `NO_REBOOT`, `NIX_CHANNEL` and `PROVIDER` are used.
2. For a new version of the Nix installer, read `https://releases.nixos.org/nix/nix-<version>/install`: it must still check the hash of the archive that it downloads. Compare its SHA-256 with `https://releases.nixos.org/nix/nix-<version>/install.sha256`.
3. Get the SHA-256 of both files:

```sh
dart run scripts/infect_pin.dart <new commit> <nix version>
```

4. Test before the pin moves, on a new test node (this creates a paid server), once for each NixOS release that you support:

```sh
nix-infra fleet provision ... --infect-commit=<new commit> --infect-sha256=<SHA-256>
```

These options replace nixos-infect only. To test another Nix installer, change the constants first and run `dart run bin/nix_infra.dart` instead of `nix-infra`.

5. Change the four constants in `lib/nixos_infect.dart`, and check them against the real files:

```sh
dart run scripts/infect_pin.dart
```

6. Name the new commit in the CHANGELOG.
