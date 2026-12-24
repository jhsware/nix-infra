# nix-infra

Create a private PaaS on Hetzner Cloud or your own servers in minutes. Leverage **NixOS** and **Nix Packages** to build a reproducible and auditable private cloud for your projects.

**Why nix-infra?** You want to move away from click-ops and embrace infrastructure-as-code and reproducibility. You want to avoid vendor lock-in and unpredictable cloud bills. There is a future for private PaaS solutions in a world where privacy and cost control are primary concerns, we just need to build it on a robust foundation.

## Benefits

- **Low and predictable cost** — provision from scratch on Hetzner Cloud or deploy to your existing servers via SSH
- **Reproducible and auditable** — 100% configuration in code
- **Privacy** — all data within your private walled garden
- **Easy to debug** — zero blackbox services
- **Extensible** — install anything that runs on NixOS or as an OCI container
- **Customisable** — modify and share modules to build your perfect private PaaS

## Features

- **Fleet mode** — manage standalone NixOS machines or groups of independent servers
- **Cluster mode** — HA clusters with etcd, encrypted overlay network (Flanneld + WireGuard), and service mesh (HAProxy + confd)
- **Secrets management** — secrets encrypted with AES-256-GCM on your computer, three input methods (stdin, file, inline), systemd-creds on the node
- **Provider abstraction** — Hetzner Cloud and self-hosted servers (including VMware via nixos-infect mutations), with automatic detection
- **Container registry** — private OCI image distribution
- **MCP servers** — experimental AI-assisted infrastructure management via Claude or other MCP-compatible assistants

## Getting Started

### Prerequisites

