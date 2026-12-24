# nix-infra: Security Architecture Document

> **The text describes commit `16f0a4f`**, not the code of today. What was done since is in "Status of the findings" (§9) and in the column "Now" of §11.

**Date:** 2026-12-22
**Status:** Analysis. It describes the code as it is and proposes changes; it changes no code.
**Code reviewed:** `16f0a4f` (`main`), version 0.18.0-beta plus the Unreleased entries of the CHANGELOG. Line numbers refer to that commit.
**Method:** The pages under `docs/` were read first. Each security claim in them was then checked against `lib/` and `bin/`, and the draft of this note was checked against the code once more by a second reader. Nothing was run: every statement about behaviour comes from reading source. A statement marked *inferred* follows from how a shell, OpenSSH, systemd, etcd or a Dart package behaves, not from code in this repository.
**Related pages:** `docs/SECURITY.md` is the page for operators. This note is the architecture view: what is protected, by what, where the boundaries are, and where the code and the pages disagree (§11).

---

## 1. Summary

nix-infra is a single-operator tool. The operator's workstation is the trust anchor: the project folder holds the SSH keys, the certificate authority and the encrypted secrets, and every action on a machine is an SSH session as root. There is no server component, no user model and no audit trail. That model fits the stated use (small self-hosted infrastructure run by one person or one CI pipeline).

What is built with care:

- **Secrets at rest** are authenticated encryption done in the nix-infra process (AES-256-GCM, the header authenticated, a strong key derivation, atomic write with a read-back check).
- **Secret values stay out of the Nix store**: only the secret name is substituted into `.nix` files, and the value travels on stdin to `systemd-creds encrypt`. The one exception is `nix-store.trusted-public-keys*`, which holds public keys.
- **Agent mode** keeps private keys out of nix-infra. A machine that the key map names is reached with one key of the agent, with no fallback to another key and no agent forwarding, and the error texts hold no path.
- **No deployment step copies a CA private key to a node.** CA passwords reach OpenSSL through the environment and not the command line, and a node receives only its own keys.
- **`deploy-apps` reads and checks every secret locally** before it changes a node (a secret that is missing is only a warning).

The main gaps, in order of importance:

1. **The MCP servers do not confine their caller.** The command filters check the first word of a command and then run the caller's text. Anyone who can call a tool of `nix-infra-machine-mcp` or `nix-infra-cluster-mcp` is root on every machine that the session's keys reach, and can read decrypted secrets there (F-01).
2. **The machine at the other end of an SSH connection is never checked.** Secrets, TLS private keys and configuration go to whichever host answers at the node's address (F-02). `docs/SECURITY.md` says so, but its mitigation ("trusted networks") does not hold for Hetzner nodes, which are reached on public addresses.
3. **Provisioning runs an unpinned script as root.** The install fetches `nixos-infect` from a branch on GitHub and pipes it into `bash`, with no hash or commit pin (F-03).
4. **`action` prints its environment variables on every run**, also without `--debug`, against the comment in the code that warns about it (F-04).
5. **The PKI has no lifecycle, and etcd is open to the internet with the cluster template.** No renewal, no revocation, node keys unencrypted for five years, and no access control in etcd: the key of one node gives full control of it. What one node writes to etcd is copied into the configuration of others (F-07, F-08, F-09).

§9 lists all findings, §10 the suggested actions.

## 2. Scope

**In scope:** this repository: the CLI (`bin/nix_infra.dart`, `bin/commands/`), the library (`lib/`), the three MCP servers (`bin/nix_infra_*_mcp.dart`, `bin/mcp_server/`), the build scripts and the documentation.

**Out of scope, and why it matters:** the NixOS files that a project supplies (`configuration.nix`, `flake.nix`, `node_types/`, `modules/`, `app_modules/`) are not here. They come from the templates `nix-infra-machine` and `nix-infra-ha-cluster`. The policy of `sshd`, the firewall, the listen addresses and authentication of etcd, Flannel and WireGuard, the container registry and HAProxy are all decided there. Where this note says "decided by the templates", the property was not checked here; the [follow-up of 2026-12-23](./2026-12-23-cluster-pki-and-etcd.md) read the templates. Also out of scope: the `nixos-infect` script, sysops (which fills agents and writes key maps), and the sources of the Dart packages.

§12 lists what could not be verified.

## 3. System overview

| Component | Runs on | Role | Code |
|---|---|---|---|
| `nix-infra` CLI | workstation or CI | provisions machines, deploys configuration, manages secrets and certificates | `bin/nix_infra.dart`, `bin/commands/`, `lib/` |
| `nix-infra-machine-mcp`, `nix-infra-cluster-mcp` | workstation, as a child of an MCP host | tools for an AI agent: run commands on machines, read logs, upload files, read project files | `bin/nix_infra_machine_mcp.dart`, `bin/nix_infra_cluster_mcp.dart`, `bin/mcp_server/` |
| `nix-infra-dev-mcp` | workstation | starts the test scripts of the project, hashes downloads | `bin/nix_infra_dev_mcp.dart` |
| Project folder | workstation | `.env`, `servers.yaml`, `ssh/`, `secrets/`, `ca/`, the NixOS files | supplied by the templates |
| `ssh-agent` (optional) | workstation | holds private keys in agent mode | client: `lib/ssh_agent.dart` |
| Managed node | Hetzner Cloud or self-hosted | NixOS; `/etc/nixos`, `/root/secrets`, `/root/certs` | configured by the templates |
| Control node | as above | etcd | configured by the templates |
| Hetzner Cloud API | Hetzner | servers, SSH keys, placement groups | `lib/providers/hcloud.dart` |
| GitHub raw, nixos.org | internet | install script, channels and packages, fetched by the node | `lib/provision.dart` |

```mermaid
flowchart LR
  AI["AI agent in an MCP host"] -->|"tool calls over stdio, no authentication"| MCP

  subgraph WS["Operator workstation: the trust anchor"]
    CLI["nix-infra CLI"]
    MCP["MCP servers"]
    PROJ[("Project folder: .env, ssh/, secrets/, ca/, NixOS files")]
    AGENT["ssh-agent (optional)"]
    CLI --- PROJ
    MCP --- PROJ
    CLI -.->|"sign"| AGENT
    MCP -.->|"sign"| AGENT
  end

  CLI -->|"HTTPS, bearer token"| HZ["Hetzner Cloud API"]
  MCP -->|"HTTPS, bearer token"| HZ
  CLI -->|"SSH as root, host key not checked"| NODE
  MCP -->|"SSH as root, host key not checked"| NODE

  subgraph CL["Managed nodes"]
    NODE["NixOS node: /etc/nixos, /root/secrets, /root/certs"]
    ETCD["etcd on control nodes"]
    PEER["other nodes"]
    NODE <-->|"mutual TLS, project CA"| ETCD
    NODE <-->|"overlay: Flannel with WireGuard"| PEER
  end

  NODE -->|"HTTPS, not pinned"| GH["GitHub raw: nixos-infect"]
  NODE -->|"HTTPS"| NIX["nixos.org: channels, binary cache"]
  NET["Internet"] -->|"ingress"| NODE
```

## 4. Assets

| Asset | Where | Protection at rest | If it is lost |
|---|---|---|---|
| SSH private keys | `ssh/<SSH_KEY>`, or the file named by `ssh_key` in `servers.yaml`; or an `ssh-agent` | A key file has no passphrase (one with a passphrase cannot be used). `ssh/` is mode 700 when nix-infra creates it. In agent mode nix-infra holds no key | root on every machine that accepts the key |
| Files key `SECRETS_PASS` | environment, `.env`, or typed | plaintext in `.env` | every file in `secrets/` can be read |
| Secret files | `secrets/<name>` | v2: AES-256-GCM. Legacy: OpenSSL AES-256-CBC, or base64 only | the secret values |
| Root and intermediate CA keys | `ca/private/`, `ca/intermediate/private/` | AES-256 with `CA_PASS` / `INTERMEDIATE_CA_PASS`, mode 400. The key derivation of OpenSSL for such files is fast, so the protection is as strong as the password (*inferred*) | certificates that etcd accepts can be issued |
| CA passwords | environment, `.env`, or typed | plaintext in `.env` | the CA keys can be used |
| Node TLS keys (etcd client and peer) | `ca/intermediate/private/<node>-*-tls.key.pem`; `/root/certs/` on the node | not encrypted, mode 400 | etcd access as that node |
| `HCLOUD_TOKEN` | environment, `.env` | plaintext in `.env` | servers and keys of the Hetzner project can be created and deleted |
| Deployed secrets | `/root/secrets/<name>` on the node | `systemd-creds` (a host secret on disk; TPM2 when the machine has one; *inferred*) | root on the node can decrypt them |
| Combined netrc | `/run/keys/combined-netrc` on the node | plaintext, mode 0400, root | tokens of private repositories |
| NixOS configuration | project folder; `/etc/nixos` on the node | none; its integrity is what matters | it decides what runs as root |
| etcd data | control nodes | access by mutual TLS | service routing and overlay network configuration; values from it are copied into node configuration (§7.7) |
| Key map | file named by `SSH_KEY_MAP_PATH` | holds fingerprints only | its integrity decides which key reaches which machine |
| Signing identities for releases | the developer's keychain | macOS keychain | signed releases that are not genuine |

