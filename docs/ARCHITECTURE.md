# Architecture

nix-infra is a Dart CLI tool that manages NixOS-based infrastructure. It supports two operational modes: **fleet** (standalone machines managed independently) and **cluster** (high-availability deployments with service mesh and overlay networking). This document explains how the major subsystems work together.

## CLI Structure

The CLI is built with Dart's `args` package and organized into command groups:

```
nix-infra
├── init                    # Initialize an existing folder as a project (SSH keys, CA)
├── fleet                   # Fleet management (standalone machines)
│   ├── provision           # Create and install NixOS on machines
│   ├── init-machine        # Initialize machine with base config
│   ├── update              # Update machine configuration
│   ├── deploy-apps         # Deploy application configs and secrets
│   ├── destroy             # Destroy machines
│   ├── gc                  # Garbage collect old NixOS generations
│   ├── upgrade-nixos       # Upgrade NixOS version
│   ├── rollback            # Rollback to previous NixOS generation
│   ├── ssh                 # Open SSH session to a machine
│   ├── cmd                 # Run a command on machines
│   ├── port-forward        # Forward a port from a machine
│   ├── action              # Run a remote action script
│   └── upload              # Upload files to machines
├── cluster                 # Cluster management (HA with service mesh)
│   ├── provision           # Create and install NixOS on nodes
│   ├── init-ctrl           # Initialize control plane (etcd)
│   ├── update-ctrl         # Update control plane configuration
│   ├── init-node           # Initialize cluster worker/service nodes
│   ├── update-node         # Update cluster node configuration
│   ├── deploy-apps         # Deploy application configs and secrets
│   ├── destroy             # Unregister and destroy cluster nodes
│   ├── gc                  # Garbage collect old NixOS generations
│   ├── upgrade-nixos       # Upgrade NixOS version
│   ├── rollback            # Rollback to previous NixOS generation
│   ├── ssh                 # Open SSH session to a node
│   ├── cmd                 # Run a command on nodes
│   ├── port-forward        # Forward a port from a node
│   ├── action              # Run a remote action script
│   ├── upload              # Upload files to nodes
│   ├── certs               # Certificates of the nodes: list, renew
│   └── etcd                # Query the etcd control plane, same subcommands as below
├── secrets                 # Secrets management
│   ├── store               # Store a secret (from stdin, --secret-file or --secret)
│   ├── read                # Show the value of a secret
│   ├── list                # List the secrets and their file format
│   ├── new-key             # Make a files key for SECRETS_PASS
│   └── migrate             # Convert old secret files, or change the files key
├── ssh-key                 # SSH key management
│   ├── create              # Create a new SSH key pair
│   ├── add                 # Register a public key at the cloud provider
│   ├── remove              # Remove SSH key from cloud provider
│   ├── record-host         # Record the host key of machines in known_hosts
│   └── forget-host         # Forget the recorded host key of machines
├── registry                # Container registry management (--target: the registry node)
│   ├── publish-image       # Load an image file into the registry
│   └── list-images         # List the images in the registry
└── etcd                    # Query the etcd control plane (--target: a control node)
    ├── ctl                 # Run an etcdctl command
    ├── nodes               # List the nodes
    ├── services            # List the services
    ├── backends            # List the backends
    ├── frontends           # List the frontends
    └── network             # List the overlay network
```

Common options (not every command group has all of them; `--help` shows which):

