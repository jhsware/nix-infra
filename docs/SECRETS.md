# Secrets Management

nix-infra provides encrypted secrets management using systemd-creds. Secrets are encrypted locally, stored in your project, and deployed to nodes during `deploy-apps`.


## How Secrets Flow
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


1. **Store** — Secrets are encrypted with AES-256-GCM (`nix-infra-secret/v2`, see [Encryption](#encryption)) and saved in the local `secrets/` directory
2. **Deploy** — During deployment, secrets are decrypted locally, sent over SSH, and re-encrypted on the target using `systemd-creds encrypt`
3. **Runtime** — systemd services decrypt secrets at startup using systemd-creds

## Storing Secrets

The `secrets store` command accepts secret values from three sources. Use a file or stdin; both take values with one or several lines.

### From a File

```sh
nix-infra secrets store --name="github-netrc" --secret-file="./github-netrc"
```

Delete the file afterwards, and do not commit it.

### Piped via stdin

```sh
# From a program that prints the secret, such as a password manager
pass show api-key | nix-infra secrets store --name="api-key"

# Typed, without showing it (bash and zsh)
read -rs VALUE && printf '%s' "$VALUE" | nix-infra secrets store --name="api-key"; unset VALUE
```

stdin holds the secret here, so the files key cannot be asked for: set `SECRETS_PASS` in the environment or in `.env`.

### Inline Value (not recommended)

```sh
nix-infra secrets store --name="log-level-token" --secret="not-a-real-secret"
```

> **Warning:** a value given with `--secret` is visible to other programs on your computer (`ps`) while the command runs, and it stays in the history of your shell. Use it only for values that are not secret, such as in a test.

`--secret=<value>` takes one line only. A value with a line break is refused.

### Rules for all sources

The `--secret` and `--secret-file` options are mutually exclusive. If neither is provided and stdin has piped data, it will be read automatically. If no secret is provided from any source, the command exits with an error.

The value must be UTF-8 text. It is stored as it is given. When it is read (`secrets read`, deployment), one line break at the end is left out and CRLF becomes LF.

### Replacing a secret

`secrets store` does not replace an existing secret; it exits with an error. Add `--overwrite` to replace it:

```sh
nix-infra secrets store --name="github-netrc" --secret-file="./github-netrc" --overwrite
```

## Reading Secrets

The `secrets read` command decrypts and displays a stored secret. This is useful for verifying secret contents without deploying.

```sh
nix-infra secrets read --name="github-netrc"
```

The secret is decrypted using `SECRETS_PASS` and printed to stdout. Use `--batch` to suppress interactive prompts (reads the key from the environment or `.env` only; the environment wins, see [The key](#the-key-secrets_pass)). A secret that cannot be read (wrong key, damaged file, unknown format) prints an error and exits with code 1.

## Storing Action Output as Secrets

When running remote actions (e.g., creating a database user), you can capture the output as a secret:

```sh
# Cluster mode
nix-infra cluster action \
  --target="service001" \
  --app-module="mongodb" \
  --cmd="create-user" \
  --save-as-secret="mongodb-app-credentials"

# Fleet mode
nix-infra fleet action \
  --target="db-server-1" \
  --app-module="postgresql" \
  --cmd="create-user" \
  --save-as-secret="pg-credentials"
```

The output of the action is encrypted and stored as a secret: stdout and stderr together, so `action.sh` must print nothing but the secret, also no warning. This only works with a single target node (you cannot save multiple secrets at once).

When the action fails (`action.sh` exits with another status than 0), nothing is saved and the command exits with code 1: `ERROR! The action failed on <node> (exit <n>); nothing was saved.` The output is not printed, because it may hold a part of the secret; to see why it failed, run the action without `--save-as-secret`.

## Using Secrets in Actions

Do not pass a secret with `action --env-vars` or `--cmd`. nix-infra does not print them (with `--debug` it prints the names of the variables only), but both are part of the command line on your computer: `ps` can show them there, and your shell history keeps them. On the node, `ps` can show the arguments of `--cmd`; the variables are sent in a file that only root can read, which is removed before `action.sh` starts.

Let `action.sh` read a secret that is deployed on the node instead:

```sh
# app_modules/postgresql/action.sh
PGPASSWORD="$(systemd-creds decrypt /root/secrets/db-password -)"
export PGPASSWORD
```

The secret is on the node when the configuration of that node refers to it (`[%%secrets/db-password%%]`, see [Secret Placeholders in Configuration](#secret-placeholders-in-configuration)) and was deployed. A placeholder in `--env-vars` does not help: `[%%secrets/db-password%%]` becomes the name of the secret, `db-password`, not its value.

## Encryption

Secrets are encrypted locally, in the nix-infra process (OpenSSL is no longer used), and written to `secrets/<name>` as `nix-infra-secret/v2` files. The value is never passed to a child process and never written to disk in plaintext.

```text
nix-infra-secret/v2
kind: text | github-netrc
created: <UTC ISO 8601, seconds>
kdf: hkdf-sha256 | pbkdf2-hmac-sha256
iterations: <only for pbkdf2>
salt: <base64, 16 bytes>
cipher: aes-256-gcm
nonce: <base64, 12 bytes>
key_id: <8 hex, only for hkdf>
---
<base64 of ciphertext and 16-byte tag, 64 characters per line>
```

- **Cipher** — AES-256-GCM with a new random salt and nonce for every file. The header (everything before `---`) is the authenticated data, so a changed header or body makes decryption fail instead of returning a wrong value.
- **kind** — `github-netrc` when the value is one netrc entry `machine api.github.com login x-access-token password <token>`, else `text`.
- **created** — When the value was stored. `secrets migrate` keeps it, or uses the modification time of the old file.

### The key (SECRETS_PASS)

nix-infra looks for the files key in this order and uses the first non-empty value:

1. `SECRETS_PASS` in the process environment, for example `SECRETS_PASS=… nix-infra …`, an exported variable, a CI secret, or a sysops terminal that has `SECRETS_PASS` in its grants;
2. `SECRETS_PASS` in the project `.env` (or the file given with `--env`);
3. `SECRETS_PWD` (deprecated), process environment then `.env`;
4. the interactive prompt, which is not used with `--batch`. What you type is not shown. In a project without encrypted secrets the key is new, so it is asked for twice.

An empty variable in the environment (`SECRETS_PASS=`) does not hide the `.env` value. A `SECRETS_PASS` in `.env` still wins over a `SECRETS_PWD` in the environment. Before 0.18.0-beta, `.env` won over the environment.

#### Wrapper scripts

A script that runs `source .env` (or `. "$ENV"`) before it calls nix-infra replaces an exported `SECRETS_PASS` with the `.env` value before nix-infra starts, so the environment no longer wins. The project `cli` scripts of the nix-infra-machine and nix-infra-ha-cluster templates do this. When the key is supplied another way (CI, the sysops vault), remove `SECRETS_PASS` from `.env`, or make the script keep an existing value, for example with `: "${SECRETS_PASS:=…}"` or by skipping the line when the variable is set.

### Generated files key or password

`SECRETS_PASS` can be one of two kinds of key:

| | Generated files key (recommended) | Password |
|---|---|---|
| Looks like | `nisk1_` followed by 43 base64url characters (256 random bits) | Any other text |
| Made with | `nix-infra secrets new-key` | You choose it |
| Key derivation | HKDF-SHA256 (instant) | PBKDF2-HMAC-SHA256, 600000 iterations |
| Time per secret | Milliseconds | About 2.4 s per derivation (measured on a developer laptop); storing a secret derives twice (encrypt and read-back check), about 5 s |
| `key_id` in the header | Yes: a wrong key is reported before decryption | No |

A generated key is stronger and much faster. A password is accepted so that existing projects keep working; to change to a generated key, see [Changing the files key](#changing-the-files-key).

Secret files are stored in the `secrets/` directory with file mode `400` (owner read-only). The directory itself is created with mode `700` if it doesn't exist. Each file is written atomically: to a temporary file `secrets/.tmp-<random>` (mode 600), read back and decrypted to check it, then renamed into place.

**Keep `secrets/` out of version control.** The project templates (`nix-infra-machine`, `nix-infra-ha-cluster`) have `secrets/*` in `.gitignore`; keep it there. Files made by earlier versions are not encrypted (see below), and even v2 files are only as strong as the key.

## Formats that nix-infra reads

nix-infra reads three formats and writes only v2:

| Format | `secrets list` shows | What it is | Protection | Key needed to read |
|---|---|---|---|---|
| `nix-infra-secret/v2` | `v2` | AES-256-GCM, described above | Encrypted; a changed file is refused | Yes |
| Legacy OpenSSL | `openssl` | `openssl enc -aes-256-cbc [-pbkdf2] -a` output (`Salted__`, AES-256-CBC). nix-infra tries, in order, PBKDF2-HMAC-SHA256 with 10000 iterations, EVP_BytesToKey with SHA-256 and EVP_BytesToKey with MD5 | Encrypted, but a change to the file may not be noticed | Yes |
| Legacy base64 | `plain` | Base64 of the plain value | None | No |

> **A coming release will refuse the two legacy formats**, unless a flag allows them. `secrets list` and `secrets migrate` will keep reading them. This release still reads them, and prints one warning that lists the files of each format when it reads one. Run `nix-infra secrets migrate` now (see below).

> **Warning: secret files made by nix-infra before 0.18.0-beta are NOT encrypted.** Earlier versions ran `openssl enc -pbkdf2 -a` without a cipher, which only encodes the value as base64. Anyone who can read such a file can read the secret, and anyone who can write to `secrets/` can replace a secret with such a file without knowing the key.

An OpenSSL file made with another cipher (for example AES-128) cannot be read. Decrypt it manually with `openssl enc -d -a -<cipher> [-pbkdf2] [-md <digest>] -in <file>` and store the value again.

`readSecret` returns the same value as earlier versions for every format (line breaks normalized to `\n`, the final line break removed), so deployed secrets do not change when a file is migrated.

## Migrating existing secrets

1. **Upgrade nix-infra on every computer that deploys** (and in CI) first. An older nix-infra cannot read v2 files and skips such a secret during deployment, so the node runs without it.
2. **Check the folder:**

   ```sh
   nix-infra secrets list
   nix-infra secrets migrate --dry-run
   ```

3. **Migrate:**

   ```sh
   nix-infra secrets migrate
   ```

   The command lists the files it will change (name, current format, action) and asks for confirmation (`--batch` skips the question). Each legacy file is decrypted (`SECRETS_PASS` is needed for OpenSSL files, and for all files to write v2), encrypted as v2 with `SECRETS_PASS`, and replaced atomically with mode 400. v2 files are not changed. No plaintext and no backup copy is written. A file that cannot be read is reported and left unchanged, and the command exits with code 1; fix it and run the command again.
4. **Rotate the secrets that were exposed.** If the `secrets/` folder was ever committed, copied or shared while it held base64 files, treat those values as public: change them at the source (database passwords, API tokens, ...), store the new values with `nix-infra secrets store --overwrite`, and deploy.

### Changing the files key

To move to a new key (for example from a password to a generated key):

```sh
nix-infra secrets new-key > new-key.txt   # the key on stdout, instructions on stderr
export NEW_SECRETS_PASS="$(cat new-key.txt)"
nix-infra secrets migrate --new-key-env NEW_SECRETS_PASS
```

`--new-key-env <VAR>` re-encrypts every file (v2 and legacy) from the key in `SECRETS_PASS` to the key in `<VAR>`. It refuses when the variable is missing, empty, equal to `SECRETS_PASS`, or starts with `nisk1_` but is not a valid generated key. Files that the new key already opens are skipped, so after a failure you can run the command again until it succeeds; keep both keys until then.

When it succeeds, store the new key as `SECRETS_PASS` (in `.env`, or in the sysops vault) and remove the old value from every place that supplies it. A stale `.env` line is used whenever the environment has no `SECRETS_PASS`. Then remove `NEW_SECRETS_PASS` and delete `new-key.txt`. Every computer that deploys needs the new key.

## Listing secrets

```sh
nix-infra secrets list
```

Prints one line per file in `secrets/`: name, format (`v2`, `openssl`, `plain`, `unknown`, or `link` for a symbolic link, which is not followed), kind and created (v2 only), and the modification time. Names that start with `.` are ignored. No key is needed and nothing is decrypted.

## Generating a files key

```sh
nix-infra secrets new-key
```

Prints a new generated files key (`nisk1_...`) on stdout, once, and the instructions on stderr, so `nix-infra secrets new-key > key.txt` captures only the key. In a new project, store it as `SECRETS_PASS`. In a project that already has secret files, follow [Changing the files key](#changing-the-files-key).

## Secret Placeholders in Configuration

Node configuration files use placeholder syntax to reference secrets:

### Regular Secrets

```nix
# In nodes/worker001.nix:
services.myapp.credentialFile = "/root/secrets/[%%secrets/api-key%%]";
```

During deployment, `[%%secrets/api-key%%]` is replaced with the secret name (`api-key`), and the actual encrypted secret file is deployed to `/root/secrets/api-key` on the target node.

### Placeholders in Comments

In a `.nix` file, a placeholder in a Nix comment (`# ...` or `/* ... */`) is left as it is: it is not replaced and the secret is not deployed. A comment can show the syntax, such as `# nix-infra deploys the [%%secrets/<name>%%] placeholders`. A placeholder in a string is replaced, also on a line that starts with `#` inside a `''...''` string (such as a shell script), because that line is part of the string and not a Nix comment.

### Netrc Secrets (Pre-Build Bootstrap)

```nix
# In nodes/worker001.nix:
infrastructure.netrc-file.credentials = [
  "[%%secrets.netrc/github-netrc%%]"
  "[%%secrets.netrc/gitlab-netrc%%]"
];
```

The `[%%secrets.netrc/<name>%%]` pattern works like regular secrets (deployed encrypted via `deploySecretsOnNode`), but additionally triggers a **pre-build bootstrap step**: before `nixos-rebuild switch`, nix-infra decrypts and combines all netrc secrets into `/run/keys/combined-netrc` on the remote machine. This solves the bootstrap problem where `nixos-rebuild` needs netrc credentials to fetch from private repos (e.g., via `builtins.fetchTarball`), but the NixOS module's `ExecStartPre` only runs after a successful rebuild.

See [PRIVATE_REPO_PACKAGES.md](./PRIVATE_REPO_PACKAGES.md) for a detailed guide on building packages from private repositories.

### Variable Substitution


Secret values can themselves contain placeholders that are resolved during deployment. The substitution system provides these variables:

| Variable | Description |
|----------|-------------|
| `[%%localhost.hostname%%]` | The target node's name |
| `[%%localhost.ipv4%%]` | The target node's public IP |
| `[%%localhost.overlayIp%%]` | The target node's overlay network IP (cluster mode) |
| `[%%nodeName.ipv4%%]` | Any node's public IP by name |
| `[%%nodeName.overlayIp%%]` | Any node's overlay IP by name (cluster mode) |

## Deployment Flow

When `deploy-apps` runs, the deployment pipeline handles secrets automatically. It first prepares every target node, and only then changes the nodes:

1. **Scan config files** — The `substitute()` function replaces the placeholders in the node config file and collects the `[%%secrets/...%%]` and `[%%secrets.netrc/...%%]` names, building a list of expected secrets (and a separate list of netrc secrets). Placeholders in Nix comments are skipped.

2. **Check and read the secrets locally** — `prepareAppDeployments()` checks each name, and reads and decrypts each expected secret once with `SECRETS_PASS`, before any node is contacted. In cluster mode it then reads the overlay addresses from etcd. Last, it applies the variable substitutions (node IPs, overlay IPs, etc.) to the secrets and the node config.
3. **Deploy secrets** — `deploySecretsOnNode()` encrypts each secret on the remote node with `systemd-creds encrypt` into `/root/secrets/`. When that fails, the command stops with `ERROR: Encrypting the secret "<name>" failed on <node> (exit <n>)`.
4. **Bootstrap netrc** — If any `secrets.netrc/` placeholders were found, nix-infra decrypts and combines them into `/run/keys/combined-netrc` on the remote machine via SSH. This happens before `nixos-rebuild` so that Nix can authenticate to private repos during the build. The file is written under another name that only root can read, and gets its own name, with mode 0400, when it is complete. When a step fails, the command stops with `ERROR: The netrc bootstrap failed on <node> (exit <n>)`, before the app modules and the node config of that node are written. The error names a secret that the node cannot decrypt, and the netrc file of the deployment before stays in place. A netrc secret that is missing locally and on the node is skipped (see the warning below).
5. **App modules and node config** — `app_modules/` is copied to the node, then the node config file. The node config is written after the modules it imports.
6. **Rebuild** — With `--rebuild`, `nixos-rebuild` runs on the node.
7. **Remove unused secrets** — Only on a node where `nixos-rebuild` succeeded, see below.

If a referenced secret doesn't exist in the local `secrets/` directory, `deploy-apps` prints a warning and continues. The warning includes instructions for creating the missing secret.

If a placeholder gives an invalid secret name (empty or starting with `.`, such as `[%%secrets/%%]` or `[%%secrets/.x%%]`), the command stops in step 2 with `ERROR: Invalid secret name "<name>" in <file>: ...`. If a referenced secret exists but cannot be read (wrong key, damaged file, unknown format), it stops in step 2 with `ERROR! Secret '<name>' could not be read: <reason>` (never the value). In both cases no node has been changed. Earlier versions skipped an unreadable secret silently, and wrote the node config before they read the secrets, so an error left the node with the new config and the old app modules.

`cluster init-node` does steps 1 and 2 before it makes a certificate or changes a node. There, a secret that is missing locally is an error too: store every secret that the node config refers to first. The overlay address of a new node is not in etcd until the node has run its first configuration, so run `deploy-apps --rebuild` afterwards when a config or a secret uses it.

### Unused secrets

A secret in `/root/secrets` is unused when the node config (`nodes/<name>.nix`) no longer refers to it. The running system may still need it until the new configuration is active, so:

- After a successful `nixos-rebuild` in `deploy-apps` or `cluster init-node`, the unused secrets of that node are removed, and the command prints the name of each one.
- When `nixos-rebuild` fails on a node, nothing is removed from it.
- Without a rebuild (the default of `cluster deploy-apps`, and `fleet deploy-apps --no-rebuild`), they stay. The command prints their names, and the next `deploy-apps` with `--rebuild` removes them.
- When `nodes/<name>.nix` does not exist, nothing is removed, and a warning names the path.

A `rollback` returns to an earlier configuration, which may need a secret that was removed. In that case, restore the reference in the node config and run `deploy-apps` again.

## Netrc Credentials for Private Repositories

### The Problem

Some NixOS builds need credentials to fetch source from private repositories (e.g., via `builtins.fetchTarball`). The Nix daemon requires a netrc file to authenticate these requests. However, Nix only supports a single `nix.settings.netrc-file` per machine, so when you have multiple private repository credentials (e.g., GitHub and GitLab), they must be combined into one file.

For a detailed guide on building packages from private repositories, including common pitfalls and the full architecture, see [PRIVATE_REPO_PACKAGES.md](./PRIVATE_REPO_PACKAGES.md).

### The Solution: NixOS Module + systemd LoadCredentialEncrypted

A NixOS module (`modules/netrc.nix`) handles credential management declaratively using systemd's `LoadCredentialEncrypted` and an `ExecStartPre` script:

1. **nix-infra deploys encrypted secrets** to `/root/secrets/` using the `[%%secrets.netrc/...%%]` pattern (which also adds them to `expectedSecrets` for deployment)
2. **The NixOS module configures nix-daemon's systemd service** with:
   - `LoadCredentialEncrypted` entries for each credential, pointing at `/root/secrets/<name>`
   - An `ExecStartPre` script that reads decrypted credentials from `$CREDENTIALS_DIRECTORY/<name>` and combines them into a single netrc file
   - `ExecStopPost` to clean up the decrypted combined file
3. **`nix.settings.netrc-file`** is set declaratively to the combined file path

This approach is self-healing: after reboot or daemon restart, `ExecStartPre` automatically re-creates the combined netrc from encrypted copies.

### Setup

#### 1. Add the NixOS module to your project

Create `modules/netrc.nix` in your infrastructure project:

```nix
{ config, lib, pkgs, ... }:

let
  cfg = config.infrastructure.netrc-file;
in
{
  options.infrastructure.netrc-file = {
    target = lib.mkOption {
      type = lib.types.str;
      default = "/run/keys/combined-netrc";
      description = "Path where the combined netrc file will be written.";
    };

    credentials = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = ''
        List of encrypted credential names in /root/secrets/ to combine
        into a single netrc file. Each credential is decrypted by systemd
        via LoadCredentialEncrypted and concatenated into the target file.
      '';
    };
  };

  config = lib.mkIf (cfg.credentials != []) {
    systemd.services.nix-daemon.serviceConfig = {
      LoadCredentialEncrypted =
        map (name: "${name}:/root/secrets/${name}") cfg.credentials;

      ExecStartPre = [
        "+${pkgs.writeShellScript "combine-netrc" ''
          set -euo pipefail
          target="${cfg.target}"
          mkdir -p "$(dirname "$target")"
          : > "$target"
          ${lib.concatMapStrings (name: ''
            cat "$CREDENTIALS_DIRECTORY/${name}" >> "$target"
            printf '\n' >> "$target"
          '') cfg.credentials}
          chmod 0400 "$target"
        ''}"
      ];

      ExecStopPost = [
        "+${pkgs.writeShellScript "cleanup-netrc" ''
          rm -f "${cfg.target}"
        ''}"
      ];
    };

    nix.settings.netrc-file = cfg.target;
  };
}
```

Import it from `modules/default.nix`:

```nix
{
  imports = [
    ./netrc.nix
    # ... other modules
  ];
}
```

Since `configuration.nix` (deployed during init) already imports `./modules/default.nix`, the module is available from the very first `nixos-rebuild switch`.

#### 2. Create the netrc files

```
machine api.github.com
login x-access-token
password ghp_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
```

Save as `./github-netrc` (do not commit this file).

**Important:** The `machine` field must exactly match the hostname in the URL being fetched. For packages using `builtins.fetchTarball` with GitHub API URLs, use `machine api.github.com`. Using `machine github.com` will NOT work — the Nix daemon matches netrc entries by hostname. See [PRIVATE_REPO_PACKAGES.md](./PRIVATE_REPO_PACKAGES.md) for details on hostname matching.

#### 3. Store them as secrets

```sh
nix-infra secrets store --name="github-netrc" --secret-file="./github-netrc"
nix-infra secrets store --name="gitlab-netrc" --secret-file="./gitlab-netrc"
```

#### 4. Reference in your node configuration

```nix
# In nodes/worker001.nix:
infrastructure.netrc-file = {
  target = "/run/keys/combined-netrc";
  credentials = [
    "[%%secrets.netrc/github-netrc%%]"
    "[%%secrets.netrc/gitlab-netrc%%]"
  ];
};
```

After nix-infra substitution, `[%%secrets.netrc/github-netrc%%]` becomes `github-netrc`, and the encrypted secret files are deployed to `/root/secrets/`. Additionally, before `nixos-rebuild switch`, nix-infra decrypts and combines these into `/run/keys/combined-netrc` so credentials are available during the build.

#### 5. Deploy

```sh
# Cluster mode
nix-infra cluster deploy-apps --target="worker001" --rebuild

# Fleet mode
nix-infra fleet deploy-apps --target="worker001" --rebuild
```

During deployment, nix-infra will:

1. Deploy the secrets encrypted to `/root/secrets/github-netrc` and `/root/secrets/gitlab-netrc`
2. Decrypt and combine netrc secrets into `/run/keys/combined-netrc` (bootstrap step)
3. Run `nixos-rebuild switch` (netrc credentials are already available for fetching private repos)
4. On daemon start, systemd decrypts the credentials via `LoadCredentialEncrypted`
5. The `ExecStartPre` script re-creates `/run/keys/combined-netrc` (self-healing after reboots)
6. The Nix daemon uses the combined netrc file to fetch from private repos

### Benefits
- **Multiple credentials** — Combine any number of netrc files into one
- **Self-healing** — After reboot, nix-daemon's ExecStartPre automatically re-creates the combined netrc
- **Daemon restart resilience** — Credentials are re-decrypted on every daemon start
- **NixOS-native** — Uses systemd-creds and NixOS service configuration declaratively
- **Bootstrap support** — The `secrets.netrc/` pattern ensures credentials are available before the first `nixos-rebuild switch`, solving the chicken-and-egg problem on clean installs
- **No bootstrap issues** — Module is deployed as part of base infrastructure during init


## Security Properties

- **Encryption at rest** — Secret files written by this version are `nix-infra-secret/v2` files: AES-256-GCM with the header as authenticated data (see [Encryption](#encryption)). Files written by earlier versions are base64 only until you run `nix-infra secrets migrate`
- **Encryption in transit** — Secrets are transmitted over SSH
- **Encryption on the node** — Secrets are encrypted on the target with systemd-creds, with a key of that machine. A service gets the plain value when it starts, and root on the node can always decrypt it. The combined netrc file is in plain text in `/run/keys`, readable by root only
- **File permissions** — All secret files are mode `0400` (owner read-only). When nix-infra creates the `secrets/` directory, it gets mode `0700`; the mode of a directory that exists is not changed
- **Atomic writes** — A secret file is written to a temporary file, read back and checked, then renamed into place; the value is never written to disk in plaintext
- **Not in version control** — Keep `secrets/` ignored in git (the project templates have `secrets/*` in `.gitignore`)
- **Garbage collection** — Unused secrets are removed from a node after a successful `nixos-rebuild` (see [Unused secrets](#unused-secrets))
- **SECRETS_PASS isolation** — The files key is sourced from the environment, `.env` or an interactive prompt (the environment wins over `.env`), never stored in configuration files

## Troubleshooting

**"Secret file 'name' not found"** — The secret hasn't been stored yet. Run `nix-infra secrets store --name="name" --secret-file="./value"` to create it.

**"WARNING! Secret 'name' not found in secrets directory, skipping deployment"** — The node config references a secret that doesn't exist locally. The deployment continues but the secret won't be available on the node.

**"The secrets folder has no "name", which .../nodes/worker001.nix refers to"** — `cluster init-node` stops when a secret of the node is missing. Nothing has been changed. Store the secret and run the command again.

**"ERROR! Secret 'name' could not be read: ..."** — The secret file exists but cannot be decrypted: the key in `SECRETS_PASS` is wrong (a v2 file reports the `key_id` it expects), the file was modified or damaged, or the format is not known. The deployment stops before any node is changed. Earlier versions skipped such a secret silently. Check the key, run `nix-infra secrets list` to see the format of the file, and store the value again if the file is damaged.

**"ERROR! Secret "name" exists. Use --overwrite to replace it."** — `secrets store` and `--save-as-secret` do not replace an existing secret. Use `nix-infra secrets store --overwrite` to replace it.

**"WARNING! These secret files are not encrypted (base64 only): ..."** and **"WARNING! These secret files have no protection against changes (OpenSSL): ..."** — The files have an old format, which a coming release will refuse. Run `nix-infra secrets migrate`. See [Migrating existing secrets](#migrating-existing-secrets).

**"WARNING! The configuration of <node> does not exist: ..."** — There is no `nodes/<node>.nix` in the project (or in the folder of `--test-dir`), so nix-infra does not know which secrets the node uses. It deploys none and removes none. Check the name of the node and the folder.

**"The netrc secret "name" could not be decrypted"** — The node cannot decrypt the file in `/root/secrets/`, for example because it was encrypted on another machine. Run `deploy-apps` again with the secret in the local `secrets/` folder, which encrypts it again.

**Wrong SECRETS_PASS** — A v2 file fails with a clear error (`SecretKeyMismatch` or `SecretDecryptFailed`), never with garbled output. Check which key nix-infra got: a non-empty `SECRETS_PASS` in the environment wins, else the one in `.env`, else `SECRETS_PWD` (see [The key](#the-key-secrets_pass)). It must match the key the secrets were stored with.

**"SecretKeyMismatch: The file was encrypted with the generated files key `<id>`, but the given key is not a generated files key"** — The file needs a generated files key (`nisk1_...`), but nix-infra got a password. Usually an old password is still in `SECRETS_PASS` in `.env`, while the key is meant to come from the environment or the sysops vault: the environment had no `SECRETS_PASS` (or an empty one), or a wrapper script sourced `.env` and replaced it (see [Wrapper scripts](#wrapper-scripts)). Fix: delete the old `SECRETS_PASS` line from `.env`, or set the right key.

**"SecretKeyMismatch: The file was encrypted with the files key `<a>`, but the given key is `<b>`"** — nix-infra got a generated files key, but not the one the file was encrypted with. Find the key with id `<a>` (for example in the sysops vault) and supply that one.

**"Cannot specify both --secret and --secret-file"** — The two options are mutually exclusive. Use `--secret-file` (or stdin).

**"Unexpected argument. A secret with several lines cannot be given with --secret=<value>"** — Use `--secret-file` or stdin. Earlier versions ignored such a value: they stored what was on stdin instead, or said that no secret was provided.

**"With the secret on stdin, the files key cannot be asked for"** — Set `SECRETS_PASS` in the environment or in `.env`, or use `--secret-file` and type the key.