A stolen or leaked project folder with its `.env` gives all of the above at once. Without `.env`, the SSH key files and the node TLS keys are still readable.

## 5. Actors and trust

| Actor | Trusted for | What the design does not handle |
|---|---|---|
| Operator, or a CI pipeline | everything | No separation between two operators, and no identity per person: all sessions are root with one key |
| MCP caller (an AI agent in an MCP host) | The pages say "read-only inspection". In the code: root on every reachable machine (§7.8) | No authentication of the caller, no log of tool calls |
| A managed node | to run what it is sent | A compromised node keeps its etcd client certificate; this repository sets no access control in etcd, and reads values from etcd into the configuration of other nodes. A node holds no operator SSH key |
| Hetzner Cloud | hosting, the API | No virtual TPM (`docs/SECURITY.md:202`, not checked), so deployed secrets are bound to a host secret on disk |
| GitHub (`jhsware/nixos-infect`), nixos.org, pub.dev | code that runs as root on nodes, or inside the tool | `nixos-infect` is not pinned |
| The network between workstation and node | assumed benign (`docs/SECURITY.md:214`) | No host authentication |
| sysops, and other callers of the library | fills the agent, writes the key map, supplies `SECRETS_PASS` | out of scope; see the note on library callers in §7.2 |

## 6. Trust boundaries and data flows

| # | Flow | Carries | Authentication | Protection |
|---|---|---|---|---|
| 1 | CLI or MCP → node, SSH with dartssh2 | commands, configuration files and the install script (SFTP), TLS keys | client: public key from a file or the agent. Server: none | SSH encryption; the host key is not checked |
| 2 | CLI → node, the `ssh` program | the run of the install script, secret values on stdin, container images | as 1 | `StrictHostKeyChecking=no` |
| 3 | CLI or MCP → Hetzner API | server lifecycle, SSH keys, the list of servers | bearer token | HTTPS with the default certificate check (no `badCertificateCallback` in the code) |
| 4 | Node → GitHub raw | the `nixos-infect` script, run as root | none beyond the HTTPS certificate | no pin, no hash |
| 5 | Node → nixos.org | channels, packages | Nix's own signature check (not examined here) | HTTPS |
| 6 | Node ↔ etcd, and CLI → etcd by `etcdctl` on a node | service registry, Flannel configuration | mutual TLS with the project CA | TLS, on the node's main address |
| 7 | Node ↔ node | application traffic | WireGuard, set up by Flannel | decided by the templates |
| 8 | MCP host → MCP server | tool calls | none: whoever starts the process | a local pipe |
| 9 | CLI or MCP → `ssh-agent` | requests to list keys and to sign | permissions of the socket file | local |
| 10 | dev MCP → any URL | a download to hash | none | whatever the URL gives |
| 11 | etcd → CLI → node configuration | overlay addresses of nodes | none: the text of an etcd key is used as it is | none (§7.7) |

The boundaries that matter: the workstation (everything inside is trusted), the MCP pipe (flow 8, where a less trusted party talks to nix-infra), the SSH connection (flows 1 and 2, where the peer is not identified), and etcd (flow 11, where data written by nodes comes back into the tool).

## 7. Security architecture by domain

### 7.1 Configuration and credentials on the workstation

- All configuration is `.env` overlaid with the process environment. A non-empty variable of the environment wins; an empty one does not hide a `.env` value (`lib/helpers.dart:320-346`). The rule is implemented once and used by every command and MCP server.
- Sensitive variables: `SECRETS_PASS` (and the deprecated `SECRETS_PWD`), `CA_PASS`, `INTERMEDIATE_CA_PASS`, `HCLOUD_TOKEN`, and the variable named by `secrets migrate --new-key-env`. `SSH_KEY` is a name, `SSH_KEY_MAP_PATH` and `SSH_AUTH_SOCK` are paths. No code prints `HCLOUD_TOKEN`.
- The order for the files key is `SECRETS_PASS`, then `SECRETS_PWD`, then a prompt (`bin/commands/utils.dart:52-70`). With `--batch` and no key the command stops.
- **The prompt shows what is typed.** `readPassword` writes the label and calls `stdin.readLineSync()` under a `// TODO: Hide input` (`bin/commands/utils.dart:35-50`). It serves the files key and both CA passwords. `docs/SECURITY.md:241` recommends typing the key.
- CA passwords reach OpenSSL through the environment of the child process (`-passout env:CA_PASS`, `-passin env:...`; `lib/certificates.dart:49-53, 83, 98`), so they are not on a command line.
- `secrets store --secret=<value>` puts the value on the local command line, where `ps` and the shell history see it. `--secret-file` and stdin avoid that. No page says so.
- No file mode is checked before use: not of `.env`, of a key file, or of the key map.
- A process that an MCP server starts inherits the whole environment of the server (*inferred*: the Dart default), so a `SECRETS_PASS` or `HCLOUD_TOKEN` of the environment reaches the test scripts of the dev MCP.

### 7.2 SSH: transport and authentication

**Two implementations.** dartssh2 4.1 is used for commands, SFTP and port forwarding (`SSHClient` at `lib/ssh.dart:277, 542, 577` and `lib/certificates.dart:351`). The `ssh` program is used by `provision`, the registry and the deployment of secrets; its command line is built in one place, `lib/ssh_identity.dart:121-144`.

**Client authentication.** One key per machine, chosen by the first rule that names the machine: the key map entry, the `default` of the key map, `ssh_key` of `servers.yaml`, `ssh/<SSH_KEY>` (`lib/ssh_key_map.dart:266-276`; `lib/types.dart:157-168`). There is no fall-through after a key-map rule. A machine that the key map does not name, when the map has no `default`, gets a key file (`lib/ssh_key_map.dart:270`).

| | Key file | Agent |
|---|---|---|
| Private key | read from the file at each connection | stays in the agent; nix-infra asks it to sign |
| `ssh` command line | `ssh -i "<key file>" -o StrictHostKeyChecking=no root@<ip>` | `ssh -o "IdentityAgent=<socket>" -o IdentitiesOnly=yes -o ForwardAgent=no -i "<public key file>" -o StrictHostKeyChecking=no root@<ip>` |
| Temporary files | none | the public key, mode 600, in a new temporary folder, deleted afterwards |

- The agent client speaks only "list identities" and "sign", bounds every message to 256 KiB, checks every field length and compares the fingerprint exactly (`lib/ssh_agent.dart:26, 34-40, 262, 298-329, 468-472`). RSA keys sign with `rsa-sha2-512`.
- In key-file mode the `ssh` command line has no `IdentitiesOnly=yes`. OpenSSH may then also offer the keys of the operator's own agent and default identity files, and in both modes it follows `~/.ssh/config` (*inferred*). `docs/ARCHITECTURE.md:109` says "`SSH_AUTH_SOCK` alone changes nothing"; that holds for dartssh2, not strictly for the `ssh` program.
- Error texts of the MCP tools name the machine, a variable and a fingerprint, never a path (`lib/ssh_key_errors.dart:108-145`).
- **Library callers.** `ProviderFactory.autoDetect` takes the key map as an optional parameter and does not read the variable itself; `ProviderFactory.create` takes none (`lib/providers/provider_factory.dart:41-42, 110-153`). A caller that leaves it out gets key files for every machine, also for one that the key map marks as not available.

