1. Update version in pubspec.yaml
2. Commit and push
3. Run the [Github build action](https://github.com/jhsware/nix-infra/actions/workflows/release-linux.yml)

A [draft release](https://github.com/jhsware/nix-infra/releases) with a linux binary is created

4. Buld the macOS binaries

```sh
./build.sh build-macos --env=./.env
```

5. Run the macOS release command 

```sh
./build.sh release-macos --env=./.env
```

6. Upload the signed installer to the draft release and:
- add a tag
- title should be same as tag
- add description

7. Publish the release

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
