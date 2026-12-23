NOTE: This are pre 1.0 releases, this means there can be breaking changes on minor releases without clear warnings.

## Unreleased
- SECURITY: `action` no longer prints its environment variables and its command. Before, it printed both on every run, also without `--debug`, so a password given with `--env-vars` or `--cmd` was left in the terminal and in CI logs: change such passwords if others can read those logs. With `--debug` it now prints the names of the variables and the script only. The command line itself is still visible to `ps` and in the shell history; see docs/SECRETS.md "Using Secrets in Actions" for how `action.sh` reads a deployed secret instead
- SECURITY: a password that is typed at a prompt (the files key and the CA passwords) is no longer shown. The terminal is restored afterwards, also on an error and on Ctrl-C (exit code 130). A new password is asked for twice: the CA passwords when `init` creates the CA, and the files key in a project without encrypted secrets. From a pipe, one line is read as before
- BEHAVIOUR CHANGE: `secrets store` refuses unexpected arguments (exit code 2). This includes `--secret=<value>` with several lines: before, the value was ignored, and the command stored what was on stdin instead or said that no secret was provided. Use `--secret-file` or stdin, which take several lines. `secrets store` with the secret on stdin and no `SECRETS_PASS`, or with text that is not UTF-8, now has a clear error
- docs/SECRETS.md now recommends `--secret-file` or stdin, and warns that `--secret=` is visible to `ps` and in the shell history. The hint for a missing secret during deployment names the right command (`nix-infra secrets store --name=... --secret-file=...`)
- for library users: new `actionEnvVarNames` (`lib/ssh.dart`)
- BEHAVIOUR CHANGE: `cmd`, `action`, `gc`, `rollback` and the commands that deploy and run `nixos-rebuild` (`fleet init-machine`, `update` and `deploy-apps`; `cluster init-ctrl`, `update-ctrl`, `init-node`, `update-node` and `deploy-apps`) now exit with code 1 when the remote command fails on any node, and name each node and its exit status (`ERROR! Command failed on: web-1 (exit 3)`, `ERROR: nixos-rebuild failed on web-1 (exit 1)`). Before, they exited with code 0. The output of every node is still printed first. A command killed by a signal counts as failed. `cluster init-node` and `update-node` now stop before the confd update, and `init-node` before the registration with etcd, when `nixos-rebuild` fails. A script that uses `cmd` with a command that exits non-zero on purpose (`systemctl status` of a stopped service, `grep` without a match) must allow for it. The MCP tools and `etcd` are not changed. See docs/FLEET.md and docs/CLUSTER.md "Exit Codes"
- BEHAVIOUR CHANGE: `action --save-as-secret` no longer stores the output of a failed action as the secret. It prints `ERROR! The action failed on <node> (exit <n>); nothing was saved.` and exits with code 1
- BEHAVIOUR CHANGE: a netrc bootstrap that fails on a node (for example a secret that the node cannot decrypt, or a `nix-daemon` that does not restart) now stops `deploy-apps` and `init-node` with an error that names the node, and a failed registration with etcd stops `init-node`; both were ignored before. The error of a secret that cannot be encrypted on a node now names the secret and the node instead of the `ssh` command line
- for library users: new `runCommandOverSshWithStatus`, which returns an `SshCommandResult` (`output`, `exitStatus`, `succeeded`), and the helpers `runWithStatus`, `runOrThrow` and `runOnNodes` (`lib/ssh.dart`). `runActionScriptOverSsh` now returns an `SshCommandResult` instead of the output, and removes the script from the node also when it fails. `nixosRebuild` throws when `nixos-rebuild` fails on a node. `runCommandOverSsh` is unchanged
- added the placeholder `[%%stateVersion%%]` for `configuration.nix`, so that `system.stateVersion` stays the same when a node is upgraded. Its value is the content of `/var/lib/nix-infra/state-version` on the node. The first deploy (`fleet init-machine` and `update`; `cluster init-ctrl`, `update-ctrl`, `init-node` and `update-node`) or `upgrade-nixos` writes that file with the release the node runs then, and nix-infra never changes it afterwards. A template opts in with `system.stateVersion = "[%%stateVersion%%]";` instead of `system.stateVersion = nixVersion;`; change existing projects before their next major upgrade. A template without the placeholder renders as before. See docs/ARCHITECTURE.md "Facts read on the node"
- BEHAVIOUR CHANGE: the same commands now read `[%%hwArch%%]` from the node (`uname -m`): `x86_64-linux` or `aarch64-linux`. Before, it was always `x86_64-linux`, so an ARM node got the wrong `system`. A node with another machine type, with unexpected output of `nixos-version`, or with a state version file that does not hold a release such as `25.11` stops the command before a configuration file is written to any target
- for library users: new `lib/node_facts.dart` with `readNodeFacts` (`NodeFacts`: `hwArch`, `runningVersion`, `stateVersion`), `renderBaseNixFiles`, `prepareBaseNixFiles` and the functions `nixSystemFromUname`, `majorNixosVersion`, `isNixosRelease` and `parseNodeFacts`. `deployMachine`, `deployClusterNode` and `deployControlNode` use it
- BEHAVIOUR CHANGE: `upgrade-nixos` (`fleet` and `cluster`, the same command) upgrades one node at a time, in the order of `--target`, and stops at the first failure. It prints which nodes were upgraded, which one failed (with the step and its exit status) and which were not started, and exits with code 1. Before, all nodes were upgraded in parallel, errors were ignored and the exit code was 0. It first reads every target and prints a plan. After the rebuild it checks the release and the state version file of the node, lists failed systemd units, and says when a reboot is needed for the new kernel. See docs/FLEET.md "Upgrade NixOS"
- BEHAVIOUR CHANGE: `upgrade-nixos` refuses a `--nixos-version` older than the release a node runs, before any node is changed, unless `--allow-downgrade` is given; before, it downgraded the node without a warning. A value that is not a release such as `26.05` is a usage error (exit 64)
- BEHAVIOUR CHANGE: `upgrade-nixos` within a release now updates `nixpkgs` in `/etc/nixos/flake.lock` on the node (`nix flake update nixpkgs`). Before, it only ran `nix-channel --update`, which a build from `/etc/nixos/flake.nix` ignores, so no packages were updated. The channel is still updated, for `nix-shell` on the node
- BEHAVIOUR CHANGE: `upgrade-nixos` to another release stops at a node whose `/etc/nixos/configuration.nix` or `flake.nix` is not what a deploy of the release it runs writes, unless `--force` is given: run `fleet update` or `cluster update-node` first. The files for the new release now use `[%%hwArch%%]` and `[%%stateVersion%%]` of the node, as the deploys do, and the rebuild uses the `nixos-rebuild` of the new release (no `--fast`). All rebuilds of `upgrade-nixos` now pass `--impure`, as the deploys do
- for library users: new `lib/nixos_upgrade.dart` (`NodeUpgrade`, `upgradeNode`, `upgradeNodes`, `checkUpgrade`), `nixosRebuildCommand` (`lib/provision.dart`), `compareNixosReleases` (`lib/node_facts.dart`) and `sftpReadString` (`lib/helpers.dart`)
- BEHAVIOUR CHANGE: an `--env` file that does not exist now stops the command with `ERROR: The --env file does not exist: <path>` and exit code 1, before a node or a cloud provider is contacted. Before, it was silently ignored and only the process environment was used. `nix-infra-machine-mcp` and `nix-infra-cluster-mcp` do not start then (`ERROR! ...`, exit code 2). Without `--env`, a missing `<working dir>/.env` is still allowed. A relative path is resolved against the working dir (`-d`), as before, so a script that passes both `-d "$WORK_DIR"` and `--env="$WORK_DIR/.env"` with a relative `WORK_DIR` other than `.` now stops: leave out `--env`, or pass `--env=.env` or an absolute path. See docs/ARCHITECTURE.md "Configuration and `.env`"
- BEHAVIOUR CHANGE: an absolute `--env` path is now read as it is. Before, it was joined to the working dir and never found
- BEHAVIOUR CHANGE: `init` now resolves a relative `--env` path against the working dir (`-d`), as the other commands do. Before, it was resolved against the current folder
- for library users: `loadEnv` throws an `Exception` when `envFileName` is given and the file does not exist, also for `'.env'`; pass `null` for the default file, which may be missing. An absolute `envFileName` is used as it is
- on Hetzner Cloud, the lists of servers, placement groups, SSH keys and server actions are now read page by page. Before, only the first page (25 entries) was read. In a project with more than 25 servers, a server on a later page was "not found", so every command failed for it, and the servers of the first page were listed more than once. A placement group after the first page was not seen, so `provision` tried to create it again. An SSH key after the first page was not found: `provision` and `ssh-key add` tried to register it again, and `ssh-key remove` did not remove it
- BEHAVIOUR CHANGE: `provision`, `ssh-key add` and `ssh-key remove` now stop with the error message of the Hetzner API and exit code 1 when the SSH keys cannot be listed (for example with an invalid `HCLOUD_TOKEN`). Before, the error was ignored and the key was taken as not registered
- for library users: `HetznerCloud` takes an optional `client` (`http.Client`), which sends every request to the Hetzner API, for example a `MockClient` in a test. By default the provider makes one client and uses it for all requests; before, each request had its own
- the MCP tool `test-environment` (nix-infra-dev-mcp) takes an optional `target` for `create` and `status`, with the same rule as `test-runner`: passed to `__test__/run-tests.sh` as the environment variable `TARGET`, never on the command line; other values are refused. `destroy` takes no target and refuses one (`destroy takes no target: it always uses the default node of run-tests.sh`), so it always uses the default node of the script. Its responses, `get_output` and `list_sessions` show the target. Without a target nothing changes. See docs/ARCHITECTURE.md "MCP Servers"
- the MCP tool `test-runner` (nix-infra-dev-mcp) takes an optional `target` for `run` and `reset`, passed to `__test__/run-tests.sh` as the environment variable `TARGET`, never on the command line (letters, digits, `-` and `_`, at most 63 characters, the first a letter or digit; other values are refused). Its responses, `get_output` and `list_sessions` show the target. Without a target nothing changes. The `run-tests.sh` of a project must read `TARGET` from the environment (`TARGET="${TARGET:-testnode001}"` instead of `TARGET=testnode001`) for it to take effect. See docs/ARCHITECTURE.md "MCP Servers"
- upgraded dartssh2 from 2.14 to 4.1 (key files work as before): SHA-1 key exchange, the `ssh-rsa` host key signature and CBC ciphers are no longer offered. A current OpenSSH (as on NixOS) is not affected; an old SSH server may refuse the connection, and the error then names the failed handshake (for example `No matching key exchange algorithm`) instead of a failed authentication. SSH and SFTP connections are now closed, and waited for, when their work ends (`upload` and the MCP tool `file-upload` also after an error); `port-forward` closes its connection when it is stopped (Ctrl-C) or when the SSH connection ends
- `--ssh-timeout` of the MCP servers now bounds the TCP connect, the SSH handshake, the login and each request to the `ssh-agent`, each of them (before: the TCP connect only), and also applies to the MCP tool `etcd`. The CLI still sets no timeout on the handshake and the login
- added keys from an `ssh-agent`: `SSH_KEY_MAP_PATH=<key map>` (in `.env` or the environment; absolute or relative to the project) names a JSON key map that says which key of the agent at `SSH_AUTH_SOCK` each machine uses (`nodes.<name>`, else `default`), or that its key is not available. A machine that the map names is reached only with that key, with no fallback, by every command and MCP tool; the private key stays in the agent. `SSH_AUTH_SOCK` alone changes nothing. The map is read again each time the machines are listed, so a running MCP server sees a map that was written again. Without a key map nothing changes. See docs/ARCHITECTURE.md "SSH keys" and docs/SECURITY.md "Keys from an ssh-agent"
- with a key map, `SSH_KEY` / `--ssh-key` is optional for the commands that only connect, and the MCP servers start without `SSH_KEY`. `provision` (on Hetzner Cloud) and `ssh-key add` register the public key of the `default` entry under the key name, so they still need it (a key map without a usable `default` entry is an error there). A key map that cannot be read, or does not follow its schema, stops a command before it connects, or the start of an MCP server
- the MCP tools and the stderr of the MCP servers no longer show the path of a key file (a missing key file now gives `The SSH key file of machine "<name>" does not exist.`), of the key map or of the agent socket; the errors of the agent mode have their own texts (docs/ARCHITECTURE.md "SSH keys", "Errors"). A key file that cannot be parsed no longer shows the text of the parser, and a key file with a passphrase says so. `provision` now shows a key error of its install step as `ERROR! <text>` (before: only with `--debug`)
- `ssh-key add` without `--name` stops with a clear error; it failed with a type error before
- the dev MCP server passes `SSH_KEY_MAP_PATH` (as an absolute path) and `SSH_AUTH_SOCK` to the scripts of `test-runner` and `test-environment` when a key map is set, also when they come from `.env`
- BEHAVIOUR CHANGE: the MCP tool `file-upload` uploads only files inside the project folder (relative paths; hidden files, `..`, absolute paths, the folders `ssh/` and `secrets/`, and symbolic links that leave the folder are refused). Relative paths are now taken from the project folder, not from the current folder of the server. In an uploaded folder, hidden entries (`.git`, `.env`) are no longer uploaded, and a refused entry (such as a symbolic link that leaves the folder) refuses the whole call. All paths are checked before a machine is contacted. Callers that uploaded files from outside the project must copy them into it first. See docs/SECURITY.md "File Upload"
- the public key (root's authorized key `[%%sshKey%%]` and the key registered at Hetzner) is `<private key>.pub` when it exists, else derived from the private key
- BEHAVIOUR CHANGE: `ssh_key` of `servers.yaml` is now also used by the registry, certificate, secrets and provision steps, which built the path `ssh/<name>` from the key name before. This changes the key file for a node whose `ssh_key` is not `ssh/<name>`; the public key of such a node is now `<ssh_key>.pub` (or derived) instead of `ssh/<name>.pub`
- a missing SSH key name (`SSH_KEY` / `--ssh-key`) is reported as `No SSH key configured. Set SSH_KEY in .env or the environment, or pass --ssh-key=<name>.` (`provision`: `... This command gives the key name to the cloud provider.`) and the command exits with code 1; earlier versions failed with `type 'Null' is not a subtype of type 'String'` (`provision`: `Null check operator used on a null value`). An empty `--ssh-key` or `SSH_KEY` counts as not set
- for library users: `ProviderFactory.autoDetect`, `SelfHosting.load` and `HetznerCloud` have optional `sshKeyMapPath` and `sshAgentSocket` parameters (default: no change), and `ClusterNode` has `keySource`. New: `lib/ssh_identity.dart` (`identitiesOf`, `publicKeyOf`, `sshCommand`), `lib/ssh_key_map.dart`, `lib/ssh_agent.dart` and `lib/ssh_key_errors.dart`; `getSshClient` takes optional `timeout` and `identities`. `runCommandOverSsh` and the MCP tool `file-upload` get the key before they connect, so a machine whose key is not available is not contacted. Removed `getSshKeyAsPem` (`lib/helpers.dart`), which had no caller left; use `getSshKeyAsPemFromNode` or `publicKeyOf`
- `registry list-images` works again: it read a `--batch` flag that it does not declare, so every call stopped with a usage error (exit 64). It no longer asks for confirmation (it asked "Are you sure you want to publish this image?")
- `cluster -d`, `--ssh-key` and `--env` now reach the `cluster etcd ...` commands; before, they were ignored and the command ran in `.` without the key. An option given to `etcd` or after the subcommand name still wins
- `deploy-apps` (and the other commands that send `.nix` files with placeholders) no longer reads placeholders in Nix comments: a `[%%...%%]` in a `#` or `/* */` comment is left as it is and is not taken for a secret. A comment such as `# nix-infra detects these [%%secrets/...%%] patterns` was read as a secret named `...` and stopped the deployment. Placeholders in strings are replaced as before, also on a `#` line inside a `''...''` string. See docs/SECRETS.md "Placeholders in Comments"
- BEHAVIOUR CHANGE: `deploy-apps` prepares every target node locally before it changes one: it substitutes the node configuration, checks the secret names and reads all secrets. An invalid secret name or a secret that cannot be read now stops the command before anything is written to a node. Then each node gets, in this order, its secrets, the netrc bootstrap, the app modules, `nodes/<name>.nix`, and last the secrets it no longer uses are removed. Before, `nodes/<name>.nix` was written first, so an error left the node with a configuration whose app modules were not copied, and a following `nixos-rebuild` failed with `path '.../app_modules/<module>' does not exist`. A secret that the configuration refers to more than once is now deployed once. See docs/SECRETS.md "Deployment Flow"
- an invalid secret name (empty, with `/` or starting with `.`) is now reported as `ERROR: Invalid secret name "<name>" [in <file>]: ...` with exit code 1, also by `secrets store`; before, it was `Invalid argument (name): ...` with exit code 64, as if the command line was wrong
- for library users: `substitute()` has an optional `skipNixComments`, and the new `lib/nix_comments.dart` has `nixComments` and `isInNixComment`. `readSecret`, `saveSecret`, `secretExists` and `migrateSecret` throw `InvalidSecretName` instead of `ArgumentError`; new `isValidSecretName`. New `prepareAppDeployment` and `AppDeployment` (`lib/cluster_node.dart`) and `loadSecretsForDeploy`, `deploySecretsOnNode` and `removeUnusedSecretsOnNode` (`lib/secrets.dart`); removed `syncSecrets`, use these instead

## 0.18.0-beta
- SECURITY: secret files made by earlier versions are NOT encrypted. `secrets store` and `--save-as-secret` ran `openssl enc -pbkdf2 -a` without a cipher, which only encodes the value as base64, and the documentation wrongly said the files were encrypted and safe for version control. Upgrade nix-infra on every computer that deploys, run `nix-infra secrets migrate`, and rotate the secrets if the `secrets/` folder was ever committed, copied or shared. Keep `secrets/` ignored in git. See docs/SECRETS.md "Migrating existing secrets"
- secrets are now written as `nix-infra-secret/v2` files: AES-256-GCM with an authenticated header, encrypted in-process (no openssl child process, the value never on a command line or on disk in plaintext), atomic write with a read-back check, mode 400
- `SECRETS_PASS` can be a generated files key (`nisk1_...`, HKDF-SHA256, recommended) or a password (PBKDF2-HMAC-SHA256, 600000 iterations, about 2.4 s per derivation)
- legacy files are still read: base64 (with a warning that lists them) and OpenSSL `Salted__` AES-256-CBC files (PBKDF2, EVP_BytesToKey SHA-256 or MD5); deployed values are byte-for-byte the same as before
- BREAKING: a secret that exists but cannot be read (wrong key, damaged file, unknown format) now stops the deployment of the node with `ERROR! Secret '<name>' could not be read: <reason>`; earlier versions skipped it silently
- BREAKING: `secrets store` and `--save-as-secret` no longer replace an existing secret; use `secrets store --overwrite`
- BREAKING: a variable set in the process environment now wins over the same name in `.env` (before, `.env` won). This applies to every command, the MCP servers, `init` and `cert`. An empty variable does not hide a `.env` value. If you export a variable (for example `HCLOUD_TOKEN` or `SECRETS_PASS` for another project) and relied on `.env` to replace it, unset it. A wrapper script that sources `.env` still replaces exported values before nix-infra starts. See docs/SECRETS.md "The key (SECRETS_PASS)" and docs/ARCHITECTURE.md "Configuration and `.env`"
- `loadEnv` has an optional `processEnvironment` parameter, and the new `envWithProcessPrecedence` (`lib/helpers.dart`) builds the env for library callers
- added `nix-infra secrets migrate` (`--dry-run`, `--batch`) to encrypt legacy files as v2, and `--new-key-env <VAR>` to re-encrypt all files with a new key (can be run again after a failure)
- added `nix-infra secrets list` (name, format, kind, created, modified; no key needed)
- added `nix-infra secrets new-key` to print a generated files key
- the netrc bootstrap writes a line break after each decrypted entry, so two netrc secrets no longer join on one line
- an older nix-infra cannot read v2 files and skips them during deployment: upgrade every computer that deploys before storing or migrating secrets
- `provision --debug --batch` now exits with code 3 after the install because the nodes are not rebooted; this stops chained scripts from running later steps against the old OS
- `provision --debug` now pauses after the install so you can reboot the nodes manually, then runs the conversion check once (no retries); with `--batch` the check is skipped
- the install script now runs `switch-to-configuration boot` with `NIXOS_INSTALL_BOOTLOADER=1`, so the bootloader is reinstalled on every run; a retried install wipes the ESP and previously left it without an EFI boot file
- on EFI nodes the install verifies that an EFI boot file exists under `/boot` after the bootloader step, `NIX_INFRA_FAIL` otherwise
- `provision --debug` no longer runs the conversion check and retry loop; the nodes are not rebooted in debug mode, so the check always saw the old OS and the retries destroyed a good install
- `--debug` is now a global option on the root command (`nix-infra --debug cluster provision ...`); the group-level flag still works as an alias
- hardened the provision install script: every step must succeed (nixos-infect, configuration.nix install, system profile, bootloader install, GRUB menu check); on failure the node is NOT rebooted and stays reachable over SSH, and the output contains a `NIX_INFRA_FAIL <node>: <reason>` line
- the install now prints node boot facts as `NIX_INFRA_FACT` lines (boot_mode EFI/BIOS, disks, efibootmgr entries), visible also without `--debug`
- synced jhsware/nixos-infect with upstream elitak/nixos-infect (EFI sysmount support, non-EFI fixes, default channel 25.11)
- nixos-infect PROVIDER is now passed explicitly per node because upstream removed working autodetection; servers.yaml is the source of truth (`provider: hetzner` gets `PROVIDER=hetznercloud`, static `ip` gets none), servers listed by the Hetzner Cloud provider always get `PROVIDER=hetznercloud`
- removed the unused `--provider` option on `provision`; the provider is auto-detected and servers.yaml cannot be overridden
- added optional `vpn` parameter per server in servers.yaml (name of VPN connection required to reach the server), exposed by the MCP list-available-nodes tool and in SSH connection error hints so agents can ask the user to start the VPN
- MCP tools now use a 10s SSH connect timeout by default (fail fast when a server is unreachable); override with --ssh-timeout=<seconds> on poor connections

## 0.17.0-beta
- added support for converting RHEL-based servers to NixOS (self hosting)
- fixed bug in ascii progress bar that made it wander to the bottom of the screen
- removed static reference to .env

## 0.16.0-beta
- BREAKING: removed legacy commands
- added support for self hosting by configuring server.yaml file
- stability improvements
- documentation improvements
- clean up
- improved test coverage
- fixed test runner, test environment support for MCP tool
- added building linux binaries for MCPs (experimental)

## 0.15.0-beta
- improve MCP tools and docs

## 0.14.0-alpha
- improve safety guards for MCP tools

## 0.13.0-alpha
- split mcp sysops tool into cluster and machine

## 0.12.1-alpha
- fix NixOS upgrade command
- added an experimental MCP test runner (WIP)
- added filesystem access and initial safety guards to MCP tools

## 0.11.0-alpha
- BREAKING: new cli command structure with separate cluster and fleet operations

## 0.10.0-alpha
- added support of forming a fleet of standalone machines

## 0.9.6-alpha
- support placement groups to remove single point of failure due nodes being on the same physical machine

## 0.9.5-alpha
- more robust conversion to NixOS with retry

## 0.9.4-alpha
- improve secrets handling

## 0.9.2-alpha
- improving cluster formation

## 0.9.1-alpha
- added workflow to generate linux binary for releases

## 0.9.0-alpha
- first release, macOS only