**Host authentication: none.**

- The `ssh` program runs with `-o StrictHostKeyChecking=no` in both modes (`lib/ssh_identity.dart:123`).
- No `SSHClient` gets a host key callback: `onVerifyHostKey` appears nowhere in `lib/` or `bin/`.
- `provision` also edits the operator's `~/.ssh/known_hosts`: it removes every line that starts with the address of a node (`lib/ssh.dart:455-460`, called at `bin/commands/shared.dart:101, 111`). The match is a string prefix, so `10.0.0.1` also removes `10.0.0.10`. The `ssh` program in turn adds the host keys it meets to that file, since no `UserKnownHostsFile` is set (*inferred*).

The effect: an attacker in the network path cannot learn the key or reuse the signature against the real machine, but nix-infra would talk to the attacker's machine and send it secret values (flow 2), node TLS keys and configuration.

**Other properties.**

- dartssh2 4.1 no longer offers SHA-1 key exchange, the `ssh-rsa` host key signature or CBC ciphers (CHANGELOG, Unreleased).
- `init` and `ssh-key create` run `ssh-keygen -t rsa -b 2048`. `-N ""` is passed only with `--batch` (`lib/ssh.dart:659-666`); without it `ssh-keygen` asks for a passphrase, and a key with one cannot be used later.
- `port-forward` listens on `127.0.0.1` (`lib/ssh.dart:324`). No session enables agent or X11 forwarding.
- The MCP servers bound connect, handshake, login and each agent request with `--ssh-timeout` (default 10 s). The CLI bounds only the agent request (30 s). Neither bounds how long a remote command runs or how much it returns (`lib/ssh.dart:290`).

### 7.3 Authorisation and privilege

- **Everything is root.** `username` defaults to `root` (`lib/types.dart:122`). The `username` field of `servers.yaml` is honoured by the dartssh2 clients in `lib/ssh.dart`, but `root@` is fixed in the `ssh` command line (`lib/ssh_identity.dart:123`) and in the deployment of certificates (`lib/certificates.dart:353`).
- **There is no access control inside nix-infra.** Which machines a caller reaches is decided by which keys it can use. The key map narrows that only when it has a `default` entry, or when no key file is readable: a machine that the map does not name falls back to a key file (§7.2). Without a key map the reach is every machine that the key files open; on Hetzner the list of machines is every server that the token sees (`lib/providers/hcloud.dart:124-131`).
- **Commands that change or remove machines ask little.** `destroy` asks one yes/no question that does not name the nodes, and `--batch` skips it (`bin/commands/cluster.dart:352`, `bin/commands/machine.dart:166`, `bin/commands/utils.dart:145-155`). `provision` asks nothing: in a `servers.yaml` project it runs the install on every named machine that exists, with up to three retries (`bin/commands/shared.dart:108-125, 164-180`). `ssh-key remove` asks nothing and matches the key by name (`bin/commands/ssh_key.dart:98-107`).
- The design with a non-root user, a sudo list and a command gate (`lib/analysis/ARCHITECTURE_DEFENSE_IN_DEPTH_SSH.md`) is a proposal. None of it is implemented.
- The policy of `sshd` (`PermitRootLogin`, `PasswordAuthentication`) and the firewall are decided by the templates.

### 7.4 Secrets

| Stage | Mechanism | Evidence |
|---|---|---|
| Create | `secrets store` (`--secret`, `--secret-file`, stdin) or `action --save-as-secret`. An existing secret is replaced only with `--overwrite` | `bin/commands/secrets.dart` |
| Name rule | not empty, no `/`, no leading `.`. Nothing else is refused | `lib/secrets.dart:81-82` |
| At rest | `nix-infra-secret/v2`: AES-256-GCM, the header as authenticated data, 16-byte salt and 12-byte nonce from `Random.secure()` for every file | `lib/secret_codec.dart:86-98, 563-574` |
| Key derivation | generated key `nisk1_…` (256 random bits): HKDF-SHA256, with a `key_id` so a wrong key is reported before decryption. Password: PBKDF2-HMAC-SHA256, 600000 iterations | `lib/secret_codec.dart:62-65, 594-607` |
| Write | create exclusively, mode 600, write, read back and compare, rename, mode 400. `secrets/` gets mode 700 only when nix-infra creates it | `lib/secrets.dart:146-150, 189-211` |
| Formats read | v2; OpenSSL `Salted__` AES-256-CBC (not authenticated); plain base64 (no key needed, a warning once per process) | `lib/secret_codec.dart:654-670, 752-805` |
| Reference | `[%%secrets/<name>%%]` in a `.nix` file is replaced by the **name**. The value is not written into a file that goes to the Nix store | `lib/helpers.dart:81-104` |
| Transit | the decrypted value is written to stdin of `ssh … "systemd-creds encrypt - /root/secrets/<name>"` | `lib/secrets.dart:568-591` |
| At rest on the node | `systemd-creds` with its default key: a host secret on disk, plus TPM2 when present (*inferred* from systemd; no `--with-key` is passed) | as above |
| Use | a service gets the value with `LoadCredentialEncrypted=` where a module sets it (the netrc module of `docs/SECRETS.md` does); otherwise root runs `systemd-creds decrypt` | templates |
| Netrc bootstrap | before `nixos-rebuild`: decrypt each netrc secret into `/run/keys/combined-netrc`, then `chmod 0400`, add `netrc-file` to `nix.conf`, restart `nix-daemon` | `lib/cluster_node.dart:55-107` |
| Removal | files in `/root/secrets` that the node configuration no longer names are deleted, as the last step of the deployment | `lib/secrets.dart:648-665` |
| Rotation | by hand: `secrets store --overwrite` and deploy. The files key: `secrets migrate --new-key-env` | `docs/SECRETS.md` |

Weak points:

- **A value can still appear on a command line or on screen** outside deployment: `--secret=<value>`, the visible prompt (§7.1), and the `action` command (below).
- **`action` prints its environment variables on every run.** `lib/ssh.dart:442` calls `echoDebug('$envVarsToRemote bash /root/action.sh $cmd')` with no `if (debug)`, and `echoDebug` always prints (`lib/helpers.dart:30-32`). The comment ten lines above says not to print this because users pass secrets. A password given with `--env-vars` lands in the terminal and in CI logs. With `--debug` the values are printed once more (`lib/ssh.dart:429`).
- **Legacy formats are accepted without a flag.** A base64 file is read without a key. Whoever can write to `secrets/` can therefore replace a v2 file with a base64 file of their choice, and the next deployment sends it (with a warning). OpenSSL files are read with no warning at all.
- **Secret names reach root shell commands unquoted**: `lib/secrets.dart:589` and `lib/cluster_node.dart:58`. The name rule allows spaces, `;` and `$( )`. The names come from the operator's own node configuration (see §7.7).
- **Order and failure handling.**
  - Unused secrets are removed before `nixos-rebuild`, so they are gone when the rebuild fails, and a `rollback` returns to a generation whose secrets were removed.
  - A node without `nodes/<name>.nix` has an empty list, so every file in `/root/secrets` is removed (`lib/cluster_node.dart:313-325`). `--test-dir` moves the place where that file is looked for (`lib/cluster_node.dart:316`), so a test folder without the file empties `/root/secrets` on a real node.
  - In the netrc bootstrap the mode is set after the plaintext is written, and the result of the remote script is not checked.
  - `--save-as-secret` stores the output of an action that failed.
  - `cluster init-node` writes certificates and configuration before it reads the secrets, so "no node has been changed" (`docs/SECRETS.md:282`) holds for `deploy-apps` only.
- **Keys and values in memory** are ordinary Dart strings and byte lists; nothing is cleared. The decrypted secrets of all target nodes are held until the deployment ends.

### 7.5 Certificate authority and etcd

The `openssl` program creates everything (`lib/certificates.dart`):

| | Key | Key encrypted | Valid | Digest |
|---|---|---|---|---|
| Root CA | RSA 4096 | AES-256, `CA_PASS` (`:83`) | 7300 days (`:96`) | SHA-256 |
| Intermediate CA | RSA 4096 | AES-256, `INTERMEDIATE_CA_PASS` (`:140`) | 3650 days (`:173`) | SHA-256 |
| Node client and peer | RSA 2048 (`:284`) | **no** | 1835 days (`:311`) | SHA-256 |

