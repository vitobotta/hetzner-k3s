# Installation

Get hetzner-k3s running on your system in under a minute.

---

## Prerequisites

Before installing hetzner-k3s, you'll need:

| Requirement | Description |
|-------------|-------------|
| **Hetzner Cloud account** | [Sign up here](https://hetzner.cloud/?ref=mqx6KKKwyook) if you don't have one |
| **API token** | Create one in Cloud Console → Security → API Tokens (read & write permissions) |
| **SSH key pair** | For accessing cluster nodes |
| **kubectl** | Required by `create`, `upgrade` and `run`, and for interacting with your cluster ([installation guide](https://kubernetes.io/docs/tasks/tools/#kubectl)) |
| **Helm** | Required by `create`, and for installing applications ([installation guide](https://helm.sh/docs/intro/install/)) |

---

## macOS

### Homebrew (Recommended)

```bash
brew install vitobotta/tap/hetzner_k3s
```

Homebrew also works on Linux — see the [Linux section](#linux) below.

### Binary Installation

If you prefer not to use Homebrew, install the required dependencies first:

- libevent
- bdw-gc
- libyaml
- pcre
- gmp

**Apple Silicon:**
```bash
wget https://github.com/vitobotta/hetzner-k3s/releases/download/v2.26.0/hetzner-k3s-macos-arm64
chmod +x hetzner-k3s-macos-arm64
sudo mv hetzner-k3s-macos-arm64 /usr/local/bin/hetzner-k3s
```

**Intel:**
```bash
wget https://github.com/vitobotta/hetzner-k3s/releases/download/v2.26.0/hetzner-k3s-macos-amd64
chmod +x hetzner-k3s-macos-amd64
sudo mv hetzner-k3s-macos-amd64 /usr/local/bin/hetzner-k3s
```

---

## Linux

### Homebrew (Recommended)

[Homebrew](https://brew.sh/) works on Linux as well as macOS.

```bash
brew install vitobotta/tap/hetzner_k3s
```

### amd64 (x86_64)

```bash
wget https://github.com/vitobotta/hetzner-k3s/releases/download/v2.26.0/hetzner-k3s-linux-amd64
chmod +x hetzner-k3s-linux-amd64
sudo mv hetzner-k3s-linux-amd64 /usr/local/bin/hetzner-k3s
```

### arm64 (ARM)

```bash
wget https://github.com/vitobotta/hetzner-k3s/releases/download/v2.26.0/hetzner-k3s-linux-arm64
chmod +x hetzner-k3s-linux-arm64
sudo mv hetzner-k3s-linux-arm64 /usr/local/bin/hetzner-k3s
```

### Fedora and Similar Distributions

Some distributions (like Fedora) may have OpenSSL compatibility issues. If you encounter errors, set these environment variables before running hetzner-k3s:

```bash
export OPENSSL_CONF=/dev/null
export OPENSSL_MODULES=/dev/null
```

For convenience, add a wrapper function to your `~/.bashrc` or `~/.zshrc`:

```bash
hetzner-k3s() {
    OPENSSL_CONF=/dev/null OPENSSL_MODULES=/dev/null command hetzner-k3s "$@"
}
```

---

## Windows

Use the Linux binary with [WSL (Windows Subsystem for Linux)](https://learn.microsoft.com/en-us/windows/wsl/install).

After installing WSL, follow the Linux installation instructions above.

---

## Verify Installation

Check that hetzner-k3s is installed correctly:

```bash
hetzner-k3s --version
```

You should see the version number displayed.

---

## Next Steps

Now that hetzner-k3s is installed:

1. **[Create your first cluster](Creating_a_cluster.md)** — Configuration reference and detailed options
2. **[Set up a complete stack](Setting_up_a_cluster.md)** — Tutorial with ingress, TLS, and a sample application

---

## Updating

To update to the latest version:

**Homebrew:**
```bash
brew upgrade vitobotta/tap/hetzner_k3s
```

**Binary installations:** Download and replace the binary using the same steps as the initial installation.

Check the [releases page](https://github.com/vitobotta/hetzner-k3s/releases) for the latest version and changelog.

### Update check

`create`, `delete`, `upgrade` and `run` ask GitHub for the latest hetzner-k3s release before they read the configuration. If a newer release exists, the command prints its version and link and asks `Continue anyway with <your version>? [y/N]`. Any answer other than `y` stops the command before it has changed anything, so you can update and run it again.

- Without a terminal, for example in CI, the command prints the same notice and continues.
- If GitHub does not answer within a few seconds, or rate-limits the request, the command prints one line and continues.
- GitHub allows 60 requests an hour per address without a token, shared by everything on that address that reads its API. hetzner-k3s sends `GITHUB_TOKEN` with the update check, the k3s release list and the gVisor release list if it is set, and the limit is then 5,000; `export GITHUB_TOKEN=$(gh auth token)` uses the token of the GitHub CLI. A used-up limit is reported as such, with the time it resets.
- `--skip-update-check`, or `HETZNER_K3S_SKIP_UPDATE_CHECK=true` in the environment, skips the check entirely. `--force` does not skip it.

The Homebrew formula is updated shortly after each release, so for a short time Homebrew users can see the notice before `brew upgrade` offers the new version.
