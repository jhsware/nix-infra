# Security

This document describes nix-infra's security model, encryption mechanisms, trust boundaries, known limitations, and areas for improvement. It aims to be transparent and honest — understanding what is and isn't protected helps you make informed decisions about your infrastructure.

## Security Model Overview

nix-infra is an SSH-based configuration management tool. Like Ansible, Terraform with SSH provisioners, or NixOps, it assumes **root SSH access** to all managed nodes. The operator's workstation is the trust anchor — whoever has access to the project directory and the secrets password controls the infrastructure.

This means:

- The local project directory contains sensitive material (CA keys, encrypted secrets, SSH keys)
- The files key (`SECRETS_PASS`) unlocks all encrypted secrets
- All remote operations need root over SSH. Another `username` for a machine in `servers.yaml` does not change that (see the [field reference](./PROVIDERS.md#field-reference))
- There is no multi-user access control — a single operator (or CI pipeline) manages the fleet

This is appropriate for small-to-medium self-hosted infrastructure. If you need multi-tenant access control, audit logging, or role-based permissions, you'll need additional tooling on top of nix-infra. The MCP servers write a line for each tool call (see [Call Log](#call-log)); the CLI keeps no record.

## Transport Security

All communication between the operator's workstation and managed nodes uses SSH. There is no unencrypted management traffic.

**SSH connections** are established using the [dartssh2](https://pub.dev/packages/dartssh2) library (4.5) and, for `provision`, `registry` and the deployment of secrets, the program `ssh`, with a key file or with a key of an `ssh-agent` (see [Keys from an ssh-agent](#keys-from-an-ssh-agent)). Both check the host key of the machine before the login (see [Host Keys](#host-keys)). All remote commands, file transfers (SFTP), and port forwarding use SSH tunnels. dartssh2 no longer offers SHA-1 key exchange, the `ssh-rsa` host key signature and CBC ciphers; an old SSH server that offers only these refuses the connection, and the error names the failed handshake (for example `No matching key exchange algorithm`).

**WireGuard** encrypts the overlay network between nodes. The Flanneld overlay network uses WireGuard tunnels, so the traffic between application services on different nodes is encrypted in transit even on shared networks. The traffic of etcd does not use the overlay.

**TLS** secures etcd communication. Both client-to-server and peer-to-peer etcd traffic use mutual TLS with certificates issued by the project's own certificate authority. It is the only protection of etcd unless you limit its ports (see [etcd](#etcd)).

## Secrets at Rest

Secrets are stored locally in the `secrets/` directory as `nix-infra-secret/v2` files, encrypted in the nix-infra process with AES-256-GCM (the file header is authenticated). See [SECRETS.md](./SECRETS.md#encryption) for the format.

Key properties:

- The key is `SECRETS_PASS`: a generated files key (`nisk1_...`, HKDF-SHA256, recommended) or a password (PBKDF2-HMAC-SHA256, 600000 iterations)
- A wrong key or a modified file makes decryption fail; a damaged secret stops the deployment of the node instead of being skipped
- Files are written atomically (temporary file, read back and checked, rename); the value is never written to disk in plaintext
- File permissions are set to mode `400` (owner read-only)
- nix-infra creates the `secrets/` directory with mode `700`. It does not change the mode of a directory that exists, for example one from a project template: run `chmod 700 secrets` there

**Files made before 0.18.0-beta are not encrypted.** Earlier versions ran `openssl enc -pbkdf2 -a` without a cipher, which only encodes the value as base64. nix-infra still reads these files, and OpenSSL files (which have no protection against changes), and prints a warning; a coming release will refuse both formats unless a flag allows them. Convert them with `nix-infra secrets migrate`, and rotate the values if the folder was ever committed, copied or shared. See [Migrating existing secrets](./SECRETS.md#migrating-existing-secrets).

**The `secrets/` directory must stay ignored in git.** The project templates have `secrets/*` in `.gitignore`. Secret files are not meant for version control: legacy files are readable by anyone, and v2 files are only as strong as the key.

The files key (`SECRETS_PASS`) is typed interactively at each command invocation (what you type is not shown), set as an environment variable, or read from `.env`; the environment wins over `.env` (see [SECRETS.md](./SECRETS.md#the-key-secrets_pass)). See [Known Limitations](#known-limitations) for the implications of this.

## Secrets in Transit

When deploying secrets to nodes, the decrypted secret value is **piped via stdin** through an SSH tunnel. This is a deliberate design choice — during deployment a secret never appears in command-line arguments, where it could be visible via `ps` on either the local or remote machine.

```
stdin → SSH tunnel → systemd-creds encrypt - /root/secrets/<name>
```

This is not true for a value that you put on the command line yourself: `secrets store --secret=<value>`, `action --env-vars` and `action --cmd` are visible via `ps` (for `action --cmd` also on the node) and stay in your shell history. Use `--secret-file` or stdin to store a secret, and let `action.sh` read a deployed secret: see [Storing Secrets](./SECRETS.md#storing-secrets) and [Using Secrets in Actions](./SECRETS.md#using-secrets-in-actions).

## Secrets at Runtime

Secrets are encrypted on the remote node using `systemd-creds encrypt` and stored in `/root/secrets/`. The key is a secret of the host on its disk, together with the TPM of the machine when it has one, so a copied file cannot be decrypted on another machine. Root on the node can decrypt all of them.

**How a service gets a secret** is decided by the NixOS modules of your project; nix-infra makes no service configuration. Use `LoadCredentialEncrypted=`: systemd then decrypts the secret for that service only (the [netrc module](./SECRETS.md#setup) is an example). A module that hands a secret on as an environment variable or an argument of a program, as the container module of the cluster template does with `podman run -e`, shows it to more processes. See `lib/analysis/SYSTEMD_CREDENTIALS_ANALYSIS.md` for the background.

## Certificate Authority (PKI)

nix-infra creates a local PKI for etcd TLS communication:

### Hierarchy

```
Root CA (4096-bit RSA, 20-year validity)
└── Intermediate CA (4096-bit RSA, 10-year validity)
    ├── TLS certificates (2048-bit RSA, 5-year validity)
    └── Peer certificates (2048-bit RSA, 5-year validity)
```

### Certificate Types

- **TLS certificates** — Used for etcd client-to-server communication. Each node gets its own certificate with `subjectAltName` set to the node's IP address and `127.0.0.1`.
- **Peer certificates** — Used for etcd cluster-to-cluster replication. Same per-node issuance with IP-based SANs.

### Key Protection

- Root CA key is AES-256 encrypted with a password (`CA_PASS`)
- Intermediate CA key is AES-256 encrypted with a separate password (`INTERMEDIATE_CA_PASS`)
- Private keys are stored with mode `400`
- The `private/` directories are mode `700`
- CA chain certificates are deployed to `/root/certs/` on cluster nodes with mode `400`
- The keys of the nodes are not encrypted, neither in `ca/intermediate/private/` on your computer nor on the node. The keys that a renewal replaced are in `ca/intermediate/private/replaced/`

### Life Time and Renewal

`nix-infra cluster certs list` shows the end date of every certificate, and `nix-infra cluster certs renew` replaces those of the nodes, one node at a time. A renewal does not revoke the old certificate. See the Cluster Guide, [Certificates](./CLUSTER.md#certificates).

## Network Security

The files of your project decide which ports are open and where a service listens. This section describes the templates [nix-infra-ha-cluster](https://github.com/jhsware/nix-infra-ha-cluster) and [nix-infra-machine](https://github.com/jhsware/nix-infra-machine) as they were on 2026-12-23. Your project may differ, so check your own files. The source of each statement is in the [analysis of the cluster PKI, etcd and the firewall](./analysis/2026-12-23-cluster-pki-and-etcd.md).

### Open Ports

The NixOS firewall is on in both templates. nix-infra itself makes no firewall at the cloud provider.

| Machine | Open on the public address, for every source |
|---|---|
| all | TCP 22 (SSH, login with a key only) |
| control nodes of a cluster | TCP 2379 and 2380 (etcd) |
| ingress nodes of a cluster, and the example node of the machine template | TCP 80 and 443 (Nginx) |

In a cluster, the ports of containers and of the registry are open on the overlay network only, so application services are not directly reachable from the internet. Traffic from outside passes through Nginx on an ingress node.

### Overlay Network

In cluster mode, application services communicate over an encrypted overlay network:

- **Flanneld** manages IP allocation and routing between nodes
- **WireGuard** encrypts all overlay traffic
- Each node gets a subnet from the overlay address space
- The control nodes are not part of it: they run only etcd
- The registry on the overlay has no login and no TLS of its own. Whoever is on the overlay can replace an image in it

### etcd

etcd does **not** run on the overlay network, which itself depends on etcd. It listens on all addresses of the control nodes, and the nodes reach it on the main address, which is the public one on Hetzner.

- **What protects it:** mutual TLS. Without a certificate of the project's certificate authority nobody gets in.
- **What does not:** etcd has no users and no roles. The certificate and key of **any** node of the cluster give full control of etcd, and with it of the service routing and the overlay network, from every address that can reach port 2379.
- **The keys on a control node:** the cluster template gives etcd its private keys as Nix paths, and Nix copies such files to `/nix/store`, where every user of that node can read them.

**Limit the ports yourself:** TCP 2379 to the addresses of all nodes, and TCP 2380 to the control nodes, for example with a firewall in the Hetzner console. Such a firewall blocks everything that it does not allow, so allow TCP 22 as well. Change it when you add or destroy a node.

### Service Mesh

- Each cluster node runs its own HAProxy, which listens on `127.0.0.1` only
- confd reads the registered services from etcd and reconfigures HAProxy. It writes the values from etcd into the configuration without a check, so a node that can write to etcd can change it
- HAProxy reaches the services of other nodes over the overlay network

## SSH Key Management

`init` and `ssh-key create` make an Ed25519 key pair for the login to the machines:

```
ssh-keygen -t ed25519 -N '' -C <email> -f ssh/<key-name>
```

Key details:

- Keys are stored in the project's `ssh/` directory. A file that exists is never replaced
- **The private key file is not encrypted.** nix-infra cannot use a key file with a passphrase, so whoever can read the file can log in to the machines. To keep the key out of a file, use an `ssh-agent` (see below)
- RSA keys of older versions (2048 bits) keep working
- For Hetzner Cloud, public keys are registered with the cloud provider API. When Hetzner has another key under the same name, `provision`, `ssh-key add` and `ssh-key remove` stop and show both fingerprints: a new server would trust that other key
- For self-hosted servers, keys must be manually deployed
- The keys of the machines are checked at every connection, see [Host Keys](#host-keys)
- When other users of the computer can access a private key file or the key map, nix-infra prints a warning with the `chmod 600` to run, and goes on. The program `ssh`, which `provision`, `registry` and the deployment of secrets use, refuses such a private key file

**Which keys a machine sees.** nix-infra offers a machine only the key that was chosen for it (see [SSH keys](./ARCHITECTURE.md#ssh-keys)): not the other keys of a running agent, and not the default keys in `~/.ssh`. The agent is never forwarded. One exception: the program `ssh` reads your `~/.ssh/config`, because machines behind a jump host need it, so an `IdentityFile` there for the same host may still be offered.

### Keys from an ssh-agent

With a key map (`SSH_KEY_MAP_PATH`, see [SSH keys](./ARCHITECTURE.md#ssh-keys)) a machine that the map names is reached with a key that stays in an `ssh-agent` (`SSH_AUTH_SOCK`); nix-infra asks the agent to sign. sysops fills such agents from its vault and sets the key map for each terminal or agent session.

**What nix-infra guarantees in agent mode**

- It never reads, holds or writes a private key. It holds a socket path and public keys.
- It uses the agent only for a machine that the key map names. It never offers every key of the agent to a machine: `ssh` runs with `IdentitiesOnly=yes` and the one public key of the machine, and the agent is never forwarded.
- It never falls back to another key after a failure.
- An MCP tool result, and the stderr of an MCP server, never show where the socket, the key map or a key file is.

**What it does not guarantee**

| Limit | Why |
|---|---|
| A process of the same UNIX user can use the agent while it runs. | The socket is a file of that user. The key cannot be copied out, but it can be asked to sign. |
| Whoever may use the key of a machine is root on it. | nix-infra logs in as root. The MCP tools allow less (see [MCP Server Safety](#mcp-server-safety)), but they do not protect the key from a process that can use the agent. Which machines a caller reaches is decided by the keys in its agent. |
| The first connection to a machine is not checked. | The host key is recorded then, and checked afterwards (see [Host Keys](#host-keys)). An attacker in the network path at that moment cannot learn the key and cannot use the signature for another connection, but nix-infra would talk to the wrong machine and could send it files and secrets. |
| A key map without a `default` does not limit a caller to the machines that it names. | Every other machine uses its key file, when there is one. Set a `default`, for example `{ "unavailable": "not in the key map" }`, to stop that. |
| A key file is not encrypted, also when a key map is used. | Whoever can read the file can use the key. nix-infra warns when other users of the computer can access it. |
| A file tool of an agent session of sysops can read the key map and learn the path of the socket. | sysops sets no deny rules for the file tools. The key map holds fingerprints only, and a file tool cannot connect to a socket. |

Tested with the `ssh-agent` of OpenSSH and RSA 2048 and Ed25519 keys; RSA signs with `rsa-sha2-512`. A request to the agent waits at most 30 seconds in the CLI, and at most `--ssh-timeout` in the MCP servers. Certificates, hardware tokens and keys that ask for a confirmation (`ssh-add -c`) are not tested.

## Host Keys

A host key shows that a machine is the one that nix-infra reached before. nix-infra records the host keys in the file `known_hosts` in the project folder, in the format of OpenSSH, by the address of the machine, and checks them at every connection before the login. Your own `~/.ssh/known_hosts` is neither read nor written.

| | CLI | MCP servers |
|---|---|---|
| No key is recorded for the machine | records the key and prints its fingerprint | refuse with `No host key is recorded for <name>. Run: nix-infra ssh-key record-host --target=<name>`, and do not contact the machine |
| The recorded key | connects | connect |
| Another key | stops before the login; the error shows both fingerprints | the same |

`nix-infra-machine-mcp` and `nix-infra-cluster-mcp` never write the file, and no option changes that.

**The first connection is not checked.** Record the key and compare it:

```bash
nix-infra ssh-key record-host --target="web-1 web-2"
```

It prints the type and the fingerprint of each key and does not log in. Then open the console of the provider (or sit at the machine), so that you do not go through the same network path, and run this for the type that was printed:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

The two `SHA256:...` texts must be the same. If they are not, run `forget-host` for the machine and do not deploy to it.

**Commit `known_hosts`.** It holds public keys and addresses, and no secret. With the file in version control, another computer, a CI job and the MCP servers check the same keys, and a change of a key is seen in the diff. `.known_hosts.lock` is an empty file that keeps two commands from writing at the same time: add it to `.gitignore`.

**When a key has changed**, either the machine was reinstalled, or someone answers in its place. Compare the offered fingerprint as above. If the machine was reinstalled, forget the old key; the next connection of the CLI records the new one:

```bash
nix-infra ssh-key forget-host --target=web-1
```

nix-infra forgets a key itself in two cases only: `provision` for a server that it has just created (the cloud provider may give it the address of an old one), and `destroy` for a server that it destroyed. The key of a machine in `servers.yaml` stays, also when `provision` installs NixOS on it.

A line of `known_hosts` that cannot be read stops every connection of the project with an error that names the line: correct or remove it.

## Install Scripts

`provision` runs two scripts as root on a machine to install NixOS: `nixos-infect`, from the [fork of nix-infra](https://github.com/jhsware/nixos-infect), and the install script of Nix. Each release of nix-infra pins both (`lib/nixos_infect.dart`):

- `nixos-infect` at one commit, with its SHA-256;
- one version of the Nix installer, with its SHA-256. That script itself checks the SHA-256 of the Nix archive that it downloads.

The node downloads both files over HTTPS into a temporary folder and compares the SHA-256 before it runs anything. When a download fails or a hash is wrong, the node prints `NIX_INFRA_FAIL <node>: <reason>` and is not changed. After a wrong hash `provision` stops with an error that names the nodes, and does not try again. A push to `nixos-infect` has no effect until a release moves the pin (see `RELEASING.md`).

**Another version.** To test a change of `nixos-infect`, or to use a mutation, name the commit and the SHA-256 yourself. Read the script at that commit first: it runs as root.

```bash
commit=<full commit hash, 40 characters>
curl -fsSL "https://raw.githubusercontent.com/jhsware/nixos-infect/$commit/nixos-infect" | shasum -a 256
nix-infra fleet provision ... --infect-commit=$commit --infect-sha256=<SHA-256>
```

A mutation (`--mutation=<name>`, the file `mutations/<name>`) is not part of the pin and always needs both options. `provision` prints which version it uses, and whether it is the pinned one.

**What the pin does not cover**

- The NixOS channel. `--nixos-version=25.11` installs the newest state of that release at the time of the install. Nix checks the signatures of the packages from the binary cache.
- The packages that `nixos-infect` installs with the package manager of the old system when a program is missing, such as `bzip2`.
- The copy of `nixos-infect` that the mutation `nixos-infect-vmware` downloads itself. nix-infra tells it to use the commit of the mutation, but its SHA-256 is not compared.

## Releases

The README shows [how to check a download](../README.md#check-a-download). This section describes the releases after 0.17.0-beta. On 2026-12-23 there is none yet, and the workflow that makes `SHA256SUMS` and the build provenance is not in the repository yet. 0.17.0-beta and earlier have only the signature of the macOS package.

| Check | Proves | Does not prove |
|---|---|---|
| `SHA256SUMS`, for all files | The download is complete and is the file of the release | Who made the file. The sums are in the same place as the files, so whoever can change the release can change both |
| Build provenance of the four Linux binaries (`gh attestation verify`) | A GitHub workflow of this repository built exactly this file, from the tag that you name. The signature is made for the workflow run, and there is no signing key that could be stolen | That the source is good. Someone who can push a tag and start a workflow in this repository gets a valid signature for their own code |
| Signature and notarisation of the macOS package (`spctl`) | The package comes from the holder of an Apple Developer ID certificate, was not changed since, and Apple's scan found no known malware in it | Which source it was built from. It is built on the computer of the publisher |

**What goes into a build.** The packages are those of `pubspec.lock`, with their hashes (`dart pub get --enforce-lockfile`). The Linux workflow names its actions by commit and its version of the Dart SDK; the SDK is downloaded over HTTPS, and its hash is not compared. The tests and the build run in a job that cannot write to the repository or sign.

**The macOS build** (`build.sh release-macos`) stops when the working tree is not clean or the commit does not have the tag of the version. That protects the publisher from mistakes; you cannot check it from outside.

**Entitlement.** The macOS programs are signed for the hardened runtime of macOS with one exception, `com.apple.security.cs.allow-unsigned-executable-memory` (`bin/entitlements.plist`): they may make memory that is writable and executable, which makes a memory error easier to exploit. Whether a compiled Dart program needs it has not been tested yet.

## MCP Server Safety

nix-infra includes experimental MCP (Model Context Protocol) servers for AI-assisted infrastructure management. These have deliberate safety restrictions:

### The Tool `remote-command`

The tool runs read-only diagnostic programs as root. The text of the caller is only checked, never sent: the command that runs on the node is built from the checked words, each one quoted (`bin/mcp_server/utils/remote_command_builder.dart`).

**Allowed programs.** Each has a rule in `bin/mcp_server/utils/remote_command_rules.dart` that names its options and what its other words may be. Anything else is refused.

- System: `uname`, `hostnamectl` (status only), `uptime`, `who`, `w`, `last`, `id`, `whoami`, `printenv`
- Processes: `ps`, `top` (`-b -n <1 to 3>`), `pgrep`, `pstree`
- Memory and CPU: `free`, `vmstat`, `iostat`, `mpstat` (no numbers, or `<delay> <count>`), `nproc`
- Disk: `df`, `du`, `lsblk`, `findmnt`, `lsof`, `fuser`
- Network: `ip` (`addr`, `link`, `route`, `neigh`, `rule`, with `show` or `list`), `ss`, `netstat`, `ping` (`-c <1 to 10>`), `nslookup`, `dig`, `arp`
- Logs and files: `systemctl` and `journalctl` (with the rules of the tools of that name, below), `dmesg`, `cat`, `tail`, `ls`, `locate`, `which`, `whereis`, `stat`, `lsattr`
- Hardware: `lscpu`, `lsmem`, `lspci`, `lsusb`, `dmidecode`, `sensors`

**The only operator is `|`**, between allowed programs. `;`, `&`, `&&`, `||`, redirects, `$`, backticks, parentheses and line breaks are refused, also inside quotes: make a separate call for each command. Wildcards are refused in paths. Write the value of a short option as a word of its own (`-n 5`, not `-n5`).

**Files.** `cat` and `tail` read files below `/etc/nixos` and `/var/log`, and `/proc/cpuinfo`, `meminfo`, `loadavg`, `mounts` and `pressure/*`. The node checks the real path, so a symbolic link that leads out of these folders is refused.

**What the rules keep out.** A rule lets no program write, change the machine, start another program, read the environment of a process or run without end. Some cases that are easy to miss when you add a rule:

| Refused | Why |
|---|---|
| `ip ... dev <name>` when the device does not exist, and `dev` in a filter of `ss` | for an unknown name the kernel loads the module with that name |
| `df /dev/<name>` | `df` opens it, and to open `/dev/watchdog` can restart the machine |
| `ps e`, `ps -C` | they can show the environment of processes |
| `tail` with more than 99999 lines; `{`, or two of `+ * ?` in a row, in a pattern of `pgrep` | they can fill the memory |

### The Tools `systemctl`, `journalctl`, `cscli` and `etcd`

These tools run one read-only command. The text of the caller is only checked, never sent: the command that runs on the node is built from the checked parts, and each part is one quoted word (`bin/mcp_server/utils/strict_command.dart`).

- **Characters.** Line breaks and other control characters, `;`, `|`, `&`, `<`, `>`, `$`, the backtick, `(` and `)` are refused anywhere, also inside quotes. A backslash is accepted only inside single quotes. A command has at most 4096 characters.
- **Sub-commands.** Only the read-only ones on the list of each tool. `etcd` refuses `watch`, which can start a program and does not end, and `check`, which writes test data. `systemctl` refuses `help`, which starts `man`.
- **Options.** Only those on the list of each tool, by their exact names: an abbreviated option (`--foll`), an unknown one and a bare `--` are refused. Write the value of a short option as a word of its own (`-n 50`, not `-n50`).
- **Options that are left out** do not end, write, or reach another place. Examples:

| Tool | Refused options |
|---|---|
| `systemctl` | `--host`, `--machine`, `--root`, `--image` |
| `journalctl` | `--follow`, `--cursor-file`, `--file`, `--directory`, `--root`, `--image`, `--machine`, `--vacuum-*`, `--rotate`, `--lines=all` |
| `cscli` | `--config`, `--url`; `--file`, `--dsn` and `--crowdsec` of `explain`; `--key` and `--output` of `config show`, which show the password of the database |
| `etcd` | `--endpoints` (the node would show its client certificate to an address that the caller chose), and the options for certificates, login and discovery |

`journalctl` returns at most 1000 lines unless the caller gives `--lines`. A refused call returns an error that names the character or the option, and no node is contacted.

The tools limit what a caller can change, not what it can read: logs, unit files and the keys in etcd may hold sensitive data.

### Time and Output Limits

A command of an MCP tool ends after 60 seconds and returns at most 1 MiB (stdout and stderr together), for each node. This applies to `remote-command`, `systemctl`, `journalctl`, `cscli`, `etcd` and `system-stats`. The last line of the answer says when a limit was reached: `[nix-infra: stopped after 60 s]` or `[nix-infra: output cut at 1048576 bytes]`.

- `--command-timeout=<seconds>` and `--max-output=<bytes>` of `nix-infra-machine-mcp` and `nix-infra-cluster-mcp` change the limits. A value that is not a positive whole number stops the start with `ERROR! ...` and exit code 2.
- The node ends the command itself (`timeout` of coreutils, with KILL 5 seconds after TERM), so no process stays behind when the connection breaks.
- The CLI has no such limits.

### File Upload

The MCP tool `file-upload` takes local paths inside the project folder (`--project-dir`) only, and writes only below one folder on the node. Without these limits an agent session could copy a key file of the server user or the project to a machine and read it there, or replace the system configuration of a node.

**What may be uploaded** (`bin/mcp_server/utils/project_path.dart`)

- A path is relative to the project folder, not to the current folder of the MCP server. Absolute paths, `..`, control characters, and hidden files and folders (`.env`, `.git`) are refused.
- These files are refused, in any letter case:

| Refused | Why |
|---|---|
| the folders `ssh/`, `secrets/` and `ca/` at the top of the project (`modules/ssh/` is allowed) | SSH keys, encrypted secrets, and the TLS keys of the nodes, which are not encrypted |
| `servers.yaml`, `servers.yml` | the addresses and login names of the machines |
| `env`, `*.env`, the file given with `--env` | passwords and tokens |
| `*.key`, `*.pem`, `*.p12`, `*.pfx`, `id_rsa*`, `id_ed25519*`, `id_ecdsa*` | keys |
| the key map (`SSH_KEY_MAP_PATH`) | which key each machine uses |
| a file with the header of a private key in it (`-----BEGIN ... PRIVATE KEY-----`), under any name | keys |

- Paths are checked after the symbolic links are resolved, by path segments: a symbolic link that leads out of the project folder, to a hidden file, or to one of the refused files is refused.
- In an uploaded folder every entry is checked: a hidden entry is skipped, any other refused entry refuses the whole call.

**Where it is written** (`bin/mcp_server/utils/remote_path.dart`)

- `remote_path` is the upload root or a folder below it, as an absolute path without `..`. The upload root is `/root/uploads`, or the folder that `nix-infra-machine-mcp` and `nix-infra-cluster-mcp` are started with: `--upload-root=<absolute path>`. A value that is not an absolute path, or is `/`, stops the start with `ERROR! ...` and exit code 2. The description of the tool names the upload root.
- The real path of every folder and file is checked on the node before it is made or written: a symbolic link that leads out of the upload root stops the upload to that node. The upload root itself may be a symbolic link.
- The CLI commands `fleet upload` and `cluster upload` do not have these limits.

All paths are checked before a machine is looked up or contacted (except for the links on the node), and an error names only the path that the caller gave, or a path below it.

### Configuration Files

The MCP tool `configuration-files` lists, reads and searches `__test__/`, `app_modules/`, `modules/`, `node_types/`, `nodes/`, `cli/`, `configuration.nix` and `flake.nix` of the project folder. It follows the same rule as `file-upload` for local paths, and the real path must be in one of these places: a symbolic link that leads out of them is refused. `list-content` and `search-text` leave refused files out, with one exception: `list-content` shows the name and the size of a file that is refused only because of the private key in it. The search pattern is always read as text or a regular expression, never as an option of `grep`.

### `nix-prefetch-url`

The tool `nix-prefetch-url` of `nix-infra-dev-mcp` downloads a URL that the caller chooses (`bin/mcp_server/utils/https_download.dart`):

- Only `https` URLs without a user name or password. It follows at most 5 redirects, and checks the target of each one in the same way.
- Only public addresses: a host with an address of this computer, of a private or link-local network, or of another reserved range is refused. The name is looked up once, and the tool connects to the address that it checked. It therefore uses no proxy (`https_proxy` has no effect).
- At most 500 MiB and 5 minutes. With `unpack`, the content of the archive may have at most 2 GiB. The time limit is for the download, not for the unpacking.
- The body is hashed as it arrives, or written to a temporary folder for `unpack`, which is removed afterwards. While an archive is hashed, each of its files is read into memory, one at a time.

The caller sees the hashes, the size and the error, not the content. The URL itself reaches the server that it names, so a caller can send data out in it.

### Test Scripts

`test-runner` and `test-environment` of `nix-infra-dev-mcp` run `__test__/run-tests.sh` of the project as your user, and the caller reads its output. The script does not get the whole environment of the server, only these variables (`bin/mcp_server/utils/script_environment.dart`):

- `PATH`, `HOME`, `USER`, `LANG`, `LC_*`, `TMPDIR`, `TERM`, `SSH_AUTH_SOCK`, and `NIX_*` (`NIX_INFRA` included);
- settings that are not secret: `WORK_DIR`, `NIXOS_VERSION`, `TEMPLATE_REPO`, `TEMPLATE_REPO_BRANCH`, `SSH_KEY`, `SSH_KEY_MAP_PATH`, `SSH_EMAIL`, `CTRL_NODES`, `MACHINE_TYPE`, `NO_TEARDOWN`, `ENV`, `CERT_*`;
- `TARGET`, when the caller gives a target;
- those that you name at the start of the server: `--pass-env=<NAME,...>`, for example `--pass-env=HCLOUD_TOKEN`. A name that is not set in the environment of the server is left out. A value that is not a list of names stops the start with `ERROR! ...` and exit code 2.

Tokens and passwords such as `HCLOUD_TOKEN` and `SECRETS_PASS` are not on the list. The CLI reads them from the `.env` of the project; a script that needs one itself must read that file, or you pass the variable. `NIX_CONFIG` is passed: when it holds an access token, the script gets it.

This keeps other secrets of your session out of the output. It is no sandbox: the script can read every file that you can read.

### Call Log

Each of the three MCP servers writes one line for each tool call, when the call ends, to stderr:

```json
{"time":"2026-12-23T10:15:30.123456Z","server":"nix-infra-machine-mcp","tool":"systemctl","target":"web-1","operation":null,"outcome":"ok","ms":412}
```

- `time` is the start of the call in UTC, `ms` how long it took.
- `target` and `operation` are the arguments of these names, cut after 200 characters, or `null`. A line is JSON in plain ASCII, so a caller cannot write a line of their own.
- `outcome` is `ok`; `refused`, when a check of the server refused the call or a part of it; or `error`, when the call or a part of it failed. A command that ran on the node counts as `ok`, whatever its exit code.
- **Not logged**, because it can hold secrets: the command, paths, URLs, search patterns, the name of a test, and the answer. A call of a tool that does not exist has no line. The test scripts run on after the call that starts them: `ms` and `outcome` are of the start.

**A file.** `--call-log=<file>` also adds the lines to a file, which only you can read (mode 0600, also set on a file that exists). A relative path is taken from the folder in which the server starts, and `~` is not expanded. Several servers can use the same file. A file that cannot be opened stops the start with `ERROR! ...` and exit code 2. The server keeps the file open: restart it after you moved or deleted the file.

**Where stderr goes** depends on the MCP client: many write it to a log file of their own, some drop it. Other messages are there too, and a line can follow the progress characters of a connection (`:`) without a line break. Use `--call-log` when a program reads the lines, or when you want to keep them.

The log is a record for you, not a protection: a process of your user can change the file.

### Known MCP Limitations

- `remote-command` checks the real path of a file, and then `cat` or `tail` opens it. A service on the node that owns a folder in `/var/log` could put a symbolic link there in between. The same holds for the check that `df` gets no device. A caller of the tool alone cannot do that.
- The commands run as root, and the tools limit what a caller can change, not everything it can learn: `ls`, `stat` and `ps` show names, properties and command lines of everything, and `systemctl show`, `cat` and `show-environment` show the environment that units are given. Do not put secrets in `Environment=` or on a command line.
- `ping`, `dig` and `nslookup` send the name that the caller gives to a name server, so a caller can send data out of the network in such names.
- The rules follow the manuals and the source of the programs; they were not all tried on a node.
- The MCP servers are experimental and should not be considered production-hardened
- `file-upload` checks its paths before it sends the files: a process that can write in the project folder could replace a checked file with a symbolic link in between, and a process on the node could do the same in the upload root. No MCP tool of nix-infra makes symbolic links.
- `file-upload` and `configuration-files` know files with keys or passwords by their folder, their name and the header of a private key. They do not recognize a password in a file with an ordinary name, a key inside an archive or an encoded one, or a second hard link to such a file (except for the file of `--env` and the key map).

## Known Limitations

Being transparent about limitations helps you make informed security decisions:

### No SELinux Support
NixOS does not officially support SELinux. Mandatory access control is not available to restrict what processes can do beyond standard Unix permissions.

### No AppArmor Hardening (Yet)
AppArmor profiles for services are not yet implemented. This is a planned improvement that would restrict what each service can access on the filesystem and network.

### Root SSH Access
All management operations run as root. This is standard for configuration management tools but means a compromised operator workstation has full access to all nodes. A defense-in-depth analysis was performed — see `lib/analysis/ARCHITECTURE_DEFENSE_IN_DEPTH_SSH.md`.

### No Config Folder Encryption at Rest
The project directory (containing CA keys, encrypted secrets, SSH keys) is not encrypted at rest. It relies on the operator's filesystem-level encryption (e.g., FileVault, LUKS). If the project directory is committed to a git repository, ensure the repository is private and access-controlled, and keep `secrets/` ignored.

### No Secret Rotation
There is no built-in mechanism for rotating secret values. To rotate a secret, store the new value with `nix-infra secrets store --overwrite` and redeploy. The files key itself can be changed with `nix-infra secrets migrate --new-key-env <VAR>` (see [SECRETS.md](./SECRETS.md#changing-the-files-key)).

### No Certificate Revocation
`nix-infra cluster certs renew` gives a node a new key and new certificates (see the Cluster Guide, [Certificates](./CLUSTER.md#certificates)), but the old certificate stays valid until its own end date, up to 5 years. Whoever has its key can use it as long as they can reach etcd. This also holds for the certificate of a node that was destroyed. Keep the etcd ports closed for everyone but the nodes: the cluster template opens them to everyone (see [etcd](#etcd)).

### Every Node Can Change etcd
etcd has no users and no roles, so one compromised node can change the service routing and the overlay network of the whole cluster. The keys of etcd itself are readable for every user of a control node (see [etcd](#etcd)). A cluster firewall, roles in etcd and a list of allowed peers are studied in the [analysis of the cluster PKI, etcd and the firewall](./analysis/2026-12-23-cluster-pki-and-etcd.md); none of them is there yet.

### The Registry Has No Login
Whoever is on the overlay network can replace an image in the registry (see [Overlay Network](#overlay-network)).

### Names Are Escaped, Not Restricted
nix-infra holds the name of a machine, a secret or an image to no fixed set of characters. It refuses only control characters, and what cannot be a file name where the name becomes one. Every other value is quoted or escaped for the place where it goes: a command, a Nix file, an entry in etcd (see [Values in commands](./ARCHITECTURE.md#remote-commands-and-exit-codes)). A script or template of your own that uses such a name must do the same. The confd template of the cluster template does not: it copies the values from etcd as they are.

### No Virtual TPM on Hetzner Cloud
Hetzner Cloud does not provide a virtual TPM, so `systemd-creds encrypt` uses only the host secret of the node, a file on its disk (`/var/lib/systemd/credential.secret`). Whoever has a copy of the disk, for example a snapshot, has that file too and can decrypt the secrets.

### SECRETS_PASS Exposure Risk
The files key is either typed interactively, set as an environment variable, or read from `.env`. If set as an environment variable, it may appear in shell history, process listings, or CI logs. Use care with how you provide this value. `.env` is a plaintext file, and a stale key there is used whenever the environment has no `SECRETS_PASS`.

### dartssh Library Constraints
The dartssh2 Dart library limits SSH algorithm choices, and some MAC algorithms may not be available. This is a trade-off of using a pure-Dart SSH implementation.

### The First Connection to a Machine Is Not Checked
The CLI records the host key that a machine shows at the first connection. Someone who is in the network path at that moment can put their own key there, and receives what nix-infra sends. For a new server this includes the whole of `provision`. Compare the fingerprint (see [Host Keys](#host-keys)) before you deploy secrets.

## Room for Improvement

The following improvements are planned or under consideration:

- **Refusal of old secret formats** — Stop at files made before 0.18.0-beta and at OpenSSL files, unless a flag allows them. Today they give a warning (see [Secrets at Rest](#secrets-at-rest))
- **AppArmor profiles** — Restrict service capabilities with mandatory access control
- **Config folder encryption** — Encrypt the project directory at rest, independent of OS-level encryption
- **Secret rotation** — Automated rotation for secrets
- **Certificate revocation** — A way to lock out the certificate of a node before its end date
- **Limits for etcd** — Closed ports, and rights for each node instead of full control for all
- **Virtual TPM support** — Use hardware-backed encryption when providers support it
- **LoadCredentialEncrypted in the templates** — Let every service of the project templates read its secrets with `LoadCredentialEncrypted=`
- **MCP reads by descriptor** — Let `cat` and `tail` of `remote-command` check the file they have opened instead of its path, which closes the gap between the check and the read
- **Host keys set at creation** — Give a new cloud server its host key when it is created, so that the first connection can be checked too

## Operational Security Recommendations

### Protect the Project Directory
The project directory is the trust anchor. It contains SSH keys, CA keys, and encrypted secrets. Treat it with the same care as you would production credentials:

- Use full-disk encryption on the operator workstation
- If stored in git, use a private repository with strict access controls
- Keep `secrets/` ignored in git (`secrets/*` in `.gitignore`, as in the project templates)
- Consider encrypting the directory with an additional layer (e.g., `git-crypt`)
- Back up the `ca/` directory separately — losing it means regenerating all certificates

### Handle SECRETS_PASS Carefully
- Prefer a generated files key (`nix-infra secrets new-key`) over a password
- Prefer typing the key interactively over setting it as an environment variable
- If using environment variables in CI, use the CI system's secret management (e.g., GitHub Actions secrets)
- Avoid storing it in `.env` files that might be committed to version control
- When the key is supplied by the environment (for example a sysops vault grant or a CI secret), delete `SECRETS_PASS` from `.env`, and rotate the key if that file was ever shared

### SSH Key Hygiene
- Generate separate SSH key pairs for separate environments (production, staging)
- Store SSH keys only in the project's `ssh/` directory, or keep them out of the project in an `ssh-agent` with a key map (see [Keys from an ssh-agent](#keys-from-an-ssh-agent))
- Keep private key files and the key map at mode 600. git does not store that mode, so check it after a clone
- Do not set an `IdentityFile` in `~/.ssh/config` for `Host *`: `ssh` may offer it to every machine
- Never reuse SSH keys across unrelated projects

### Monitoring
- Monitor SSH login attempts on managed nodes via `journalctl -u sshd`. The project templates set `LogLevel = "ERROR"` for sshd, which leaves logins out of the log: set it to `INFO` in `configuration.nix` first
- Set up alerts for unexpected configuration changes
- Regularly review `systemctl` service status on nodes

### Backup
- Back up the `ca/` directory — it contains your certificate authority
- Back up the `secrets/` directory — it contains your encrypted secrets (run `nix-infra secrets migrate` first, so the backup holds no base64-only files)
- Test restoring from backup periodically
- `SECRETS_PASS` must be stored separately from the backup (e.g., in a password manager or the sysops vault)