- A node certificate has the subject `<node> client tls` or `<node> peer tls` and the main address of the node and `127.0.0.1` as `subjectAltName` (`:295-297`).
- A node gets `ca-chain.cert.pem` and its own key and certificate, by SFTP into `/root/certs/`; control nodes also get the peer pair. No CA private key is copied. The modes (400 for the files, 700 for the folder) are set after the upload, and the result is not checked (`:329-390`).
- Local modes: `private/` 700, keys 400, certificates 444.

Gaps:

- **No revocation and no renewal.** No `openssl ca -revoke` or CRL is produced; the `cert` command is a stub that is not registered. `destroy` does not revoke the certificate of the node.
- **Existing files are reused by node name** (`:283, 308`). A node that is created again under the same name with a new address keeps its old key and a certificate with the old address.
- **No access control in etcd is set by this repository.** `auth enable`, `user add` and `role add` appear only in the deny list of the MCP parser. The cluster template sets none either, so the client certificate of any node can read and write all of etcd.
- **Client and peer certificates come from one CA and both carry `serverAuth` and `clientAuth`** (`lib/templates/open_ssl_cnf_inter_orig.dart:117, 128`). The cluster template does not restrict peers by name, so the client certificate of a worker could pass as a peer (*inferred*).
- The CLI reaches etcd by running `etcdctl` on a node over SSH with the node's own certificate (`bin/commands/etcd.dart:14-30`); the text after `etcd ctl --` is not quoted.

### 7.6 Network

What this repository does:

- Hetzner servers are created with a public IPv4 address and **no `firewalls` field** (`lib/providers/hcloud.dart:184-193`), from an Ubuntu 22.04 image. Until NixOS is installed and configured, exposure is that of the stock image.
- **etcd is reached on the node's main address everywhere**: the member list in the node configuration (`lib/cluster_node.dart:233-236`, `lib/control_node.dart:42-45`), the client endpoint (`lib/cluster_node.dart:493`, `lib/helpers.dart:272`), and the address in the certificate (`lib/certificates.dart:297`). On Hetzner that is the public address. No overlay address is used for etcd anywhere; the overlay addresses are themselves read from etcd, so etcd cannot sit on the overlay only. `docs/SECURITY.md:104-106` ("etcd listens on overlay IPs, not public IPs") is therefore wrong about the address. The cluster template opens the ports 2379 and 2380 for every source (F-08).
- Flannel and WireGuard: no key material is made or handled here. nix-infra only reads the subnets from etcd (`lib/helpers.dart:258-304`, which also fixes the node name `etcd001`). Flannel keeps its configuration in etcd, so write access to etcd also touches the overlay (*inferred*).
- The registry: an image is loaded with `podman load` over SSH and pushed to `<overlay address>:5000` (`lib/docker_registry.dart:33-58`). No login, no TLS option and no signature appear; `:latest` is overwritten at each publish.

Everything else (the firewall, which ports are open, HAProxy, the ingress) is decided by the templates. The [follow-up of 2026-12-23](./2026-12-23-cluster-pki-and-etcd.md) §2 describes what they set.

### 7.7 Provisioning and the integrity of configuration

- **The install script is fetched and run as root without a pin.** `lib/provision.dart:140-141`:
  - default: `curl -fsS https://raw.githubusercontent.com/jhsware/nixos-infect/refs/heads/master/nixos-infect | … bash -x`
  - with `--mutation`: `…/refs/heads/ki-dev/mutations/<name> | … bash -s -- --apply`

  Both name a branch, not a commit, and nothing checks a hash. The repository belongs to the publisher of nix-infra, who is trusted for the binary anyway. The difference is the path: a release of the binary is built, signed and notarised, while a push to these branches takes effect at once on every machine provisioned afterwards, and `ki-dev` is a development branch. The hardening of the install script (0.18.0-beta: `set -euo pipefail`, a check after each step) is about reliability, not authenticity.
- **`flake.lock` is not sent.** Only `flake.nix` goes to the node; `flake.lock` appears nowhere in `lib/` or `bin/`. Unless the `flake.nix` of the template names an exact revision, each node resolves nixpkgs for itself at rebuild time (*inferred*). `docs/ARCHITECTURE.md:190` calls the flake "pinned".
- **What is uploaded.** `deploy-apps` sends everything under `app_modules/`, hidden files and the targets of symbolic links included (`lib/cluster_node.dart:352-365`). The CLI `upload` sends any local path, by design.
- **Substitution does not escape.** `substitute()` replaces `[%%key%%]` with the value as it is (`lib/helpers.dart:100`). Node names, addresses and the public key go into `.nix` files this way. The decrypted values of `secrets/nix-store.trusted-public-keys*` are also substituted into the node configuration (`lib/cluster_node.dart:18-27`); they are public keys by intent.
- **Values go into shell strings without quoting.** No quoting helper exists. Sites that place a value in a command that runs as root:

  | Value | From | Site |
  |---|---|---|
  | node name | project, command line | `lib/provision.dart:152-184`, `bin/commands/etcd.dart:20-21`, `lib/cluster_node.dart:490-493` |
  | node address (`ip` of `servers.yaml`) | project | `lib/ssh_identity.dart:123`, `lib/certificates.dart:297` |
  | secret name | project | `lib/secrets.dart:589`, `lib/cluster_node.dart:58` |
  | image name and tag | command line | `lib/docker_registry.dart:55-56` |
  | `--nixos-version`, `--mutation` | command line | `lib/provision.dart:115, 140-141` |
  | `--env-vars`, `--cmd` of `action` | command line | `lib/ssh.dart:420-425, 445` |
  | service names in the etcd registration (only `"` is escaped) | command line | `lib/cluster_node.dart:486-493` |
  | **overlay address of a node** | **etcd** | read at `lib/helpers.dart:285, 298`; used in `.nix` files and secret values, and in `lib/docker_registry.dart:55-56` |
  | **image id** | **the manifest inside an image archive** | read at `lib/docker_registry.dart:14-15`; used at `:55-56` |

  `servers.yaml` is checked for the presence of fields, not for their form (`lib/providers/self_hosting.dart:141-165`).

  Most of these values come from the operator, who is root anyway; there it is a missing safety margin. Two do not. The overlay address is the text of an etcd key under `/coreos.com/network/subnets`, cut at `/` and `-` and not checked to be an address. Every node that runs Flannel must be able to write there (*inferred*), so a node that is taken over can place text that the next deployment copies unescaped into the configuration and the secrets of other nodes, and into a root shell command of the registry. (The data flow is read from the code; a working exploit was not built.) One entry with an unknown address also stops every cluster deployment: `cluster.firstWhere` has no `orElse` (`lib/helpers.dart:291`). The image id comes from a file that the operator chose to publish.

### 7.8 MCP servers

**Transport and caller.** All three servers speak over stdio only (`StdioServerTransport`); none listens on a port. There is no authentication of the caller and no log of tool calls. Whoever starts the process has every tool on every machine that the provider lists and the session's keys reach.

| Tool | Server | Intended | What the code allows |
|---|---|---|---|
| `remote-command` | machine, cluster | filtered read-only commands | any command as root (below) |
| `systemctl`, `journalctl` | machine, cluster | read-only sub-commands | a second command after a line break, `&` or `>` |
| `cscli` | machine | read-only sub-commands, run with `sudo` | as above |
| `etcd` | cluster | read-only `etcdctl` commands | as above, and `watch <key> -- <command>` |
| `system-stats` | machine, cluster | fixed scripts | no caller text in the command; no gap found |
| `list-available-nodes` | machine, cluster | names, addresses | as intended |
| `configuration-files` | machine, cluster | list, read and search the NixOS files of the project | some paths outside the allowed folders (below) |
| `file-upload` | machine, cluster | copy project files to a machine | any remote path; `ca/` is not refused |
| `test-runner`, `test-environment` | dev | start `__test__/run-tests.sh` | whatever the script does, with the environment of the server |
| `nix-prefetch-url` | dev | hash a download | any URL, no size or time limit |

