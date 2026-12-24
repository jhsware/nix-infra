# Cluster PKI, etcd Access and the Firewall: State and Options

**Date:** 2026-12-23
**Status:** Analysis. It changes no code. The choices in §4 to §7 are open: the user has not decided yet.
**Follows:** findings F-07 and F-08 of the [Security Architecture Document](./2026-12-22-security-architecture.md).

**What was read**

| Source | Version |
|---|---|
| nix-infra | branch `feat/security-actions`, commit `ea7d75d` |
| [nix-infra-ha-cluster](https://github.com/jhsware/nix-infra-ha-cluster/tree/f5c33269e7cdd8eb7f8dbaad17c0c624c9408dd5) (the cluster template) | `main` = `f5c3326` (2025-12-18) |
| [nix-infra-machine](https://github.com/jhsware/nix-infra-machine/tree/dadf39ec10aaa5c20d3ff64e1235c022b391be05) (the machine template) | `main` = `dadf39e` (2026-01-06) |
| etcd, flannel, confd, nixpkgs, Hetzner Cloud | source and documentation, at the versions named in the text |

**A project of yours may differ.** A project is a copy of a template, made at some time and changed since. This note describes the two commits above. Check your own files before you rely on it.

**Method.** Nothing was run: no node, no etcd and no Hetzner API was used. Statements come from reading source and documentation. *Inferred* marks a conclusion that no source states and nobody tried. Line numbers of the templates were counted by hand and can be off by one.

---

## 1. Summary

1. **etcd is open to the internet in the cluster template (F-08 is confirmed).** It listens on all addresses, the NixOS firewall opens ports 2379 and 2380 for everyone, and nix-infra makes no cloud firewall. Only mutual TLS keeps others out.
2. **One node's key is enough to control all of etcd (F-07 is confirmed, and more serious than assumed).** etcd has no users or roles. Whoever has the client certificate and key of any node can read, change and delete everything, add and remove etcd members, and lock the operator out. For port 2379 the certificate works from any address.
3. **The private keys of etcd are copied into the Nix store of the control nodes (new, F-21).** Every local user and process there can read them.
4. **The registry on the overlay has no login and no TLS (new, F-22).**

Recommended, in this order. Each step is useful without the next one.

| Order | Subject | Recommendation | Changes in | Section |
|---|---|---|---|---|
| 1 | Firewall | A Hetzner firewall that nix-infra makes and keeps up to date | nix-infra | §7 |
| 2 | Client and peer certificates | Name the allowed peers in etcd. Take the keys out of the Nix store in the same change | cluster template | §5, §3.2 |
| 3 | etcd roles | One role for all workers, and full rights for control nodes only | nix-infra and cluster template | §6 |
| 4 | Revocation | A CRL that nix-infra makes and deploys | nix-infra and cluster template | §4 |

**What to do now, without any change of code:** in the Hetzner console, make a firewall for the control nodes that allows TCP 2379 only from the addresses of all nodes, and TCP 2380 only from the control nodes. It must also allow TCP 22 from where you work, because a Hetzner firewall blocks all other incoming traffic from the moment it is applied (§7). Add the address of a new node before `init-node`, and remove it after `destroy`.

## 2. What the templates set up today

### 2.1 Cluster template

| Subject | State | Source |
|---|---|---|
| sshd: port | 22, open on all interfaces | `configuration.nix:3, 28` |
| sshd: login | root with a key (`PermitRootLogin = "yes"`); password and keyboard-interactive login are off; the only authorized key is the one of the project | `configuration.nix:26, 42-44` |
| sshd: log | `LogLevel = "ERROR"`, so sshd does not log accepted or failed logins (*inferred* from the levels of OpenSSH) | `configuration.nix:45` |
| Firewall | the NixOS firewall is on. All nodes: TCP 22. Control nodes also TCP 2379 and 2380, **for every source on all interfaces**. Ingress nodes also TCP 80 and 443 | `configuration.nix:27-29`; `modules/etcd.nix:25`; `nodes/ingress001.nix:30` |
| Firewall: overlay | the ports of containers, and 1099 and 5000 of the registry, only on the interface `flannel-wg` | end of `modules/oci-containers.nix`; `nodes/registry001.nix:48` |
| etcd: listens on | clients `0.0.0.0:2379` and `127.0.0.1:4001`, peers `0.0.0.0:2380` | `modules/etcd.nix:48, 51` |
| etcd: advertises | the address of `eth0`, which is the public address on Hetzner | `modules/etcd.nix:5, 47, 50` |
| etcd: authentication | a certificate is required on both ports (`clientCertAuth`, `peerClientCertAuth`), from the same CA file | `modules/etcd.nix:36, 38, 42` |
| etcd: authorization | none: no users, no roles, no list of allowed peers, no CRL | `modules/etcd.nix` as a whole; nothing in the other files that were read |
| Flannel | backend `wireguard`, keepalive 60 s, configuration and leases in etcd. It uses the client certificate of the node, as strings (not copied to the store) | `modules/flannel.nix:43-56` |
| WireGuard port | UDP 51820 is not opened. Connections start from the inside (*inferred*) | no rule in the files that were read |
| confd | runs as root, reads etcd with the client certificate of the node, and writes `/etc/haproxy.cfg` | `modules/confd.nix:8-19, 51-63`; `modules/confd_haproxy.nix:9-20` |
| confd: values from etcd | **put into the HAProxy configuration as they are.** They do not reach a shell. No check runs before the reload | `modules/confd_haproxy.nix:20, 44-62` |
| HAProxy | listens on `127.0.0.1` of each cluster node, as a local load balancer. It is not reachable from outside | `modules/confd_haproxy.nix:54` |
| Ingress | Nginx on ingress nodes. The control node type has only etcd: no HAProxy, Flannel or confd | `nodes/ingress001.nix`; `node_types/control_node.nix` |
| Registry | listens on the overlay address, port 5000, over HTTP, without a login; deleting is on. Podman has it as an insecure registry | `nodes/registry001.nix:34-48`; `modules/podman.nix:33-35` |
| Binary caches | cache.nixos.org, and in some nodes `http://<registry overlay address>:1099`. The keys come from the project's secrets. The cache server itself is commented out | `nodes/worker001.nix:4-8`; `nodes/registry001.nix:2-33` |

### 2.2 Machine template

| Subject | State | Source |
|---|---|---|
| sshd | as in the cluster template | `configuration.nix:27, 33-36` |
| Firewall | on, TCP 22. The example node also opens 80 and 443 for Nginx | `configuration.nix:28-30`; `nodes/node001.nix` |
| Registry | podman accepts `127.0.0.1:5000` as an insecure registry | `modules/podman.nix` |
| etcd, Flannel, confd | not used | — |

### 2.3 Both templates

- **`flake.lock` is not in the repository.** `flake.nix:6-7` names nixpkgs by its release branch, and `secrix` without a revision. nix-infra does not send a lock file either, so each node writes its own `/etc/nixos/flake.lock` when it first builds. Two nodes made at different times can run different packages.
- **Ignored files.** `.gitignore` has `.env`, `*.log` (cluster template), `secrets/*`, `ssh/*` and `ca/*`. The claim of `docs/SECURITY.md` about `secrets/` is right. **An env file with another name, such as `.env-test` in the help text of the test script, is not ignored.** `servers.yaml` and `.known_hosts.lock` are not ignored either.

### 2.4 Other things seen in the templates

These are outside the four subjects.

- Container secrets are decrypted by systemd (`LoadCredentialEncrypted`), but then given to `podman run` as `-e NAME=<value>` (`modules/oci-containers.nix`), so `ps` shows them while that command starts (*inferred*).
- `services.rsyncd.enable = true` (`configuration.nix:54` in the cluster template, `:45` in the machine template) starts a daemon with no shares. Its port 873 stays closed in the firewall.
- `nodes/service001.nix:30` has an example password as a text in the configuration. A real one written there would be in the Nix store.

## 3. What this means

### 3.1 What the key of one node can do

These follow from etcd without users and roles (first two rows), or are *inferred* from the source of the programs. None was tried.

| With the client key of any node | Result |
|---|---|
| etcd administration on port 2379 | read, write and delete every key; add and remove members; take a snapshot; make a root user, turn authentication on, and so lock everyone else out |
| from where | from any address. etcd compares the address of the caller with the certificate only on the peer port 2380 ([`serve.go`](https://github.com/etcd-io/etcd/blob/v3.6.18/server/embed/serve.go#L284), [`listener.go`](https://github.com/etcd-io/etcd/blob/v3.6.18/client/pkg/transport/listener.go#L119-L127)) |
| join the overlay | write a subnet with an own WireGuard key; the nodes then connect to that machine. Or take over or delete the subnet of another node |
| from the overlay | reach container ports and the registry. A node that does not have an image yet would pull a replaced one, and containers are started by root |
| run commands on nodes | the Flannel configuration can name the backend `extension`, whose commands run [with the rights of the Flannel daemon](https://github.com/flannel-io/flannel/blob/v0.28.2/Documentation/extension.md), here root. The NixOS module writes the configuration again just before Flannel starts, so the attacker has to win a race |
| change HAProxy | a line break in a value adds lines to `haproxy.cfg` on every cluster node. HAProxy has directives that run code, as the user `haproxy` |

nix-infra itself is better protected: on this branch it checks and escapes what it reads from etcd (`parseOverlayIps` in `lib/helpers.dart`). A node can still claim the overlay address of another node, or delete its entry.

### 3.2 etcd keys in the Nix store (F-21)

`modules/etcd.nix:36-44` gives the certificate files as Nix paths without quotes, for example `keyFile = /root/certs/${hostname}-client-tls.key.pem;`. The NixOS module puts them into the environment of the unit ([`etcd.nix`](https://github.com/NixOS/nixpkgs/blob/b6018f87da91d19d0ab4cf979885689b469cdd41/nixos/modules/services/databases/etcd.nix#L200-L206)), and Nix copies a path that is used in a text to `/nix/store`, which everyone on the machine can read. The client key and the peer key of each control node are affected. Old copies stay until a garbage collection. This was read in the source and not looked at on a node; `ls -l /nix/store/*-tls.key.pem` on a control node shows it.

There is a reason for the present form: etcd runs as the user `etcd`, which cannot read `/root/certs` (mode 700). Quotes alone would therefore stop etcd.

**Fix, in the template:** let systemd hand the files over, and give the module texts instead of paths:

```nix
systemd.services.etcd.serviceConfig.LoadCredential = [
  "client.key:/root/certs/${hostname}-client-tls.key.pem"
  # ... and the client certificate, the peer key and certificate, and the CA chain
];
services.etcd.keyFile = "/run/credentials/etcd.service/client.key";
```

This is a sketch and was not built. Afterwards the old keys must be replaced, because they were readable:

1. Rebuild the control nodes with the changed template, one at a time (§5).
2. Run `cluster certs renew` for them.
3. Run `cluster gc`, which also clears the rollback history. A system that was not restarted since can still hold the old copies (*inferred*), so restart the nodes one at a time and run it again.

**Whoever copied an old key can use it until its end date.** Only a CRL (§4) stops that. When other people or untrusted programs had access to a control node, do §4 earlier.

There is no alternative worth a choice here, so §8 has no question about it beyond the change to the template.

### 3.3 etcd versions

The version decides which protections work, so it matters for §4 and §6.

| NixOS | Default etcd |
|---|---|
| 25.05 (default of the cluster template's test script) | 3.5.21 |
| 25.11 | 3.6.12 |
| 26.05 | 3.6.16 |
| 26.11 | 3.7.5 |

Read from the release branches of nixpkgs on 2026-12-23. The version on a node depends on its own `flake.lock`.

- **Roles can be bypassed in older versions.** The latest such fix, for a request with an empty `range_end`, is in 3.5.37, 3.6.18 and [3.7.5](https://github.com/etcd-io/etcd/blob/main/CHANGELOG/CHANGELOG-3.7.md). Of the table above, only NixOS 26.11 has it.
- **One bypass is fixed in no release yet, but the certificates of nix-infra do not reach it.** The JSON gateway of etcd takes a request without an `Accept` header as coming from etcd's own certificate ([fix](https://github.com/etcd-io/etcd/pull/23150), listed for 3.7.6 and 3.6.19). With roles on, etcd refuses a gateway request whose certificate has a common name ([`serve.go`, `accessController`](https://github.com/etcd-io/etcd/blob/v3.7.5/server/embed/serve.go)), and every certificate of nix-infra has one. Nothing in nix-infra or in the template files that were read uses the gateway, so turning it off (`--enable-grpc-gateway=false`) costs nothing and removes the doubt.
- **An upgrade goes one minor version at a time, from a recent patch release.** etcd asks for [3.5.32 or later before 3.6](https://etcd.io/docs/v3.6/upgrades/upgrade_3_6/), and [3.6.11 or later before 3.7](https://etcd.io/docs/v3.7/upgrades/upgrade_3_7/). **NixOS 25.05 has 3.5.21, so the plain upgrade of a control node from 25.05 to 25.11 skips a required step.** A way that keeps to the rules: NixOS 26.05 with `services.etcd.package = pkgs.etcd_3_5` (3.5.35), then its default 3.6.16, then NixOS 26.11. Make a snapshot before each step: when all members run the new version, going back to the old one is no longer possible, and a NixOS rollback of a control node would fail (*inferred*).

## 4. Revocation

Today a certificate cannot be withdrawn. `cluster certs renew` gives a node a new key, but the old one works until its end date, up to 5 years. The same holds for a node that was destroyed.

**How etcd handles a CRL** ([`listener_tls.go`](https://github.com/etcd-io/etcd/blob/v3.7.5/client/pkg/transport/listener_tls.go)): it reads the file at every new connection and compares serial numbers. No restart is needed for a new list. Four things to know:

- 3.6 and 3.7 read only the DER format, while `openssl ca -gencrl` writes PEM. A PEM file blocks **every** client. DER also works with 3.5.
- A missing or damaged file also blocks every client.
- Connections that are open already stay open. Only a restart of etcd ends them.
- etcd checks neither the signature nor the `nextUpdate` date of the list. An old list keeps working.

| | A. CRL | B. Short-lived certificates | C. No revocation, only closed ports |
|---|---|---|---|
| What | `cluster certs revoke` marks a certificate, makes the list, and copies it to all control nodes. `destroy` and `certs renew` revoke the old certificates. The template sets `CLIENT_CRL_FILE` and `PEER_CRL_FILE` in `services.etcd.extraConf` | certificates of, for example, 30 days, renewed by a scheduled job | the firewall of §7 |
| Effort | medium. The CA configuration already has the CRL settings (`lib/templates/open_ssl_cnf_inter_orig.dart:40-43`), and the old certificates are kept | small in code, large in operation | none beyond §7 |
| Protects against | a leaked key, also of a destroyed node, within minutes | a leaked key, after at most 30 days | use of a leaked key from outside the cluster |
| Does not protect against | a taken-over node that nobody has noticed | the same; and the key works until it ends | use from any node, or from a machine that got the address of a former node |
| Risk | a wrong file stops etcd for all clients, and a wrong file for peers keeps the members from connecting again, so the cluster can lose its majority | a missed run stops the cluster. The job needs the password of the CA without a person, which weakens the CA. Every run restarts etcd, Flannel and confd | the only barrier is one rule |

**Recommendation: A.** It acts at once, only when needed, and most of the parts exist.

**Moving a running cluster:**

1. nix-infra makes an empty list in DER and copies it to every control node. Check it with `openssl crl -inform DER -noout -text`.
2. Only then change the template. Deploy it to all control nodes without a rebuild, and rebuild one at a time, as in §5.
3. Revoke the certificates of destroyed and renewed nodes. Restart etcd on one control node at a time to end open connections.

To go back, remove the two settings and rebuild one node at a time.

**For the implementation:**

- The file must be readable for the user `etcd`, so not in `/root/certs`. With `LoadCredential` (§3.2) etcd sees the copy from its last start, so each new list needs a restart, which step 3 does anyway.
- Write a new list to another name, check it, and rename it. A new control node needs the list before etcd starts for the first time.
- Making a list needs the password of the intermediate CA. `destroy` does not ask for it today.
- The serial numbers of the root and of the intermediate CA both start at `1000` (`lib/certificates.dart:85, 128`), and etcd compares only numbers. Revoking the first node certificate would therefore also refuse a client that sends the intermediate certificate along. The files that nix-infra makes do not do that (*inferred*).

## 5. Separate client and peer certificates

One intermediate CA issues both kinds, with the same usages (`lib/templates/open_ssl_cnf_inter_orig.dart:120-140`). The peer port accepts any certificate of that CA whose address is the one of the caller. So a taken-over worker can speak to the peer port with its own client certificate. That port carries the replication of etcd, which knows no users, so roles (§6) do not cover it. In etcd 3.5 the peer port also answers the whole client interface ([`etcd.go`, `servePeers`](https://github.com/etcd-io/etcd/blob/v3.5.21/server/embed/etcd.go)); 3.6 no longer does. On NixOS 25.05, protecting only port 2379 is therefore not enough.

| | A. List the allowed peers | B. A second CA for peers | C. Different key usages |
|---|---|---|---|
| What | the template sets `PEER_CERT_ALLOWED_CN` in `extraConf` to the names of all control nodes, `<name> peer tls` | an intermediate CA of its own for peers, and `peerTrustedCaFile` | `clientAuth` only for clients |
| Effort | small, only the template. It has the list already (`initialCluster`), as long as `update-ctrl` is called with all control nodes | large: `init`, `renew`, `list`, the deployment and the template | small |
| Protects against | a worker, or the client key of a control node, on the peer port | the same, also when the name check were wrong | **nothing here.** etcd asks a caller only for `clientAuth`, which every client needs |
| Does not protect against | the peer key of a control node; port 2379 | the same | — |
| Risk | a missing name keeps that control node out. Every list must have all control nodes, because etcd also checks the member that it connects to | etcd reads the CA file only at the start, so the change needs a time in which both CAs are trusted. If the file also holds the root CA, the separation can be bypassed | — |

**Recommendation: A.** It gives almost the same protection for a few lines. The option takes several names since 3.5.15 and 3.6.0, so it works on every NixOS release in §3.3.

It is of limited use alone: without roles, the same worker can still add a member through port 2379.

**Moving a running cluster:**

1. Check the names with `openssl x509 -noout -subject` on the peer certificate of each control node.
2. Run `cluster update-ctrl` with **all** control nodes in `--target`, and **without** `--rebuild`. The template gets its list of control nodes from `--target` alone (`bin/commands/cluster.dart:157-166`). With one name in it, that node would refuse all others. With `--rebuild`, all nodes are rebuilt at the same time.
3. Rebuild one control node at a time (`cluster cmd --target=<name> -- nixos-rebuild switch --fast --impure`), and wait each time until `etcdctl endpoint health --cluster` is good.

To go back, remove the setting and do steps 2 and 3 again.

**Adding a control node** to a running cluster is not covered by nix-infra today: `init-ctrl` has the same limit, and the template always starts etcd as a new cluster (`modules/etcd.nix`, `initialClusterState = "new"`). Whoever does it by hand must change the list on the existing nodes first. It would be safer if nix-infra always passed all control nodes.

## 6. Access control in etcd

With authentication on, etcd takes the common name of the client certificate as the user, and a role gives rights on a key, a range or a prefix. nix-infra uses `<name> client tls` as the common name.

**What a worker needs** (from the source of Flannel 0.28.2, the NixOS module, the template and nix-infra):

| Key | Used by | Right |
|---|---|---|
| `/coreos.com/network/config` | Flannel | read. The start script of the NixOS module also [writes it and waits until that works](https://github.com/NixOS/nixpkgs/blob/b6018f87da91d19d0ab4cf979885689b469cdd41/nixos/modules/services/networking/flannel.nix#L181-L188) |
| `/coreos.com/network/subnets` (prefix) | Flannel | read all, write the own entry |
| `/cluster/nodes`, `frontends`, `backends`, `services` (prefixes) | confd | read |
| `/cluster/<group>/<app>/meta_data` | start of a container | write; the key is shared by all nodes that run the app |
| `/cluster/<group>/<app>/instances/<node>` | start and stop of a container | write |
| `/cluster/nodes/<node>` | `init-node` and `destroy`, which run `etcdctl` on the node (`lib/cluster_node.dart:611-661`) | write |

| | A. One role for all workers | B. One role per node | C. No access control |
|---|---|---|---|
| What | control nodes get the root role. Workers read the prefixes above, and write below `/coreos.com/network/subnets` and `/cluster/frontends`, `backends` and `services`. The Flannel configuration and `/cluster/nodes` are written by a control node | as A, but a node writes only its own subnet and its own app entries | as today |
| Effort | medium. nix-infra: users in `init-node` and `destroy`, a command that turns it on, registration from a control node. Template: another start script for Flannel, the gateway off | large. Also a fixed subnet for each node, made before its first start, another place for `meta_data`, and rights that follow the apps of a node | none |
| Protects against | a node that adds members, locks out the operator, reads or deletes everything else, or sets the Flannel backend to `extension`. A destroyed node is locked out when its user is removed | also a node that takes the entry of another node | — |
| Does not protect against | a taken-over node that changes the routes, subnets and services of others | a node that names the WireGuard key of another node in its own entry, which can cut that node off; harmful values in its own entries | — |
| Risk | a missing right stops Flannel, confd or a container. The control nodes need an etcd without the known bypasses (§3.3) | the same, and a node that was off for more than 24 hours loses its subnet entry and needs the operator | — |

**Can a worker be kept from writing the entry of another node?** Only with B, and with the gaps in its column. That Flannel works with write access to one existing key is *inferred* from its source.

**Recommendation: A.** It removes the most serious part, full control of etcd from any node. B needs another layout of the keys and can follow later on top of A.

**Conditions, before it is turned on:**

- etcd 3.7.5, 3.6.18, 3.5.37 or later on all control nodes. With the defaults of NixOS that means 26.11. §3.3 has the way there.
- §5 A, because the peer port does not check roles for the replication.
- `ENABLE_GRPC_GATEWAY = "false"` in `extraConf` on all control nodes. This is a precaution (§3.3).

**Moving a running cluster:**

1. Make a snapshot of etcd. Meet the conditions above.
2. Use the changed nix-infra from here on. The present one registers and unregisters a node with the certificate of the node, which will no longer be allowed; `unregisterClusterNode` does not notice that the deletion was refused (`lib/cluster_node.dart:663-676`).
3. Update the workers with the changed start script of Flannel.
4. Make the user `root` with the role `root` **and a password**, as a way back in. Make a user for every control node with that role, and the role and the users of the workers, without passwords (`--no-password`). A user name has to be exactly the common name, with its blanks. Give the right on `/coreos.com/network/subnets` as a prefix without a slash at the end, because Flannel asks for exactly that prefix.
5. Compare the list of users with the list of nodes, and look at the roles of each control node (`etcdctl user get`). A node without a user is refused. If no control node has the root role, only the password of `root` can turn authentication off.
6. Run `etcdctl auth enable`. It works at once for the whole cluster. Then check Flannel, confd and the start of a container.

To go back, run `etcdctl auth disable` on a control node. The data does not change.

**Adding a node later:** its user must exist before its first rebuild, because Flannel needs etcd then.

**Effect on §4:** when `destroy` removes the user of a node, its certificate has no rights any more, also without a CRL. A leaked key of a node that is still in use needs the CRL, because the new certificate has the same name.

## 7. Firewall

| | A. NixOS firewall in the template | B. Hetzner firewall made by nix-infra | C. etcd on a Hetzner private network |
|---|---|---|---|
| What | open 2379 and 2380 only for the addresses of the nodes (`extraInputRules` or `extraCommands` in place of `allowedTCPPorts`) | `provision` creates servers with a base firewall (SSH and ICMP only). `init-ctrl` and `init-node` add the rules for the kind of node, before the node uses etcd. `destroy` removes its address | servers get a second, private address, and etcd listens only there |
| Effort | medium. nix-infra gives the template only the control nodes today, so it must also supply all other nodes | medium: a few calls of the API in `lib/providers/hcloud.dart`, which sets no firewall today (`createServer`, from line 219). `provision` knows only names, not what a server will be, hence the two stages | large: another address for each node in nix-infra, the certificates and the template |
| Protects against | connections to etcd from outside | the same, for all ports. Also while the server still runs Ubuntu, before NixOS is installed | the same |
| Does not protect against | the time before the first NixOS configuration; a taken-over node | a taken-over node; traffic in a private network, which this firewall does not filter | a taken-over node. The network is [not encrypted](https://docs.hetzner.com/cloud/networks/faq/), and lies in one network zone |
| Works for | Hetzner and own servers | Hetzner Cloud only | Hetzner Cloud only |
| Risk | every new or changed node needs a rebuild of all control nodes first, or it cannot reach etcd | a wrong rule locks out SSH. An address that was not removed can belong to another customer later. nix-infra takes every server of the Hetzner project as part of the cluster, so an unrelated server there would be allowed too, unless the nodes are marked | moving a running cluster means new certificates and new member addresses. Flannel uses all of `10.0.0.0/8` (`modules/flannel.nix:54`), so the network needs a range outside it |

**Recommendation: B.** It closes the ports from the first minute, needs no rebuild when a node is added, and does not depend on the template. For a cluster in `servers.yaml`, the pages should show the rule of A, to be set by hand.

**Rules** ([overview](https://docs.hetzner.com/cloud/firewalls/overview/) and [FAQ](https://docs.hetzner.com/cloud/firewalls/faq/) of Hetzner):

| Servers | Incoming | From |
|---|---|---|
| all | TCP 22 | everywhere, or addresses that the operator names |
| all | ICMP | everywhere |
| control nodes | TCP 2379 | all nodes of the cluster |
| control nodes | TCP 2380 | control nodes only |
| all except control nodes | UDP 51820 | all nodes of the cluster except control nodes |
| ingress nodes | TCP 80, 443 | everywhere |

- Everything else that comes in is blocked as soon as a firewall is applied. Outgoing traffic stays open as long as there is no outgoing rule.
- The rule for UDP 51820 has an effect only when the NixOS firewall opens the port too, which it does not today. Without both, the nodes depend on connections from the inside, as now.
- The firewall is free and remembers connections. A rule names addresses, not servers, so nix-infra has to keep the list.
- Limits: 5 firewalls on a server, 50 firewalls in all projects together, 500 effective rules in a firewall. Each different source address counts as one.
- A port that a project opens itself on the public address needs a rule too. nix-infra cannot know it, so there must be a way to name more ports.

**Moving a running cluster:** make the firewall with all rules, and apply it to one worker first. Check SSH, Flannel (`wg show`) and the public ports. Then take the other workers, and the control nodes one at a time. Hetzner's pages do not say what happens to open connections when a server gets its first firewall, so expect a short break. To go back, remove the firewall from the server; that works in the console too when SSH is blocked.

## 8. Open choices

One choice for each subject. The first option is the recommendation.

1. **Revocation:** A, a CRL; B, short-lived certificates; C, closed ports only.
2. **Client and peer certificates:** A, a list of allowed peers; B, a second CA. (C has no effect.)
3. **etcd roles:** A, one role for workers; B, one role per node; C, none.
4. **Firewall:** B, a Hetzner firewall by nix-infra; A, a NixOS rule in the template; C, a private network.

Also to decide, because it is a change to the public template: moving the etcd keys out of the Nix store (§3.2).

Declined options and the reasons are added here after the decision.

## 9. Not checked

- **Nothing was tried**: not the access with a node's key, not a CRL, not roles, not the firewall. The migration steps are derived from documentation and source.
- **The copies in the Nix store** were not looked at on a node.
- **Flannel** with write access to one key, and WireGuard between nodes when UDP 51820 is closed on both sides, as it is today.
- **Common names with blanks** as etcd users. The source has no rule against them.
- **Parts of the templates**: most of `app_modules/` and the `action.sh` scripts, the script `cli`, and in the machine template `modules/oci-containers.nix`.
- **Projects made from a template.** They can have other settings.