- `--working-dir` / `-d` — Project directory (default: `.`)
- `--env` — Path to the `.env` file, absolute or relative to the working dir (`-d`); a given file must exist (default: `<working dir>/.env`, which may be missing). Values from the environment win; see [Configuration and `.env`](#configuration-and-env)
- `--ssh-key` — SSH key name (overrides `SSH_KEY`; see [SSH keys](#ssh-keys) for `SSH_KEY_MAP_PATH`)
- `--debug` — Verbose debug logging (global: `nix-infra --debug cluster ...`, or per command group)
- `--batch` — Non-interactive mode (skips confirmations, but still prints what is affected). Without it, a command that asks stops when there is no terminal

### Configuration and `.env`

nix-infra reads its configuration (`SECRETS_PASS`, `SSH_KEY`, `SSH_KEY_MAP_PATH`, `SSH_AUTH_SOCK`, `HCLOUD_TOKEN`, `CA_PASS`, ...) from the project `.env` (or the file given with `--env`) and from the process environment:

- A non-empty variable in the process environment wins over the same name in `.env`.
- An empty variable in the process environment (`FOO=`) does not hide a `.env` value.
- `$VAR` references inside `.env` are expanded by the dotenv parser, from earlier lines of the file first.

Which file is read:

- Without `--env`: `<working dir>/.env`. It may be missing; then only the process environment is used.
- With `--env`: the given file. An absolute path is used as it is; a relative path is resolved against the working dir (`-d`), not against the current folder. The file must exist: otherwise the command stops with `ERROR: The --env file does not exist: <path>` and exit code 1, before it contacts a node or a cloud provider.

`nix-infra-machine-mcp` and `nix-infra-cluster-mcp` take `--env=<path>` with the same rules; the working dir is their `--project-dir`, and a missing file stops the start with `ERROR! The --env file does not exist: <path>` on stderr and exit code 2. `nix-infra-dev-mcp` has no `--env` and reads the default file.

Every command and the MCP servers follow these rules. They are implemented once, in `envWithProcessPrecedence` / `loadEnv` in `lib/helpers.dart`. Before 0.18.0-beta, `.env` won over the environment. A wrapper script that sources `.env` before it calls nix-infra replaces exported values first; see [Wrapper scripts](./SECRETS.md#wrapper-scripts).

### SSH keys

Each machine gets its SSH key from one of two sources; the key map decides (design: [ssh_agent_keys.md](./design/ssh_agent_keys.md)).

| | Key file | Agent |
|---|---|---|
| Chosen when | the key map does not name the machine, or there is no key map | the key map names the machine, or has a `default` |
| Private key | a file (see the order below) | stays in the `ssh-agent` at `SSH_AUTH_SOCK`; nix-infra asks the agent to sign and never sees it |
| Public key | `<private key>.pub` when that file exists, else derived from the private key | the public key that the agent lists |
| Key name `SSH_KEY` | required (`SSH_KEY` or `--ssh-key`); with a key map only for `ssh/<SSH_KEY>` | not required to connect |

**The key map** is a JSON file named by `SSH_KEY_MAP_PATH` (absolute, or relative to the project folder; `~` is not expanded). It holds fingerprints, no key and no secret:

```json
{
  "version": 1,
  "default": { "agent_key": "SHA256:Yk0nDTpL0dQ4Jw0b4QnP3o1bq0oT1dS6r0Qe2m9uJ3c" },
  "nodes": {
    "web-1": { "agent_key": "SHA256:u2l0c8QfR1vN0mJ5rT8hD4kX9aYb3Wq7eZs6PpLo1Hg" },
    "db-1":  { "unavailable": "secrets_locked", "ring": "interactive" }
  }
}
```

`version` must be the number `1`; `default` and `nodes` are optional. An entry has either `agent_key` (the SHA-256 fingerprint in the form that `ssh-add -l` prints, compared exactly) or `unavailable` (a reason), the latter with an optional `ring`; unknown fields are ignored at every level. A machine name is compared exactly; there are no patterns. The file is read each time the machines are listed, so a caller may write it again while an MCP server runs. A key map that cannot be read, or does not follow this schema, stops a command before it connects, or the start of an MCP server; one that cannot be read later makes every machine of that listing unavailable.

**The key of one machine** — the first rule that names the machine decides:

1. `nodes[<name>]` of the key map;
2. `default` of the key map;
3. `ssh_key` of the machine in `servers.yaml` (absolute, or relative to the project);
4. `<project>/ssh/<SSH_KEY>` (or `--ssh-key`).

There is no fall-through after rule 1 or 2: an `unavailable` entry, an agent that cannot be reached, an agent that does not hold the key and a key map that cannot be read are errors for that machine. nix-infra never tries a machine with another key than the one chosen for it, and never offers every key of the agent. `SSH_AUTH_SOCK` alone changes nothing: a developer's own agent is used only when a key map names the machine. nix-infra asks the agent at each login and keeps nothing of it between two logins, so a key that the caller removed from the agent (a locked sysops vault) gives a clear error.

**A key map without `default`** leaves every machine that `nodes` does not name to rules 3 and 4: those machines use key files. So such a key map does not limit a caller to the machines that it names. Set a `default`, for example `{ "unavailable": "not in the key map" }`, when no other machine may be reached.

All code that reaches a machine goes through `lib/ssh_identity.dart`: `identitiesOf` (the dartssh2 login), `publicKeyOf` (root's authorized key, `[%%sshKey%%]` in `configuration.nix`) and `sshCommand` (the `ssh` command line of `provision`, `registry` and the deployment of secrets; `runSsh` runs a command with it). `ssh` runs with `-o IdentityAgent=<agent> -o IdentitiesOnly=yes -o IdentityFile=none -o ForwardAgent=no -i <key>`, so it offers one key and never forwards an agent:

- With a key file, `<agent>` is `none` and `<key>` is the private key file. `IdentityFile=none` keeps `ssh` from trying the default keys (`~/.ssh/id_*`) when that file is missing.
- With an agent key, `<agent>` is the socket and `<key>` is a temporary file (mode 600) with the public key of the machine, which is deleted after the command.

One exception: `ssh` also reads `~/.ssh/config`, because a machine behind a jump host needs it. An `IdentityFile` there for the same host may still be offered. dartssh2 does not read that file.

Local programs (`ssh`, `openssl`, `tar`, `chmod`, `ssh-keygen`) are started with a list of arguments, never from a text that a shell reads: `runSsh`, or `runLocal` (`lib/local_process.dart`). Only the command for the machine is a text; every value in it is quoted with `lib/escape.dart`. `ssh` expands `%` and `${` in the path of a key file, so such a path is refused there.

`provision` (on Hetzner Cloud) and `ssh-key add` register the public key of the `default` entry of the key map at the cloud provider, under the key name (`provision`: `SSH_KEY` or `--ssh-key`; `ssh-key add`: `--name`), so they still need the name. A key map without a `default` entry, or whose `default` key cannot be had from the agent (an `unavailable` entry, a key that the agent does not hold), is an error there. Without a key map it is the public key of `ssh/<name>`. When Hetzner Cloud has a key of that name, its type and key text must be the same (the comment does not count). Otherwise `provision` stops before it creates a server, `ssh-key remove` removes nothing, and the error shows both fingerprints.

`init` and `ssh-key create` make Ed25519 key files without a passphrase, and never replace a file; they never put a key into an agent. A key file with a passphrase cannot be used.

With a key map, `SSH_KEY` is optional for the commands that only connect (`cmd`, `ssh`, `upload`, `update`, `deploy-apps`, `init-machine`, ...); a machine that the key map does not name then needs `ssh_key` in `servers.yaml`, or the key name. `provision` still needs the key name (`SSH_KEY` or `--ssh-key`), because it gives the name to the cloud provider. The MCP servers (`nix-infra-*-mcp`) need `SSH_KEY` and its key files, or a key map (then `SSH_KEY` is not required; see [MCP Servers](#mcp-servers)). The dev MCP server passes `SSH_KEY_MAP_PATH` (as an absolute path) and `SSH_AUTH_SOCK` to the scripts that it starts, when a key map is set. `ProviderFactory.autoDetect` takes the resolved values as the optional parameters `sshKeyMapPath` and `sshAgentSocket` and does not read the variables itself.

**File modes.** A private key file or a key map that its group or others can access gives one warning on stderr for each file and process, with the `chmod 600 <file>` to run (`lib/key_file_mode.dart`). An MCP server says which machine or variable it is about and leaves the path out. nix-infra goes on, but `ssh` itself refuses such a private key file.

**Errors.** No text of an MCP tool, and no line on the stderr of an MCP server, names the path of a key file, of the key map or of the agent socket; a text may name the machine, a variable and a fingerprint. The CLI shows the same texts, and may name a path elsewhere (for example of a key map that it cannot read at the start).

| Case | Text |
|---|---|
| An `unavailable` entry | `The SSH key of machine "<name>" is not available (<reason>).` (with a `ring`: `(<reason>, ring <ring>)`) |
| The key map cannot be read when the machines are listed (after the start) | `The key map of this session cannot be read. The key of machine "<name>" is not available.` |
| An agent key, but no `SSH_AUTH_SOCK` | `SSH_KEY_MAP_PATH is set but SSH_AUTH_SOCK is not.` |
| The agent cannot be reached | `The SSH agent of this session cannot be reached. The key of machine "<name>" is not available.` |
| The agent does not hold the key, or refuses to sign | `The SSH agent does not hold the key of machine "<name>" (<fingerprint>). If sysops filled the agent: the vault may be locked.` |
| Another error of the agent (no answer in time, an answer that breaks the protocol) | `The SSH agent of this session failed for the key of machine "<name>" (<fingerprint>): <what went wrong>` |
| The machine does not accept the agent key | `Machine "<name>" does not accept its key (<fingerprint>).` |
| The key file is missing, cannot be read, has a passphrase, or is not a private key | `The SSH key file of machine "<name>" does not exist.`, `... cannot be read.`, `... has a passphrase; nix-infra cannot use it.`, `... is not a private key that nix-infra can read.` |

### Host keys

The host keys of the machines are in `<project>/known_hosts` (`lib/known_hosts.dart`), by address, in the format of OpenSSH. What the user sees, and how to compare a fingerprint, is in [Security — Host Keys](./SECURITY.md#host-keys).

- **One file for both clients.** dartssh2 checks the key in `_newSshClient` (`lib/ssh.dart`), the only place that creates an `SSHClient`. `sshCommand` gives `ssh` the options `UserKnownHostsFile=<project>/known_hosts`, `GlobalKnownHostsFile=/dev/null`, `HashKnownHosts=no`, `UpdateHostKeys=no` and `StrictHostKeyChecking=accept-new`, or `yes` in strict mode.
- **The mode** is the variable `hostKeyMode` of the process: `HostKeyMode.record` (the default, the CLI) or `HostKeyMode.strict` (set at the start of the two MCP servers). In strict mode a machine without a recorded key is not contacted.
- **Several key types.** The types that are recorded for a machine are asked for first, then Ed25519, ECDSA and RSA. So Ed25519 is recorded when the machine has it, and a key that one client recorded is accepted by the other. A machine that offers only another type than the recorded one counts as changed.
- **Errors** are a `HostKeyException`: `HostKeyMismatchException`, `HostKeyUnknownException`, or `KnownHostsFileException` for a file or a line that cannot be read.
- **Writing.** The file is replaced in one step, under a lock (`.known_hosts.lock`), so parallel connections to new machines lose no entry. `ssh` adds its line without this lock; in `provision`, dartssh2 has recorded the key of each machine before `ssh` runs.
- **Forgetting.** `provision` forgets the key of an address only for the servers that `createNodes()` returned, and `destroy` after the provider destroyed the server.

### Remote commands and exit codes

The commands in the "Exit Codes" of the guides (below) exit with code 1 when the remote command fails on any node. They still run on every target and print the output of every node first; only `upgrade-nixos` (`lib/nixos_upgrade.dart`) and `cluster certs renew` (`lib/certificate_renewal.dart`) take one node at a time and stop at the first failure. A missing exit status (the remote command was killed by a signal, or the server sent none) counts as a failure. The rule is implemented in `lib/ssh.dart`:

| Function | On a failed remote command | Used by |
|---|---|---|
| `runCommandOverSshWithStatus`, `runActionScriptOverSsh` | return the output and the exit status (`SshCommandResult`) | through `runOnNodes`: `nixosRebuild` (the deploy commands), `cmd`, `gc`, `rollback`, `action`; directly: `upgrade-nixos`, `certs renew`, the facts of a node, and `action --save-as-secret`, which then saves nothing |
| `runOnNodes` | runs on all nodes in parallel, prints each output, and returns the nodes that failed as `<name> (exit <n>)` | the commands above |
| `runOrThrow` | throws an error that names the step, the node, the exit status and the output | the netrc bootstrap, the registration with etcd, the folder of an action |
| `runCommandOverSsh` | returns the output only; the exit status is not reported | the MCP tools and `etcd`, which show the output also when the status is not 0 (`systemctl status` exits 3 for a stopped service) |

See the "Exit Codes" of the [Fleet Guide](./FLEET.md#exit-codes) and the [Cluster Guide](./CLUSTER.md#exit-codes).

**Values in commands.** `fleet cmd` and `cluster cmd` send the operator's command to the shell of the node as it was typed: `;`, `|`, `$VAR` and wildcards work there. In every other command that nix-infra builds, each value (a node, secret or image name, an address, a channel, an argument of `action --cmd`) is one quoted word, so the shell of the node reads it as text. Names are not restricted; a value with a control character is refused.

- `lib/escape.dart` has the helpers: `shellQuote` for one value, `shellCommand` for a program with arguments, and `checkOperand` for a value that stands alone, so that it is not read as an option. Programs on this computer are started with a list of arguments, without a shell.
- `test/command_call_sites_test.dart` lists every call in `lib/` and `bin/` that starts a program, with the reason why it is safe. A new or changed call fails the test until it is on the list.

## Provider Abstraction

nix-infra uses a provider abstraction layer so the same CLI commands work with different infrastructure backends.

The `InfrastructureProvider` interface defines the contract:

- `getServers()` — List available servers
- `createServer()` — Provision a new server
- `destroyServer()` — Remove a server
- `getIpAddr()` — Look up a server's IP
- `addSshKeyToCloudProvider()` / `removeSshKeyFromCloudProvider()` — Manage SSH keys

Each provider declares its capabilities (`supportsCreateServer`, `supportsDestroyServer`, `supportsPlacementGroups`, `supportsAddSshKey`), allowing the CLI to adapt behavior accordingly.

### Provider Auto-Detection

The `ProviderFactory` automatically selects the right provider:

1. If `servers.yaml` exists in the working directory → **SelfHosting** provider
2. If `HCLOUD_TOKEN` is set in the environment or `.env` → **HetznerCloud** provider
3. Otherwise → error

### Hybrid Mode

The SelfHosting provider supports a hybrid mode where some entries in `servers.yaml` reference a cloud provider (e.g., `provider: hetzner`). In this case, the SelfHosting provider delegates IP resolution for those entries to the appropriate cloud provider instance, enabling mixed environments with both self-hosted and cloud-managed servers.

## Provisioning Pipeline

The provisioning pipeline converts a bare server (running any supported Linux distribution) into a NixOS machine:

```mermaid
stateDiagram-v2
direction LR
    CreateNodes: createNodes()
    WaitForServers: waitForServers()
    InstallNixos: installNixos()
    WaitForSsh: waitForSsh()
    Rebuild: nixos-rebuild switch

    CreateNodes --> WaitForServers
    WaitForServers --> InstallNixos
    InstallNixos --> WaitForSsh
    WaitForSsh --> Rebuild
```

**Step by step:**

1. **createNodes()** — For cloud providers (HetznerCloud), creates new servers via the API. Handles placement groups for HA. Skips existing nodes.
2. **waitForServers()** — Polls the cloud API until servers report ready. For self-hosted servers, this step is skipped.
3. **installNixos()** — Converts the base OS to NixOS using [nixos-infect](https://github.com/jhsware/nixos-infect). Uploads an install script and a base `configuration.nix` via SFTP, then executes the install over SSH. The install script is built per node: nodes hosted on Hetzner Cloud (created via the API, or `provider: hetzner` in `servers.yaml`) run nixos-infect with `PROVIDER=hetznercloud`, static self-hosted nodes without it. The script first downloads nixos-infect and the Nix installer, each at the version that `lib/nixos_infect.dart` pins, and checks their SHA-256 before it changes anything (see [Security — Install Scripts](./SECURITY.md#install-scripts)). It runs with `set -euo pipefail` and verifies each step (nixos-infect exit code, `configuration.nix` install, NixOS system profile, bootloader install, NixOS entry in the GRUB menu). Before the install it prints node boot facts (`NIX_INFRA_FACT`: boot mode EFI/BIOS, disks, efibootmgr entries). On failure it prints `NIX_INFRA_FAIL <node>: <reason>` and exits without rebooting, so the node stays reachable over SSH; on success it prints `NIX_INFRA_OK <node>` and reboots. Supports a `--mutation` option for VMware and other non-standard environments.
4. **waitForSsh()** — Waits for SSH to become available after the server reboots into NixOS. Nodes that failed the install checks are skipped here and reported instead.
5. **nixos-rebuild switch** — Runs the initial NixOS rebuild to apply the configuration.

## Configuration Deployment

nix-infra delivers NixOS configuration files to each node via SFTP. The deployment uploads a standard set of files:

- `configuration.nix` — Base system configuration
- `flake.nix` — Nix flake definition. In the templates it names a NixOS release, not one state of nixpkgs. nix-infra sends no `flake.lock`: each node writes its own `/etc/nixos/flake.lock` at its first build, and `upgrade-nixos` updates it. So two nodes of the same release can run different package versions
- `cluster_node.nix` or `control_node.nix` — Node type definition, from the file of `--node-module` or `node_types/control_node.nix`
- `modules/` — Shared NixOS modules
- `app_modules/` — Application-specific modules (recursive upload)
- `nodes/<node_name>.nix` — Per-node app configuration

### Variable Substitution

Config files use a placeholder syntax `[%%key%%]` that gets replaced at deploy time. The substitution system supports these types of placeholders:

| Placeholder | Example | Replaced With |
|-------------|---------|---------------|
| Simple variables | `[%%nodeName%%]`, `[%%nixVersion%%]` | The corresponding value from the substitution map |
| Facts of the node | `[%%hwArch%%]` (`flake.nix`), `[%%stateVersion%%]` (`configuration.nix`) | A value read on the node, see [Facts read on the node](#facts-read-on-the-node) |
| Node IP addresses | `[%%worker001.ipv4%%]` | The public IP address of the named node |
| Overlay IPs | `[%%worker001.overlayIp%%]` | The WireGuard overlay IP of the named node (cluster mode) |
| Secrets | `[%%secrets/api-key%%]` | The secret name (file deployed separately via systemd-creds) |
| Netrc secrets | `[%%secrets.netrc/github-netrc%%]` | The secret name (deployed via systemd-creds AND pre-decrypted into combined-netrc before rebuild) |

Which placeholders are replaced depends on the file:

| File | Placeholders |
|---|---|
| `configuration.nix`, `flake.nix` | the simple variables and the facts of the node |
| The node type | of a control node `[%%etcdCluster%%]` and `[%%etcdClusterToken%%]`; of a cluster node `[%%etcdCluster%%]` and `[%%nix-store.trusted-public-keys%%]`; of a fleet machine none |
| `nodes/<node_name>.nix` | the addresses, `[%%localhost.hostname%%]`, `[%%localhost.ipv4%%]` and `[%%localhost.overlayIp%%]`, the secrets, and `[%%nix-store.trusted-public-keys%%]` |
| The value of a secret | the addresses of named nodes |
| The values of `action --env-vars` | the addresses and `localhost` |
| `modules/`, `app_modules/` | none: the files are sent as they are. From `modules/` only the files at the top are sent, not its folders |

The substitution is performed by the `substitute()` function in `lib/helpers.dart`. When a `[%%secrets/...%%]` placeholder is encountered, the secret name is added to a list of expected secrets that the deployment pipeline then provisions on the target node. In the `.nix` files that nix-infra sends, placeholders in Nix comments (`#` and `/* */`, found by `lib/nix_comments.dart`) are left as they are and are not taken for secrets.

**Escaping.** In a `.nix` file, a value is escaped for the place where the placeholder stands (`lib/escape.dart`, `lib/nix_comments.dart`):

- In a `"..."` or a `''...''` string, Nix reads exactly the value, also when it holds quotes or `${`.
- In code, such as `./nodes/[%%nodeName%%].nix`, only a value of letters, digits and `._/+:=@-` without a `..` path part is accepted. Put the placeholder in a string to allow other values.
- `[%%etcdCluster%%]` and `[%%nix-store.trusted-public-keys%%]` are Nix code that nix-infra builds. They can stand in code only.
- A value with a control character (such as a line break) is refused everywhere.

A value that cannot be used stops the command with an error that names the placeholder and the file: `Unsafe value for [%%nodeName%%] in <file> "<value>": ...`. In text that is not Nix (secret values, `--env-vars`), a value is inserted unchanged.

### Facts read on the node

`fleet init-machine` and `update`, `cluster init-ctrl`, `update-ctrl`, `init-node` and `update-node`, and `upgrade-nixos` when it changes the release, read facts on each target node and render `configuration.nix` and `flake.nix` from them (`lib/node_facts.dart`). All target nodes are read before a configuration file is written to any of them, so a node with an unsupported machine type or an invalid marker (below) stops the command first.

**`[%%hwArch%%]`** is the Nix `system` of the node, from `uname -m`: `x86_64` gives `x86_64-linux`, `aarch64` and `arm64` give `aarch64-linux`. Any other machine type is an error. The `flake.nix` of the templates also names `apps.x86_64-linux.secrix`; that is fixed text of the template, which nix-infra does not change.

**`[%%stateVersion%%]`** is the content of the marker file `/var/lib/nix-infra/state-version` on the node. NixOS expects `system.stateVersion` to stay at the release the machine was first installed with, because stateful services (such as PostgreSQL) choose their defaults from it.

- **When the marker is written:** once, at the first deploy or `upgrade-nixos` with a nix-infra version that has this feature, with the release the node runs at that moment (`nixos-version`). On a new node that is the installed release. On an existing node it is the release it runs then, not the one it was first installed with. nix-infra never changes an existing marker, also not when the node is upgraded. (`provision` runs before there is a marker, and uses the release it installs.)
- **Setting it by hand:** when the services of a node still use the data layout of an older release, write that release on the node before the next deploy: `mkdir -p /var/lib/nix-infra && echo 25.11 > /var/lib/nix-infra/state-version`. A marker that does not hold a release such as `25.11` stops the deploy with an error that names the file.
- **Using it in a template:** a template opts in with

  ```nix
  system.stateVersion = "[%%stateVersion%%]";
  ```

  instead of `system.stateVersion = nixVersion;`, which follows the release and so changes with every major upgrade. A template without the placeholder renders as before. Make this change in the template repositories (nix-infra-machine, nix-infra-ha-cluster, nix-infra-test) and in existing projects before their next major upgrade.


## Service Mesh (Cluster Mode)

In cluster mode, nix-infra sets up a service mesh using etcd, confd, and HAProxy:

```mermaid
stateDiagram-v2

ctrl_node --> cluster_node : overlay network config<br>service mesh config
CLI --> ctrl_node : provision
CLI --> cluster_node : provision
CLI --> ctrl_node : deploy
CLI --> cluster_node : deploy

state ctrl_node {
  etcd
  systemd_ctrl
  state  "systemd" as systemd_ctrl
}

state cluster_node {
  haproxy
  confd
  systemd
  flanneld
}
```

**How it works:**

- **etcd** runs on control nodes and stores service registration data (node IPs, service endpoints, ports)
- **confd** watches etcd for changes and regenerates HAProxy configuration templates
- **HAProxy** load-balances traffic between service instances based on the confd-generated config
- When nodes or services are added/removed, `registerClusterNode()` / `unregisterClusterNode()` updates etcd, and confd propagates the changes to HAProxy

### etcd Data Model

```
/cluster/nodes/<node_name>          → { name, ipv4, services[] }
/cluster/frontends/<app>/instances/<node>  → { node, ipv4, port }
/cluster/frontends/<app>/meta_data  → { publish: {port}, env_prefix, env }
/cluster/backends/<app>/instances/<node>   → { node, ipv4, port }
/cluster/backends/<app>/meta_data   → { publish: {port}, env_prefix, env }
/cluster/services/<app>/instances/<node>   → { node, ipv4, port }
/cluster/services/<app>/meta_data   → { publish: {port}, env_prefix, env }
```

Nodes register with the service types they need access to (`services`, `frontends`, `backends`). HAProxy uses the `publish.port` from metadata to expose services on the correct port on each worker node.

## Overlay Network (Cluster Mode)

The cluster uses **Flanneld** with **WireGuard** encryption for the overlay network:

- Flanneld manages subnet allocation, storing subnet-to-node mappings in etcd under `/coreos.com/network/subnets`
- Each node gets a subnet from which overlay IPs are assigned
- WireGuard provides encryption for all inter-node traffic on the overlay
- Overlay IPs are resolved from etcd (on the control node `etcd001`) during deployment and substituted into configuration files via `[%%nodeName.overlayIp%%]`
- What is read from etcd is checked. An entry is used only when its address is an IP address and its `PublicIP` belongs to a node of the cluster. Another entry is skipped with a `WARNING!` that shows it. When a node has two different overlay addresses, or two nodes have the same, the command stops with an error that names them: delete the wrong entry in etcd (`cluster etcd ctl`)

This allows services to communicate using stable overlay IPs regardless of the underlying network topology or datacenter location.

## Secrets System

Secrets flow through three stages:

```mermaid
stateDiagram
direction LR

action : nix-infra action
secret : nix-infra secrets store
local_secrets_enc : secrets/

state cli_deploy {
  local_secrets_dec : secrets/
  ssh
  systemd_credentials : systemd-credentials
}
cli_deploy : nix-infra deploy

action --> local_secrets_enc : encrypt
secret --> local_secrets_enc : encrypt

local_secrets_enc --> cli_deploy
local_secrets_dec --> ssh : decrypt
ssh --> systemd_credentials : encrypt

cli_deploy --> systemd
systemd --> application : decrypt
```

1. **Storage** — Secrets are encrypted in the nix-infra process with AES-256-GCM and stored in the `secrets/` directory as `nix-infra-secret/v2` files. The key comes from `SECRETS_PASS`. Older formats are still read, with a warning (see [SECRETS.md](./SECRETS.md#encryption)).
2. **Deployment** — During deploy, secrets are decrypted locally, sent over SSH, and re-encrypted on the target using `systemd-creds encrypt` into `/root/secrets/`.
3. **Runtime** — The NixOS modules of your project decide how a service gets a secret, for example with `LoadCredentialEncrypted=`, where systemd decrypts it when the service starts.

`deploy-apps` and `cluster init-node` read and check all secrets locally before they change a node (`prepareAppDeployments()`). The secrets that the node configuration no longer refers to are removed from a node only after `nixos-rebuild` succeeded there (`rebuildAndRemoveUnusedSecrets()`, `lib/secret_cleanup.dart`). See [SECRETS.md](./SECRETS.md) "Deployment Flow".

## Certificate Authority

nix-infra creates a local PKI for securing etcd communication:

1. **Root CA** — 4096-bit RSA key, self-signed certificate valid for 20 years
2. **Intermediate CA** — 4096-bit RSA key, signed by root CA, valid for 10 years
3. **Node certificates** — 2048-bit RSA keys signed by intermediate CA, valid for 5 years
   - **Client TLS certificates** — For client-to-etcd authentication
   - **Peer TLS certificates** — For etcd peer-to-peer communication (control nodes only)

The certificate chain (`ca-chain.cert.pem`) is deployed to `/root/certs/` on each node along with the node-specific key and certificate files. etcdctl commands use these certificates for all etcd communication.

Certificates include `subjectAltName` entries with the node's IP address and `127.0.0.1` for local access.

`renewCerts()` (`lib/certificates.dart`) issues new certificates next to the old ones: it works in a temporary folder in `ca/intermediate/`, checks the chain with `openssl verify`, and only then renames the files into place. The old ones move to `private/replaced/<date>-<serial>/`, and `putBackCerts()` undoes a renewal. `CertificateDeployment` (`lib/certificate_renewal.dart`) puts them on one node at a time, with a health check before and after, and `lib/certificate_info.dart` reads certificates. See the Cluster Guide, [Certificates](./CLUSTER.md#certificates).

## Container Registry

The registry node provides a private OCI container registry for distributing container images across the cluster:

```mermaid
stateDiagram

registry --> service : img/pkg
registry --> worker : img/pkg
registry --> ingress : img/pkg
```

`registry publish-image` loads an image file into the registry, and `registry list-images` shows what is there. The registry has no login: whoever is on the overlay network can replace an image.

Nodes can also trust the signing keys of a Nix store cache. Store each public key as a secret whose name starts with `nix-store.trusted-public-keys`; nix-infra puts them where `[%%nix-store.trusted-public-keys%%]` stands in the node type of a cluster node or in a node configuration. No command of nix-infra makes such a key.

## Service Topology (Cluster Mode)

The cluster uses a three-layer architecture:

```mermaid
stateDiagram

service: Services
worker: Workers
ingress: Ingress

service --> worker
worker --> ingress
ingress

state service {
  mongodb: MongoDB
  keydb: KeyDB
  elasticsearch: Elasticsearch
}

state worker {
  API: API / Backend
  APP: APP / Frontend
}

state ingress {
  reverse_proxy: Nginx
}
```

- **Services** — Stateful workloads (databases) on dedicated service nodes
- **Workers** — Stateless application containers on worker nodes
- **Ingress** — Nginx reverse proxy exposing the cluster to the internet

## MCP Servers

nix-infra includes three experimental MCP (Model Context Protocol) servers for AI-assisted infrastructure management:

- **nix-infra-cluster-mcp** — Inspects cluster infrastructure (node stats, systemd units, journalctl logs, etcd queries) and uploads files to the upload folder of a node
- **nix-infra-machine-mcp** — The same for standalone machine fleets, with CrowdSec (`cscli`) instead of the etcd queries
- **nix-infra-dev-mcp** — Project development (run tests, manage test environments, hash downloads)

The tools of the infrastructure MCPs that run a command on a node (`remote-command`, `systemctl`, `journalctl`, `cscli`, `etcd`) accept read-only commands only: each has a list of what it accepts, and the command is built from the checked words, never from the text of the caller. A command ends after 60 seconds (`--command-timeout=<seconds>`) and returns at most 1 MiB for each node (`--max-output=<bytes>`); the last line of the answer says when it was cut. See [MCP Server Safety](./SECURITY.md#mcp-server-safety).

So the infrastructure MCPs are not read-only: `file-upload` writes files, below `/root/uploads` on the node or the folder given at the start with `--upload-root=<absolute path>`. `file-upload` and `configuration-files` take local paths inside the project folder only, and refuse files that hold keys or passwords (`ssh/`, `secrets/`, `ca/`, `servers.yaml`, env files, key files). `configuration-files` reaches only the folders with the configuration (`app_modules/`, `modules/`, `node_types/`, `nodes/`, `cli/`, `__test__/`, and the files `configuration.nix` and `flake.nix`). See [File Upload](./SECURITY.md#file-upload).

The MCP servers take their SSH keys as the CLI does (see [SSH keys](#ssh-keys)): `SSH_KEY` and its key files, or a key map (`SSH_KEY_MAP_PATH`; then `SSH_KEY` is not required). A key map that cannot be read, or does not follow its schema, stops the start with `ERROR! SSH_KEY_MAP_PATH: <what is wrong>` on stderr; without `SSH_KEY` and without a key map the start stops with `ERROR! env-var SSH_KEY is missing`. `nix-infra-machine-mcp` and `nix-infra-cluster-mcp` take `--ssh-timeout=<seconds>` (default 10). It bounds the TCP connect, the SSH handshake and the login of each connection of a tool, each of them, and each request to the `ssh-agent`; it applies to every tool that connects, `etcd` and `file-upload` included. The CLI sets no timeout on the handshake and the login, and a request to the agent waits at most 30 seconds there. The tool `file-upload` takes local paths inside the project folder only (see [File Upload](./SECURITY.md#file-upload)).

`nix-infra-machine-mcp` and `nix-infra-cluster-mcp` connect only to machines whose host key is recorded in `known_hosts` of the project, and never write that file: run `nix-infra ssh-key record-host --target=<names>` first (see [Host keys](#host-keys)).

The dev MCP tools `test-runner` and `test-environment` take an optional `target`: `test-runner` for `run` and `reset`, `test-environment` for `create` and `status`. It is passed to `__test__/run-tests.sh` as the environment variable `TARGET`, never on the command line. Only letters, digits, `-` and `_` are accepted (at most 63 characters, the first a letter or digit); other values are refused, and no script is started. Without a target the tool does not set `TARGET` and the default of the script applies. `destroy` of `test-environment` takes no target. It refuses one, also a valid one, with `destroy takes no target: it always uses the default node of run-tests.sh`, and starts no script. So `destroy` always tears down the default node of the script. The responses of these operations, `get_output` and `list_sessions` show the target (null without one). A project's `run-tests.sh` must read the variable, for example `TARGET="${TARGET:-testnode001}"` instead of a fixed `TARGET=testnode001`.

The scripts of these two tools get a chosen set of variables, not the whole environment of the server; `--pass-env=<NAME,...>` at the start of `nix-infra-dev-mcp` adds names. `HCLOUD_TOKEN` and the passwords are not in the set: keep them in the `.env` of the project, or name them. See [Test Scripts](./SECURITY.md#test-scripts). The tool `nix-prefetch-url` downloads only `https` URLs from public addresses, at most 500 MiB in 5 minutes. See [`nix-prefetch-url`](./SECURITY.md#nix-prefetch-url).

All three servers write one line of JSON for each tool call to stderr, and with `--call-log=<file>` also to a file: the time, the server, the tool, `target`, `operation`, the outcome and the duration, but no command, path or answer. See [Call Log](./SECURITY.md#call-log). Only the protocol goes to stdout: `bin/mcp_server/utils/stdio_server.dart` sends every other output of the process, also of a package, to stderr. So start a server with `runMcpServer`, and do not make a transport of your own.

## Node Lifecycle

1. **Provision** — Create server and install NixOS
2. **Initialize** — Deploy base configuration and node type
3. **Register** — Add node to etcd (cluster mode only)
4. **Deploy** — Push application configurations and secrets
5. **Unregister** — Remove from etcd (cluster mode only)
6. **Destroy** — Destroy the server (cloud providers only)

## App Lifecycle (Cluster Mode)

1. **Register app** — Add app metadata to etcd
2. **Deploy app to node** — Upload app module and node config
3. **Register app instance** — Add instance endpoint to etcd
4. **Unregister app instance** — Remove instance from etcd
5. **Remove app from node** — Remove app configuration
6. **Unregister app** — Remove app metadata from etcd