**`remote-command`** (`bin/mcp_server/remote_command.dart`). The command string is split on `|`, `;`, `&&` and `||`, and the first word of each part must be on the allow list and not on the deny list (`:35-40`). Then the **original string** is sent to the machine (`:51-53`; `lib/ssh.dart:290` passes it on unchanged). What this does not cover:

- Arguments are never looked at. The allow list holds `env`, `find`, `echo`, `mount`, `iptables`, `fdisk`, `strace`, `systemctl` and `cat` (`:96-189`). `env <program>` and `find … -exec` start any program; `systemctl stop` and `iptables -F` pass.
- A line break and a single `&` are not separators for the parser (`bin/mcp_server/utils/bash_command_parser.dart:65-86, 153`) but are for the shell. Redirects (`>`, `>>`) and `$( )` are ordinary text.
- So a caller can read deployed secrets in plaintext (`env systemd-creds decrypt …`, or `cat /run/keys/combined-netrc`), read the etcd client key in `/root/certs`, and write or delete files.
- The deny list adds almost nothing: a command must be on the allow list anyway. Its one effect is to cancel `tcpdump`, which is on both lists.

**`systemctl`, `journalctl`, `cscli`, `etcd`.** Each has a parser with an allow list of sub-commands and a check for `;`, `|`, `&&`, `||`, `$` and backticks. Four things make the check weaker than it looks:

- The parser treats a line break as a blank and does not look for a single `&` or for `>` (`bin/mcp_server/utils/etcd_command_parser.dart:245-282, 365`; the same code is copied into all four parsers). A query such as `get <key>`, a line break, and a second command passes as `get` with extra arguments.
- The tool does not run what the parser understood. `etcd` sends the caller's string (`bin/mcp_server/etcd.dart:47-75`, `bin/commands/etcd.dart:23`); the other three join the caller's raw fields with blanks (`bin/mcp_server/systemctl.dart:57-91`). Each parser has a `buildCommand` that would build the command from checked parts (`bin/mcp_server/utils/systemctl_command_parser.dart:503-541`); no tool calls it.
- The check for `;` and `|` treats a backslash as an escape also inside single quotes (`etcd_command_parser.dart:259-262`), which a shell does not. Text between such quotes can hide a `;` (*inferred*).
- Options are not held to the list of safe options ("We don't strictly validate against safeOptions", `systemctl_command_parser.dart:489-491`), and the deny lists compare exact option names, so an abbreviated long option may pass (*inferred*). For `etcd`, `watch` is allowed and only `--exec` is refused, so `watch <key> -- <command>` passes too.

No test covers a line break, a single `&` or a redirect.

**No limit on time or output.** A remote command runs until it ends and its whole output is collected (`lib/ssh.dart:290`). `journalctl --follow` and `etcd watch` do not end.

**`file-upload`** (`bin/mcp_server/file_upload.dart`, `bin/mcp_server/utils/project_path.dart`). The local path rule is careful: relative to the project folder, no hidden segment, no `ssh/` or `secrets/`, symbolic links resolved and checked again by path segments. Two gaps remain:

- `protectedProjectFolders` is `{'ssh', 'secrets'}` (`project_path.dart:29`). **`ca/` is not in it**, and it holds the unencrypted TLS keys of every node and the encrypted CA keys. `servers.yaml` and an env file without a leading dot can be uploaded too.
- `remote_path` is used as given (`file_upload.dart:50, 95-96`) and files are written with truncate. A project file named `configuration.nix` can be written over `/etc/nixos/configuration.nix`.

**`configuration-files`** (`bin/mcp_server/filesystem.dart`), the read tool of the machine and cluster servers:

- allowed folders are compared with `path.startsWith(root)` (`:438-440`), so `modules-private/` matches `modules` and `client/` matches `cli`;
- `read-file` and `list-content` follow symbolic links; the search does not;
- paths are taken from the current folder of the process while the allowed folders are taken from `--project-dir` (`:428-432`). When the two differ, calls fail; this is a defect, not a way out;
- the search passes `pattern` to `grep` as a plain argument, with no `-e` and no `--` (`:268-278`). A pattern that starts with `-` is read by `grep` as an option (*inferred*). The effect is narrow: the folder path then becomes the pattern, and a `grep` error falls back to a search in Dart.

**The dev server** registers no file tool: both are commented out (`bin/nix_infra_dev_mcp.dart:67-105`). `test-runner` places the test name unquoted in a `/bin/sh -c` string; the name must be an existing folder under `__test__/` without `/`. `target` is checked against a strict pattern and passed as an environment variable only. `nix-prefetch-url` calls `http.get` on any URL and reads the whole body into memory (`bin/mcp_server/nix_prefetch_url.dart:268-277`): it can be pointed at addresses of the local network (the caller sees the hash, the size and the error, not the content) and has no size limit.

**What really bounds an MCP caller** is the set of keys that the session can use (§7.3), the approval prompts of the MCP host, and the local path rule of `file-upload`. The command filters guard against mistakes, not against a caller that means harm.

That matters because the caller is an AI agent that reads text from the machines. A log line, a file on a node or a value in etcd can be written by someone else (a web request that ends up in a log, for example). If that text steers the agent, the filter is the only thing between the text and a root command, and the filter does not hold.

### 7.9 Logging and audit

- nix-infra keeps no record of what it did. The CLI prints to the terminal; the MCP servers log no tool call.
- On a node, the journal of `sshd` shows root logins. Because every session is root with the same key, a login cannot be attributed to a person or to a tool.
- A robustness point: `waitAndGetSshConnection` writes to stdout (`lib/ssh.dart:506, 510`), which is the protocol channel of an MCP server, when `file-upload` runs.

### 7.10 Build, release and dependencies

- **Dependencies** (`pubspec.yaml`): `args`, `archive`, `crypto`, `cryptography`, `dartssh2`, `dotenv`, `http`, `mcp_dart`, `path`, `posix`, `process_run`, `cli_script`, `ansi_escapes`, `yaml`, all from pub.dev with caret ranges; no git or path dependency. The macOS build runs `dart pub get --enforce-lockfile` (`build.sh:35`).
- **macOS:** built on the developer's machine, signed with `codesign --timestamp --options runtime`, packed with `pkgbuild --sign` to install into `/usr/local/bin`, notarised and stapled (`build.sh:96-122`). The entitlements are `com.apple.security.cs.allow-unsigned-executable-memory` and `com.apple.security.network.client` (`bin/entitlements.plist`).
- **Linux:** built by the GitHub workflow `release-linux.yml`, which makes a draft release (`RELEASING.md`). No checksum, signature or provenance step is documented for it.
- **Distribution:** GitHub Releases; the signed `.pkg` is uploaded by hand.
- `build.sh` loads the signing variables with `source $ENV` from the same `.env` as the rest (`build.sh:14`), and does not check that the tree is clean or tagged.
- The crypto code rests on `package:cryptography` (AES-GCM, HKDF, PBKDF2) and `package:crypto` (SHA-256, MD5 for the legacy reader).

## 8. Threat scenarios

| # | Scenario | What stands in the way today | What is left |
|---|---|---|---|
| T1 | The workstation is stolen or taken over | Disk encryption of the operator. v2 secrets need `SECRETS_PASS`; CA keys need their passwords. In agent mode no SSH key is on disk for nix-infra | With `.env` in the project folder the attacker has everything. SSH key files have no passphrase |
| T2 | The project folder leaks (a public repository, a backup, a shared drive) | `secrets/`, `ssh/`, `ca/` and `.env` are ignored in the templates, but not an env file with another name. v2 files are safe when the key is strong and elsewhere. CA keys are encrypted, as strong as their password | SSH key files give root. Node TLS keys are not encrypted. Legacy base64 secrets are readable. A committed `.env` gives the rest |
| T3 | An attacker in the network path between workstation and node | The client key cannot be learned and the signature cannot be replayed | No host key check: the attacker can stand in for the node and receive secret values, TLS keys and configuration (F-02) |
| T4 | One node is taken over | It holds no operator key and no CA key. Its secrets are bound to it | It can decrypt its own secrets. With the cluster template its etcd certificate can read and write all of etcd and administer it, and with it service routing and the overlay configuration (F-07). What it writes under the Flannel subnets is copied unescaped into the configuration of other nodes at the next deployment (F-09) |
| T5 | An AI agent on an MCP server is steered by text it reads, or its host is misused | Only the keys of the session, and the approval prompts of the MCP host | Root on every machine the session reaches; decrypted secrets; the TLS keys in `ca/` by `file-upload` (F-01, F-05, F-06) |
| T6 | A dependency that runs as root is changed upstream | HTTPS. Nix checks the signatures of its binary cache | `nixos-infect` from a branch (F-03). pub.dev packages inside the caret ranges at the next lockfile update |
| T7 | A secret ends up in a log or on screen | Deployment uses stdin. Error texts carry no value | `action` prints `--env-vars` (F-04). `--secret=` on the command line, the visible prompt (F-10) |
| T8 | An operator leaves, or a key is suspected | A new files key with `secrets migrate --new-key-env`. A new SSH key by redeploying the configuration | No certificate can be revoked (F-07). Every secret must be changed at its source. Nothing shows what the old key was used for (F-16) |
| T9 | A command that changes or removes machines, by mistake | One yes/no question for `destroy` | `--batch` skips it; the question does not name the nodes; `provision` and `ssh-key remove` ask nothing (F-17) |