- [Download](https://github.com/jhsware/nix-infra/releases) the nix-infra binary, [check it](#check-a-download) and install it
- SSH and OpenSSL installed on your workstation
- A Hetzner Cloud API token or existing servers accessible via SSH

### Check a Download

Releases after 0.17.0-beta have a file `SHA256SUMS`. Download it into the same folder as the files that you want to check.

**Linux** (replace `<tag>` with the tag of the release)

```sh
sha256sum --check --ignore-missing SHA256SUMS
gh attestation verify nix-infra --repo jhsware/nix-infra --source-ref "refs/tags/<tag>"
```

The first command compares the files with the release. The second one checks that GitHub built `nix-infra` from the source with that tag; repeat it for each MCP server that you downloaded. It needs the [GitHub CLI](https://cli.github.com), logged in with `gh auth login`. When both succeed, run `chmod +x nix-infra` and move the file into a folder of your `PATH`.

**macOS**

```sh
shasum -a 256 --check --ignore-missing SHA256SUMS
spctl --assess --type install --verbose nix-infra-macos.pkg
```

The second command must print `accepted` and `source=Notarized Developer ID`. The package has no attestation, because GitHub does not build it.

See [Releases](./docs/SECURITY.md#releases) for what these checks prove and what they do not.

### Choose Your Setup

**Option 1: High-availability cluster**

Use the [nix-infra-ha-cluster](https://github.com/jhsware/nix-infra-ha-cluster) template for a fault-tolerant multi-node cluster with service mesh and overlay networking.

**Option 2: Fleet of standalone machines**

Use the [nix-infra-machine](https://github.com/jhsware/nix-infra-machine) template for managing individual machines or fleets without cluster orchestration.

Each template contains detailed instructions. You can either run the provided test script to automate installation, or clone the repo and create custom automation scripts.

## Upgrading nix-infra

These steps are for a project that you used with 0.18.0-beta or earlier. Do them in the project folder, in this order. The [CHANGELOG](./CHANGELOG.md) describes every change in detail.

1. **Install the new version everywhere first:** on each computer that deploys the project, and in CI. An older version cannot read the secret files of step 3 (it skips them, so the machine runs without the secret) and does not know the placeholder of step 5.

2. **Record the host keys of your machines.** nix-infra now checks them at every connection, and the MCP servers refuse a machine without a recorded key.

   ```sh
   nix-infra ssh-key record-host --target="web-1 web-2"
   ```

   Compare each fingerprint with the machine itself, in the console of your provider: `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`. Then commit `known_hosts`, and add `.known_hosts.lock` to `.gitignore`. See [Host Keys](./docs/SECURITY.md#host-keys).

3. **Encrypt old secret files.** Files made before 0.18.0-beta are not encrypted, only encoded, and a coming release will refuse them.

   ```sh
   nix-infra secrets migrate --dry-run
   nix-infra secrets migrate
   ```

   If the `secrets/` folder was ever committed, copied or shared before, change those secrets at their source too. See [Migrating existing secrets](./docs/SECRETS.md#migrating-existing-secrets).

4. **Check your scripts and CI jobs.** What most often needs a change:

   - Add `--batch` where a script answered a question with `echo y |`. Without a terminal, a command that asks now stops.
   - Remote commands and `nixos-rebuild` that fail now give exit code 1. Allow for it where a failure is expected, such as `systemctl status` of a stopped service.
   - A file named with `--env` must exist, and a relative path starts at the project folder (`-d`). Leave `--env` out to use the `.env` of the project.
   - Variables of the environment now win over the same name in `.env`.
   - `provision` stops when a named machine runs NixOS already. Make sure that your script does not destroy the machines when `provision` fails.
   - `cluster etcd ctl` takes separate arguments: `-- get / --prefix`, not `-- "get / --prefix"`.

5. **Keep `system.stateVersion` fixed.** In `configuration.nix`, replace `system.stateVersion = nixVersion;` with

   ```nix
   system.stateVersion = "[%%stateVersion%%]";
   ```

   Otherwise it changes with every upgrade to another NixOS release, and services such as PostgreSQL choose their defaults from it. See [Facts read on the node](./docs/ARCHITECTURE.md#facts-read-on-the-node).

6. **Deploy the project once with the NixOS release that each machine runs now.** Start with a machine that is not critical:

   ```sh
   nix-infra fleet update --target="web-1" --node-module=node_types/web-server.nix
   ```

   In a cluster, use [`cluster update-ctrl` and `cluster update-node`](./docs/CLUSTER.md) instead, and look at the end dates of the certificates with `nix-infra cluster certs list`.

7. **Restart the MCP servers,** and check the prompts that use them: `remote-command` accepts fewer commands, `file-upload` writes only below `/root/uploads`, and test scripts no longer get `HCLOUD_TOKEN` and passwords from the server. See [MCP Server Safety](./docs/SECURITY.md#mcp-server-safety).

After that, you can update NixOS on the machines, one at a time, with `upgrade-nixos`: see [Upgrade NixOS](./docs/FLEET.md#upgrade-nixos).

If you use nix-infra as a Dart library, read "Breaking changes for library users" in the CHANGELOG.

## Documentation

Comprehensive documentation is available in the [`docs/`](./docs/) directory:

| Guide | Description |
|-------|-------------|
| [Documentation Home](./docs/README.md) | Entry point with overview and navigation |
| [Architecture](./docs/ARCHITECTURE.md) | How nix-infra works internally — CLI structure, provider abstraction, deployment flow, service mesh |
| [Providers](./docs/PROVIDERS.md) | Infrastructure providers — Hetzner Cloud, self-hosted servers, hybrid mode, VMware provisioning |
| [Fleet Guide](./docs/FLEET.md) | Managing standalone machines — setup, commands, day-2 operations |
| [Cluster Guide](./docs/CLUSTER.md) | HA clusters — control plane, worker nodes, etcd, service topology |
| [Secrets](./docs/SECRETS.md) | Secrets management — encryption, storage, deployment, pre-build secrets |
| [Security](./docs/SECURITY.md) | Security model — transport, encryption, PKI, known limitations, recommendations |

SSH keys can stay in an `ssh-agent`: a key map named by `SSH_KEY_MAP_PATH` says which key of the agent each machine uses, and nix-infra never sees the private key (see [SSH keys](./docs/ARCHITECTURE.md#ssh-keys)).

## Using nix-infra as a Dart Library

Besides the CLI and MCP binaries, this package is consumed as a **Dart library** by other tools. Known consumers:

- **sysops_server** (`terminal_module`) — uses the provider API to discover fleet hosts for interactive SSH terminals, so host discovery follows exactly the same rules as the CLI (`servers.yaml` self-hosting first, cloud provider fallback) without duplicating inventory logic.
- **sysops_server** (`fleet_inventory`) — builds the discovery environment with `loadEnv`, so `.env` and the process environment are combined with the same precedence as in the CLI.

Treat the following as public API — avoid breaking changes, and note any change in the CHANGELOG:

- `ProviderFactory.autoDetect` / `detectProviderType` (`lib/providers/provider_factory.dart`) — the optional `sshKeyMapPath` and `sshAgentSocket` parameters are the resolved `SSH_KEY_MAP_PATH` (`resolveSshKeyMapPath` in `lib/ssh_key_map.dart`) and `SSH_AUTH_SOCK` (`resolveSshAgentSocket`): with them each listed node gets its key source from the key map. Omit them to keep the keys of `servers.yaml` / `ssh/<name>` (see [SSH keys](./docs/ARCHITECTURE.md#ssh-keys))
- `InfrastructureProvider.getServers` (`lib/providers/provider.dart`)
- `ClusterNode` (`lib/types.dart`) — notably `name`, `ipAddr`, `username`, `sshKeyPath` (`ssh_key` of `servers.yaml`), `keySource` (key file, agent key, or not available), and `getEffectiveSshKeyPath`
- `SelfHosting` servers.yaml parsing (`lib/providers/self_hosting.dart`)
- `loadEnv(envFileName, workingDir, {processEnvironment})` and `envWithProcessPrecedence` (`lib/helpers.dart`) — see [Configuration and `.env`](./docs/ARCHITECTURE.md#configuration-and-env)
- `hostKeyMode` and `HostKeyException` (`lib/known_hosts.dart`) — every SSH connection checks the host key against `known_hosts` in the project folder. The default `HostKeyMode.record` records the key of a new machine and prints a line on stderr (`hostKeySink`); set `hostKeyMode = HostKeyMode.strict` before the first connection to refuse machines without a recorded key and never write the file. A refused connection throws a `HostKeyException` (see [Host keys](./docs/ARCHITECTURE.md#host-keys))

## Building From Source

1. Install Nix (choose one):
   - https://nixos.org/download/
   - https://github.com/DeterminateSystems/nix-installer (supports uninstall)

2. Clone and build on macOS:
```sh
git clone git@github.com:jhsware/nix-infra.git
cd nix-infra && ./build.sh build-macos --local
# output: bin/nix-infra and the three MCP servers, bin/nix-infra-*-mcp
```

Without `--local`, the build stops unless the tree is clean and the commit has the tag of the version, as a release needs it.

## Development

### Testing

```sh
scripts/end-to-end-tests/test-nix-infra-ha-cluster.sh --env=./.env
scripts/end-to-end-tests/test-nix-infra-test.sh --env=./.env
```

### Internal Developer Notes

#### Releasing

See [RELEASING.md](./RELEASING.md).

#### References

- [Secret rotation with systemd credentials](https://partial.solutions/2024/understanding-systemd-credentials.html)
- [Multi-architecture automated builds for Dart](https://blog.thestateofme.com/2023/05/17/multi-architecture-automated-builds-for-dart-binaries/)
- [Securing systemd services](https://documentation.suse.com/smart/security/pdf/systemd-securing_en.pdf)
- [Tuning kernel and HAProxy](https://medium.com/@pawilon/tuning-your-linux-kernel-and-haproxy-instance-for-high-loads-1a2105ea553e)
- [NixOS secrets comparison](https://nixos.wiki/wiki/Comparison_of_secret_managing_schemes)
- [systemd credentials on NixOS](https://dee.underscore.world/blog/systemd-credentials-nixos-containers/)
