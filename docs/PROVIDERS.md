# Infrastructure Providers

nix-infra supports multiple infrastructure providers through a pluggable abstraction layer. Providers are auto-detected based on your project configuration, so the same CLI commands work regardless of where your servers run.

## Provider Auto-Detection

When you run any nix-infra command, the provider is selected automatically:

1. If `servers.yaml` exists in your working directory → **Self-Hosting** provider
2. If `HCLOUD_TOKEN` is set in `.env` or environment (the environment wins) → **Hetzner Cloud** provider
3. If neither is configured → error with instructions

If `servers.yaml` exists, it always takes precedence — even if `HCLOUD_TOKEN` is also set. This allows hybrid setups where some servers in `servers.yaml` delegate to Hetzner Cloud for dynamic IP resolution.

## Hetzner Cloud

The default cloud provider creates and manages servers on [Hetzner Cloud](https://www.hetzner.com/cloud).

### Setup

Add your Hetzner Cloud API token to the `.env` file in your project:

```sh
HCLOUD_TOKEN=your-hetzner-api-token
```

An `HCLOUD_TOKEN` exported in your shell overrides the `.env` value, so a token for another project is used instead. Unset it or use a separate shell. See [Configuration and `.env`](./ARCHITECTURE.md#configuration-and-env).

### Capabilities

| Feature | Supported |
|---------|:---------:|
| Create servers | ✓ |
| Destroy servers | ✓ |
| Placement groups | ✓ |
| SSH key management | ✓ |

### How It Works

When provisioning via Hetzner Cloud:

1. **Server creation** — New servers are created with Ubuntu 22.04 as the bootstrap OS via the Hetzner API
2. **SSH key registration** — Your SSH public key is automatically registered with Hetzner Cloud
3. **Placement groups** — For HA clusters, servers can be placed in spread placement groups to ensure they run on different physical hosts
4. **NixOS conversion** — After the Ubuntu server is ready, nixos-infect converts it to NixOS

> **Note:** nixos-infect no longer autodetects the hosting provider
> (upstream elitak#226). nix-infra therefore passes `PROVIDER=hetznercloud`
> to nixos-infect explicitly, per node. servers.yaml is the source of truth:
> servers with `provider: hetzner` get it, servers with a static `ip` do not.
> Servers created directly on Hetzner Cloud always get it. On Hetzner it
> sets `doNetConf=y`, which generates the `networking.nix` that the node
> configuration imports.

### Provisioning Example

```sh
nix-infra cluster provision \
  --node-names="worker001 worker002" \
  --machine-type=cx22 \
  --location=fsn1 \
  --nixos-version=24.11 \
  --placement-group=my-cluster
```

## Self-Hosted Servers

For existing servers, bare metal machines, or other cloud providers, use the self-hosting provider by creating a `servers.yaml` file in your project root.

### servers.yaml Format

```yaml
servers:
  web-server-1:
    ip: 192.168.1.10
    ssh_key: ./ssh/web-server-key
    description: Primary web server       # Optional
    username: root                         # Optional, defaults to 'root' (see below)
    metadata:                              # Optional, for your own use
      location: rack-1
      environment: production

  db-server-1:
    ip: 192.168.1.20
    ssh_key: /absolute/path/to/db-key
    description: Primary database server

  worker-1:
    ip: 10.0.0.5
    ssh_key: ./ssh/worker-key
```

### Field Reference

| Field | Required | Description |
|-------|:--------:|-------------|
| `ip` | Yes* | IP address or host name of the server (a cluster needs an IP address for its certificates). Required unless `provider` is set. |
| `ssh_key` | Yes | Path to SSH private key (relative to working directory or absolute). Its public key is `<ssh_key>.pub`, else derived from the private key. An entry of the key map (`SSH_KEY_MAP_PATH`, by name or `default`; see [SSH keys](./ARCHITECTURE.md#ssh-keys)) wins over `ssh_key`: the server is then reached with the key of the `ssh-agent` that the entry names, or not at all (an `unavailable` entry), and the file is not read. The field is still required. |
| `description` | No | Human-readable server description |
| `username` | No | Login name of the SSH connections that nix-infra makes itself (defaults to `root`). Leave it out: another name does not work for every command. The commands need root on the server and do not use `sudo`, and `provision`, `registry`, the deployment of secrets and the certificates of a cluster always log in as `root`. |
| `vpn` | No | Name of the VPN that you need to reach the server, or `true`. nix-infra does not connect to it; the MCP servers show it in the list of nodes. |
| `metadata` | No | Key-value pairs for your own organisation |
| `provider` | No* | Cloud provider name for dynamic IP resolution (e.g., `hetzner`). Mutually exclusive with `ip`. |

*Each server must have either `ip` or `provider`, but not both.

### Validation Rules

- Every server entry must have `ssh_key`
- Every server entry must have exactly one of `ip` or `provider`
- If `provider` is specified, the corresponding credentials must be available (e.g., `HCLOUD_TOKEN` for `hetzner`)
- `ip` must be an IP address or a host name
- The server name must be usable as a file name (no `/`, not `..`), and it, `username` and `ssh_key` cannot contain control characters
- Names and text fields must be text: put a value that YAML reads as a number or as `true`/`false` in quotes, such as `"001"`

A wrong entry stops every command with an error that names the server and the field. A server from the Hetzner API is checked too: it must have a public IPv4 address, and a name that is usable as a file name.

### Capabilities

| Feature | Supported |
|---------|:---------:|
| Create servers | ✗ |
| Destroy servers | ✗ |
| Placement groups | ✗ |
| SSH key management | ✗ (managed manually) |

The `provision` command still works with self-hosted servers — it converts the existing OS to NixOS via nixos-infect. It lists the machines and asks first, and it stops when a machine runs NixOS already (see [Existing machines](./FLEET.md#existing-machines)). You just can't create or destroy servers through nix-infra.

## Hybrid Mode

You can mix self-hosted servers with cloud-managed servers in the same `servers.yaml`. Servers with a `provider` field get their IP address resolved dynamically from the cloud provider API at runtime.

### Example: Static + Cloud-Managed

```yaml
servers:
  # Self-hosted server with static IP
  db-server-1:
    ip: 192.168.1.20
    ssh_key: ./ssh/db-key
    description: On-premise database server

  # Cloud-managed server — IP resolved from Hetzner API
  web-server-1:
    provider: hetzner
    ssh_key: ./ssh/cloud-key
    description: Hetzner Cloud web server

  # Another cloud-managed server
  worker-1:
    provider: hetzner
    ssh_key: ./ssh/cloud-key
    description: Hetzner Cloud worker
```

When using hybrid mode, you also need the cloud provider credentials in your `.env`:

```sh
HCLOUD_TOKEN=your-hetzner-api-token
```

An `HCLOUD_TOKEN` exported in your shell overrides the `.env` value, so a token for another project is used instead. Unset it or use a separate shell.

The cloud-managed servers must already exist in Hetzner Cloud — the self-hosting provider does not create them. This mode is useful when you want to manage a mix of on-premise and cloud servers from a single configuration, or when migrating between providers.

## VMware Provisioning

For VMware environments, nix-infra supports a mutation system that customises the nixos-infect process. Mutations are alternative install scripts hosted in the [nixos-infect repository](https://github.com/jhsware/nixos-infect/tree/ki-dev/mutations).

### Usage

Pass the `--mutation` flag during provisioning, with the commit of nixos-infect that has the mutation, and the SHA-256 of the mutation at that commit. Mutations are not part of the version that nix-infra pins, so read the script first:

```sh
commit=<full commit hash, 40 characters>
curl -fsSL "https://raw.githubusercontent.com/jhsware/nixos-infect/$commit/mutations/nixos-infect-vmware" | shasum -a 256

nix-infra fleet provision \
  --node-names="vmware-server-1" \
  --nixos-version=24.11 \
  --machine-type=none --location=none \
  --mutation=nixos-infect-vmware \
  --infect-commit=$commit \
  --infect-sha256=<SHA-256>
```

A self-hosted server does not use the values of `--machine-type` and `--location`, but `provision` stops without the two options.

### How Mutations Work

During normal provisioning, `installNixos()` downloads the pinned nixos-infect script, checks its SHA-256 and executes it. When `--mutation` is specified, it does the same with the mutation script from `https://raw.githubusercontent.com/jhsware/nixos-infect/<commit>/mutations/<mutation-name>`. A mutation that downloads nixos-infect from `NIXOS_INFECT_URL` gets it from the same commit (see [Security — Install Scripts](./SECURITY.md#install-scripts)).

The mutation script is applied with the `--apply` flag, which modifies the nixos-infect behavior for the target environment (e.g., VMware-specific disk layout, drivers, or boot configuration).

**Important:** With a mutation, `provision` does not check afterwards whether the servers run NixOS, and it does not try again. The install script reboots a server when every step worked (not with `--debug`). When the install failed, the command prints an error but exits with code 0, except after a wrong SHA-256. So look for `NIX_INFRA_OK <node>` in the output, and check the server yourself before you go on.

## Supported Base Images

The self-hosting provider works with servers running any of these distributions. nixos-infect converts them to NixOS during provisioning:

| Base Image | Verified System | Provisioning Time | Status |
|------------|----------------|-------------------|:------:|
| ubuntu-22.04 | Ubuntu 22.04.5 LTS | 2m 37s | ✓ |
| ubuntu-24.04 | Ubuntu 24.04.3 LTS | 2m 22s | ✓ |
| debian-11 | Debian GNU/Linux 11 (bullseye) | 2m 00s | ✓ |
| debian-12 | Debian GNU/Linux 12 (bookworm) | 2m 08s | ✓ |
| centos-stream-9 | CentOS Stream 9 | 2m 06s | ✓ |
| centos-stream-10 | CentOS Stream 10 (Coughlan) | 2m 11s | ✓ |
| rocky-9 | Rocky Linux 9.7 (Blue Onyx) | 2m 11s | ✓ |
| rocky-10 | Rocky Linux 10.1 (Red Quartz) | 2m 18s | ✓ |
| alma-9 | AlmaLinux 9.7 (Moss Jungle Cat) | 2m 15s | ✓ |
| alma-10 | AlmaLinux 10.1 (Heliotrope Lion) | 2m 11s | ✓ |
| opensuse-15 | openSUSE Leap 15.6 | 2m 00s | ✓ |

Hetzner Cloud servers are bootstrapped with Ubuntu 22.04 by default.

## SSH Configuration

The nix-infra SSH library (dartssh2) requires specific MAC algorithms that differ from the NixOS defaults. After provisioning, make sure your NixOS configuration includes compatible SSH settings:

```nix
services.openssh.settings.Macs = [
    "hmac-sha2-512-etm@openssh.com"
    "hmac-sha2-512"                  # Required for dartssh
    "hmac-sha2-256-etm@openssh.com"
    "hmac-sha2-256"                  # Required for dartssh
    "umac-128-etm@openssh.com"
  ];
```

This is typically included in the base `configuration.nix` template, but if you encounter SSH connection issues, verify these settings are present.

### Host Keys

nix-infra records the host key of each server in `known_hosts` in the project folder, by its address, and refuses a server that shows another key later (see [Security — Host Keys](./SECURITY.md#host-keys)). Commit the file: it holds no secret.

- **Hetzner Cloud:** `provision` forgets an old key of the address of a server that it has just created, and `destroy` forgets the key of a server that it destroyed. The first connection of `provision` records the new key and prints its fingerprint. That connection is not checked, so compare the fingerprint in the console of Hetzner.
- **Self-hosted servers:** the key stays when `provision` installs NixOS on a server in `servers.yaml`. After you reinstalled a server yourself, or gave its address to another one, run `nix-infra ssh-key forget-host --target=<name>`.
- **A server that you add to `servers.yaml`:** run `nix-infra ssh-key record-host --target=<name>`, and compare the fingerprint. The MCP servers do not connect before that.

## Mixed Environments and Migration

You can migrate between providers or use multiple providers simultaneously:

- **Cloud to self-hosted:** Once a Hetzner Cloud server is provisioned and running NixOS, you can add it to `servers.yaml` with a static IP and remove the Hetzner Cloud dependency
- **Self-hosted to cloud:** Create new servers on Hetzner Cloud and gradually migrate workloads
- **Hybrid operation:** Use `servers.yaml` with both static IPs and `provider: hetzner` entries for a mixed fleet

The provider is selected per-project based on the configuration files present. Different projects can use different providers independently.