## 9. Findings

Severity: **High** breaks a boundary that the design or the pages rely on, or gives root or secrets to a party outside the workstation. **Medium** weakens a control or needs a second condition. **Low** is hardening.

"Known" says whether a page already states it.

| ID | Finding | Severity | Known | Evidence |
|---|---|---|---|---|
| F-01 | The MCP command filters do not confine a caller: `remote-command` checks first words only and runs the original string; the `systemctl`, `journalctl`, `cscli` and `etcd` tools accept a line break, a single `&` and `>`, and run the caller's text, not what the parser understood | High | Partly. `SECURITY.md:144` says a caller of `remote-command` is root, `:179-180` that not all injection patterns are caught; `ARCHITECTURE.md:373-377` says "read-only" | `bin/mcp_server/remote_command.dart:35-53, 96-189`; `bin/mcp_server/utils/bash_command_parser.dart:65-86, 153`; `bin/mcp_server/utils/etcd_command_parser.dart:245-282, 365, 427-436`; `bin/mcp_server/systemctl.dart:57-91` |
| F-02 | No host authentication on any SSH connection | High | Yes, `SECURITY.md:145, 213-214`; the mitigation named there does not hold on public addresses | `lib/ssh_identity.dart:123`; no `onVerifyHostKey` in `lib/` or `bin/` |
| F-03 | `provision` pipes a script from a GitHub branch into a root shell, with no pin and no hash. A push takes effect at once, with no release in between | High | No | `lib/provision.dart:140-141` |
| F-04 | `action` prints its environment variables and command on every run | Medium | No | `lib/ssh.dart:429-442`; `lib/helpers.dart:30-32` |
| F-05 | `file-upload` does not refuse `ca/` (unencrypted node TLS keys) and accepts any remote path | Medium | No | `bin/mcp_server/utils/project_path.dart:29`; `bin/mcp_server/file_upload.dart:50, 95-96` |
| F-06 | `configuration-files` compares paths by string prefix, follows symbolic links when it reads, and passes the search pattern to `grep` as a plain argument | Low | No | `bin/mcp_server/filesystem.dart:268-278, 428-440` |
| F-07 | PKI without lifecycle: no revocation, no renewal, unencrypted node keys valid five years, files reused by node name, one CA and the same key usages for client and peer certificates. **Confirmed on 2026-12-23, and raised from Medium:** the cluster template sets up no users or roles in etcd either, so the client key of any one node gives full control of etcd, from any address that can reach it. (Renewal and the check of reused files were added after this note, on the branch `feat/security-actions`) | High | Partly, `SECURITY.md:200` | `lib/certificates.dart:283-311`; `lib/templates/open_ssl_cnf_inter_orig.dart:117, 128`; [follow-up](./2026-12-23-cluster-pki-and-etcd.md) §2.1, §3.1 |
| F-08 | etcd is reached on the node's main address (public on Hetzner) at every site, and servers are created without a cloud firewall. `SECURITY.md:104-106` says otherwise. **Confirmed on 2026-12-23:** the cluster template lets etcd listen on all addresses and opens 2379 and 2380 for every source. Only mutual TLS protects them, so a caller still needs the key of a node | Medium | No | `lib/cluster_node.dart:233-236, 493`; `lib/helpers.dart:272`; `lib/control_node.dart:42-45`; `lib/providers/hcloud.dart:184-193`; template `modules/etcd.nix:25, 48, 51` ([follow-up](./2026-12-23-cluster-pki-and-etcd.md) §2.1) |
| F-09 | Values go unquoted and unescaped into root shell strings and `.nix` files. Most come from the operator; the overlay address comes from etcd, where nodes can write, and is not checked to be an address | Medium | No | table in §7.7; `lib/helpers.dart:285, 291, 298` |
| F-10 | The password prompt shows what is typed; `secrets store --secret=` puts the value on the command line | Medium | No | `bin/commands/utils.dart:35-50`; `bin/commands/secrets.dart:230` |
| F-11 | The `ssh` program is not held to the one key: no `IdentitiesOnly=yes` in key-file mode, and the operator's `~/.ssh/config` applies in both modes | Low | No | `lib/ssh_identity.dart:123-138` |
| F-12 | Legacy secret formats are accepted without a flag: a base64 file needs no key, an OpenSSL file gives no warning, so a v2 file can be replaced by a weaker one | Low | Partly | `lib/secret_codec.dart:654-670`; `lib/secrets.dart:508-523` |
| F-13 | Secret deployment: removal before the rebuild; an absent node file (also through `--test-dir`) empties `/root/secrets`; netrc mode set after writing and failures not reported; `--save-as-secret` keeps the output of a failed action; `init-node` changes the node before it reads the secrets | Low | No | `lib/secrets.dart:648-665`; `lib/cluster_node.dart:84-107, 313-325`; `lib/ssh.dart:443-452`; `bin/commands/cluster.dart:234-250` |
| F-14 | Key hygiene: RSA 2048 by default; a passphrase prompt without `--batch` that leads to an unusable key; no mode check on key files or the key map; `known_hosts` lines removed by prefix; a Hetzner key of the same name is reused without comparing it; a key map without `default` leaves unnamed machines on key files | Low | Partly | `lib/ssh.dart:455-460, 659-666`; `lib/providers/hcloud.dart:300-305`; `lib/ssh_key_map.dart:270` |
| F-15 | dev MCP: `nix-prefetch-url` fetches any URL with no size or time limit; the test name is unquoted in a shell string; scripts inherit the environment and their output is returned as it is | Low | No | `bin/mcp_server/nix_prefetch_url.dart:268-277`; `bin/mcp_server/test_runner.dart:256-260, 449-455` |
| F-16 | No audit trail in the CLI or the MCP servers | Low | Yes, `SECURITY.md:16` | — |
| F-17 | Commands that change or remove machines ask little: `destroy` asks one question that does not name the nodes, and `--batch` skips it; `provision` reinstalls the named machines of a `servers.yaml` project without asking; `ssh-key remove` asks nothing | Low | No | `bin/commands/utils.dart:145-155`; `bin/commands/shared.dart:108-125, 164-180`; `bin/commands/ssh_key.dart:98-107` |
| F-18 | Releases: no checksum or signature documented for the Linux binaries; the macOS binaries carry `allow-unsigned-executable-memory`; `build.sh` does not check for a clean, tagged tree | Low | No | `build.sh`; `RELEASING.md`; `bin/entitlements.plist` |
| F-19 | Several security statements in the pages are out of date or contradict the code | Low | — | §11 |
| F-20 | A remote command of an MCP tool has no time limit and no cap on its output; `journalctl --follow` and `etcd watch` do not end | Low | No | `lib/ssh.dart:290` |
| F-21 | The cluster template gives etcd its private keys as Nix paths, so Nix copies them to `/nix/store`, where every user and process of the control node can read them (read in the source, not seen on a node). Added on 2026-12-23 | Medium | `CLUSTER.md`, "When the Key of a Node May Have Leaked" | [follow-up](./2026-12-23-cluster-pki-and-etcd.md) §3.2 |
| F-22 | The registry of the cluster template has no login and no TLS on the overlay, and allows deleting. Every machine on the overlay can replace an image that other nodes run as root. Added on 2026-12-23 | Medium | No | [follow-up](./2026-12-23-cluster-pki-and-etcd.md) §2.1, §3.1 |

### Status of the findings on 2026-12-23

The commits are on the branch `feat/security-actions`, which is in no release yet. **In the code** means that the change and its tests are there; what was not tried outside the tests is named. **Open** means that no code answers the finding.

| ID | Status |
|---|---|
| F-01 | In the code (`8351868`, `17c36e9`, `61594e1`, `1e79410`, `838dd3b`, `233bd8e`): the command is built from checked, quoted parts. Not yet confirmed on a real node |
| F-02 | In the code (`413ccbd`, `856c5a9`, `4754e81`, `7649c6c`, `353a7bd`): host keys are recorded in the project and checked. Not yet confirmed on a real provision. The first connection stays unchecked |
| F-03 | In the code (`1c01119`, `17222cb`): the scripts are pinned by commit or version and SHA-256. Not yet confirmed on a real provision, and the pinned commit is still to be confirmed by the maintainer. The NixOS channel is not pinned |
| F-04 | Fixed (`20443b2`, `742ba11`) |
| F-05 | Fixed (`f69a82b`). The checks on the node were tried against a local `sshd` only |
| F-06 | Fixed (`f69a82b`) |
| F-07 | In part. In the code (`9417515`, `7131924`): `cluster certs list` and `renew`, and a check of certificates that are used again; not yet confirmed on a real cluster. **Open:** revocation, separate authorities and roles in etcd, which wait for a choice between the options of the [follow-up](./2026-12-23-cluster-pki-and-etcd.md) |
| F-08 | **Open.** `docs/SECURITY.md` now says it (`1fd3205`). The firewall waits for the same choice |
| F-09 | In the code (`6c6f0ca`, `792e478`, `d4505f0`, `ab45c5c`, `818ec76`, `dc80763`, `1429e36`, `742ba11`, `61cd267`, `34bd7e5`): values are quoted or escaped, and addresses are checked. Not yet confirmed on a real node or etcd. Names are not restricted, by decision. **Open** in the cluster template: confd copies the values from etcd unchecked |
| F-10 | Fixed (`cb44076`, `bec555c`, `5bf3ff1`, `a74a473`). `--secret=` stays, with a warning in the help and the pages |
| F-11 | Fixed (`89a5a42`). `~/.ssh/config` is still read, by decision: machines behind a jump host need it |
| F-12 | **Planned.** Both formats give a warning (`bc20e28`); a coming release refuses them |
| F-13 | In the code (`b17b3d8`, `dcee174`, `386c1d5`, `335e615`, `0ad2bde`). Not yet confirmed on a real node |
| F-14 | In the code (`981adb4`, `9bb9920`, `3147697`, `7649c6c`, `38ac135`). The comparison of a key at Hetzner was not yet confirmed against the real API. A key map without `default` works as before; the pages say so |
| F-15 | Fixed (`e239359`, `2e2e4d2`, `647ac59`, `34bd7e5`) |
| F-16 | In part. The MCP servers write a line for each tool call (`b3f057b`). **Open:** the CLI keeps no record |
| F-17 | In the code (`6ecdcc7`, `8269f46`, `49d54ad`). Not yet confirmed on a real server |
| F-18 | In part. In the code: the check for a clean, tagged tree (`0ac9d1a`) and the pages (`ea7d75d`). **Open:** the new workflow, which writes `SHA256SUMS` and the build provenance, is not yet in `.github/workflows/`; whether the macOS programs need the entitlement is not tested; no release was made this way yet |
| F-19 | Fixed for the rows of §11 (`ea7b74f` and the commits named there), except for one row that is still open |
| F-20 | In the code (`8d188bc`, `233bd8e`). Not yet confirmed on a real node |
| F-21 | **Open.** It belongs to the cluster template |
| F-22 | **Open.** It belongs to the cluster template |

## 10. Suggested actions

**First**

1. **Decide what an MCP caller is, and make code and pages agree (F-01, F-20).** Either state plainly that the machine and cluster servers give root, and rely on the keys of the session and the prompts of the MCP host. Or make the tools hold:
   - build the remote command from the checked tokens, each one quoted, and never send the caller's text (the unused `buildCommand` of each parser is a start);
   - refuse line breaks, `&`, `<`, `>`, `$`, backticks and parentheses anywhere in the input, in one shared helper for all parsers. The present tracking of quotes is part of the defect, so do not make exceptions for quoted text;
   - hold options to an allow list that knows which options take a value;
   - take `env`, `find`, `echo`, `mount`, `iptables`, `fdisk`, `strace`, `ltrace` and `perf` off the allow list of `remote-command`, or check their arguments; send `systemctl` and `journalctl` through their own parsers;
   - for `etcd`, refuse `--` and drop `watch` and `check`;
   - bound the run time and the size of the output of a remote command;
   - add tests for a line break, a single `&`, a redirect and `$( )`.
2. **Pin the install script (F-03).** Name a commit in the URL and compare a SHA-256 before running: download to a file, check, then run. The same for mutations.
3. **Check host keys (F-02).** Keep a `known_hosts` file in the project, pass `-o UserKnownHostsFile=<project file> -o StrictHostKeyChecking=yes` to `ssh`, and check the same host key in the `onVerifyHostKey` callback of dartssh2. This also ends the edits to the operator's own `known_hosts`. Three points to settle first:
   - recording the key at the first connection is trust on first use, and the provisioning session itself stays unchecked. On Hetzner the host key could be set at server creation through `user_data`, so that the first connection can be checked too;
   - `nixos-infect` may or may not keep the host key across the reboot into NixOS; that decides when to record it;
   - what the dartssh2 callback receives (a key type and a fingerprint, as far as known; not read here).
4. **Stop printing the `action` command (F-04).** Remove `lib/ssh.dart:442`, and print the names without the values at `:429`.

**Next**

5. **`file-upload` (F-05):** add `ca` to `protectedProjectFolders`; consider an allow list of project folders instead of a deny list; keep `remote_path` below `/root/uploads` unless a flag at server start widens it.
6. **Values from etcd and from the project (F-09):** check that an overlay address read from etcd is an address before it is used, and give `firstWhere` an `orElse`. Add one quoting helper and use it for every value that goes into a shell string. Accept node names, secret names, image names and tags only when they match a strict pattern; check the form of `ip` and `username` in `servers.yaml`.
7. **Prompt and command line (F-10):** hide the typed password with `stdin.echoMode = false`, only when `stdin.hasTerminal`, and restore the mode in a `finally`. Say in `docs/SECRETS.md` that `--secret=` is visible to `ps` and the shell history, and recommend stdin or `--secret-file`.
8. **`configuration-files` (F-06):** use the path rule of `file-upload` (real paths, compared by segments, from `--project-dir`), and pass the pattern to `grep` as `-e <pattern> --`.
9. **The `ssh` program (F-11):** add `-o IdentitiesOnly=yes -o IdentityAgent=none -o ForwardAgent=no` to the key-file command line. `-F none` would also shut out `~/.ssh/config`, but it breaks a setup that reaches its machines through a jump host named there, so that is a decision to take.
10. **Strict secrets (F-12):** after `secrets migrate`, refuse legacy formats unless a flag allows them; warn for OpenSSL files as for base64 files.

**Later**

11. **PKI, etcd and the firewall (F-07, F-08, F-21):** choose between the options in the [follow-up of 2026-12-23](./2026-12-23-cluster-pki-and-etcd.md), which read the templates: a firewall, a list of allowed etcd peers, etcd roles, and revocation. Take the private keys of etcd out of the Nix store. Until then, limit port 2379 to the nodes and port 2380 to the control nodes by hand.
12. **The templates (F-22 and `flake.lock`):** give the registry a login and TLS, or limit who can push to it; commit a `flake.lock` and send it to the nodes, so that all nodes build the same packages.
13. **Releases (F-18):** publish SHA-256 sums with each release and sign the Linux binaries; review `release-linux.yml` for pinned actions and minimal permissions.
14. **A record of use (F-16):** let the MCP servers write one line per tool call (tool, target, time, no arguments that may hold secrets) to stderr or a file.
15. **Confirmations (F-17):** name the nodes in the question of `destroy`, or ask for the name to be typed; ask before `provision` reinstalls an existing machine and before `ssh-key remove`.
16. **Update the pages (F-19):** the list in §11.
17. **Secret deployment (F-13):** remove unused secrets after a successful rebuild; refuse to remove everything when the node file is absent; write the netrc file under `umask 077` and check the result of the script; check the exit status before `--save-as-secret` stores anything.
18. **Keys (F-14):** always pass `-N ""` to `ssh-keygen`; move to Ed25519 once a login test with an Ed25519 key file passes; compare the public key when a Hetzner key of that name exists; say in `docs/ARCHITECTURE.md` that a key map without `default` leaves unnamed machines on key files.
19. **dev MCP (F-15):** accept only `https` URLs in `nix-prefetch-url` and cap size and time; quote the test name; start the scripts with a chosen set of variables instead of the whole environment.

## 11. Where the pages and the code disagree

The first three columns are the state at `16f0a4f`. "Now" is the state of the pages on the branch `feat/security-actions` on 2026-12-23: *corrected* means that the page now describes the code of that branch.

| Page | Says | Code | Now |
|---|---|---|---|
| `docs/ARCHITECTURE.md:300`, `README.md:20` | secrets are encrypted with OpenSSL (`openssl enc -pbkdf2`) | AES-256-GCM in the process since 0.18.0-beta; `docs/SECURITY.md:30` is right | corrected (`ea7b74f`) |
| `lib/analysis/SYSTEMD_CREDENTIALS_ANALYSIS.md` | local secrets are OpenSSL AES-256-CBC | the same; that note predates 0.18.0-beta | corrected; the rest of that note is marked as the analysis of January 2026 (`ea7b74f`) |
| `docs/ARCHITECTURE.md:373-377` | the machine and cluster servers are read-only; the dev server edits app modules with restricted file access | `file-upload` writes, `remote-command` is root; the dev server registers no file tool | corrected (`f80bfdc`, `8093420`, `6586b66`) |
| `docs/ARCHITECTURE.md:43-55, 332` | `secrets store` only; `registry push`, `registry create-cache-key`; `etcd get/put/del` | `secrets store/read/list/migrate/new-key`; `registry publish-image/list-images`; `etcd ctl/nodes/services/backends/frontends/network` (at the top level and under `cluster`). No command creates a cache key | corrected (`ea7b74f`) |
| `docs/ARCHITECTURE.md:190` | `flake.nix` pins nixpkgs | no `flake.lock` is sent; the pin depends on the template | page corrected (`ea7b74f`), **row still open**: that a node builds from `/etc/nixos/flake.nix`, and so uses its own `flake.lock`, was read in the source of `nixos-rebuild` and not yet confirmed on a node |
| `docs/ARCHITECTURE.md:109` | "a machine is never tried with another key than the one chosen for it"; an agent is used only when a key map names the machine | true for dartssh2. The `ssh` program in key-file mode may offer other keys (*inferred*, F-11) | corrected, and the code was changed (`89a5a42`, `38ac135`) |
| `docs/SECURITY.md:48` | secrets never appear in command-line arguments | true for deployment; not for `secrets store --secret=` and `action --env-vars` | corrected (`a74a473`) |
| `docs/SECURITY.md:57, 203` | `systemd-creds` ties a secret to the TPM or the machine ID | without a TPM it uses a host secret that systemd keeps on disk, not the machine ID (*inferred* from systemd) | corrected (`ea7b74f`) |
| `docs/SECURITY.md:61` | the generated service configurations do not use `LoadCredentialEncrypted=` | the netrc module in `docs/SECRETS.md` does | corrected (`ea7b74f`) |
| `docs/SECURITY.md:104-106`, `:24` | etcd listens on overlay addresses; WireGuard covers etcd replication | etcd is reached on the node's main address at every site (F-08) | corrected (`1fd3205`) |
| `docs/SECURITY.md:100` against `docs/ARCHITECTURE.md:360-367` | HAProxy on the control nodes is the ingress | Nginx on ingress nodes is the ingress | corrected (`1fd3205`; `docs/CLUSTER.md` in `ea7b74f`) |
| `docs/SECURITY.md:13, 194`, `docs/PROVIDERS.md:100` | everything is root; `username` sets the SSH user | `username` is used by some paths and ignored by `provision`, the registry, secrets and certificates | pages corrected (`ea7b74f`); the code is as it was |
| `docs/SECURITY.md:117` | keys are made with `ssh-keygen -t rsa -b 2048` | without `--batch`, `ssh-keygen` asks for a passphrase, and a key with one cannot be used | corrected, and the code was changed (`981adb4`, `38ac135`) |
| `docs/SECURITY.md:123, 211, 226` | RSA because dartssh2 lacks support for newer key types | the same page says Ed25519 agent keys are tested (`:149`) | corrected (`38ac135`) |
| `docs/SECURITY.md:160-163` | the deny list and a summary of the allow list | `tcpdump` is missing from the deny list shown; `env`, `echo`, `mount`, `iptables`, `fdisk` and `strace` are missing from the summary | corrected; the lists were replaced by rules (`233bd8e`, `f80bfdc`) |
| `docs/SECURITY.md:171` | `file-upload` refuses `ssh/` and `secrets/` | true; the page does not say that `ca/` is accepted and that the remote path is free | corrected, and the code was changed (`f69a82b`, `8093420`) |
| `docs/SECURITY.md:178, 225` | `systemctl` still needs sub-command limits | done for the `systemctl` tool; still true for `systemctl` inside `remote-command` | corrected, and the code was changed (`233bd8e`, `f80bfdc`) |
| `docs/SECURITY.md:200` | rotate certificates by regenerating them | no command does it, and existing files are reused silently | corrected, and the code was changed (`7131924`, `2708523`) |
| `docs/SECURITY.md:214` | the missing host key check is mitigated by trusted networks | Hetzner nodes are reached on public addresses | corrected (`6a7f6fc`), and the code was changed (the commits of F-02) |
| `docs/SECRETS.md:282` | on an unreadable secret no node has been changed | true for `deploy-apps`, not for `cluster init-node` | true now: the code was changed (`0ad2bde`, `99c9e54`) |
| `docs/SECRETS.md:450` | `secrets/` is mode 0700 | only when nix-infra created it | corrected (`ea7b74f`) |
| `lib/secrets.dart:559` (a printed hint) | `nix-infra store-secret --secret=… --store-as-secret=…` | the command is `nix-infra secrets store --name=…` | corrected (`5bf3ff1`) |

## 12. Not verified

- **Nothing was run.** The MCP findings (F-01, F-05, F-06) follow from the code; none was tried against a machine or a running server. F-01 for `remote-command` rests on plain reading of the check and the call. The cases that depend on how a shell or `getopt` reads the text (a hidden `;` between quotes, an abbreviated option, the `grep` pattern) are marked *inferred*.
- **F-09, the path from etcd into configuration:** the data flow is read from the code, and the template gives every node full rights in etcd (F-07). What a crafted key would do in practice was not tried.
- **The templates** (`nix-infra-machine`, `nix-infra-ha-cluster`) were read on 2026-12-23, after this note was written. The [follow-up](./2026-12-23-cluster-pki-and-etcd.md) has the state of `sshd`, the firewall, etcd, Flannel, the registry, `flake.lock` and `.gitignore`, and says which parts were not read. A project made from a template can differ from it.
- **Three paths that the reading tool refused**: `.gitignore`, `.env.in` and `.github/` (the workflow `release-linux.yml`). So it is not known here whether `pubspec.lock` and the binaries under `bin/` are tracked, what the workflow pins, and which secrets it uses.
- **Package sources**: dartssh2 (that a client without a host key callback accepts any key is taken from `docs/design/ssh_agent_keys.md:32` and from the tests that log in to a new host key; what the callback receives was not read), `mcp_dart` (what it sends for an uncaught exception), `process_run`, `http`.
- **The node side**: the modes that `systemd-creds` writes, the key it chooses without a TPM, what `etcdctl watch` does with a command after `--`, the key derivation of OpenSSL for an encrypted CA key.
- **`nixos-infect`** itself, and the behaviour of the Hetzner API beyond the calls in `lib/providers/hcloud.dart`.
