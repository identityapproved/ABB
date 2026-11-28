# ABB - Arch Bugbounty Bootstrap Playbook

Arch Linux (btw ^_^). ABB automates bug bounty VPS provisioning end-to-end. Leverage `pacman` for core packages, the selected AUR helper for community packages, and keep the automation modular: `abb-setup.sh` must accept `prompts`, `accounts`, `package-manager`, `security`, `languages`, `utilities`, `network-access`, `tools`, `ai-tools`, `dotfiles`, `monitoring`, `verify`, and `all`.

## Related AGENTS Files

- Architecture notes: `agents/architecture.md`
- AGENTS next steps and branch tasks: `agents/next-steps.md`
- Repo-level AGENTS rules: `agents/rules.md`
- Working memory:
  - `agents/memory/branches.md`
  - `agents/memory/decisions.md`
  - `agents/memory/history.md`
  - `agents/memory/progress.md`
- Task tracking:
  - `agents/tasks/active.md`
  - `agents/tasks/backlog.md`
  - `agents/tasks/done.md`

## 1. Interactive Prompts
- Ask for the target username. The VPS image ships with `admin`; capture the new account name and record it for automation.
- Skip SSH credential prompts. Contabo already injects keys.
- Ask which editor to configure (`vim`, `neovim`, or `both`).
- Ask which Node version manager to deploy (`nvm` or `fnm`).
- Ask whether to install Incus for system containers. Default to `no`; independent of the Docker/Podman choice.
- Ask for the access mode (`plain-ssh`, `tailscale-sshd`, `tailscale-ssh`), whether to close public SSH (tailscale modes), whether to allow SSH forwarding, and the SSH port.
- Ask how ABB should seed `authorized_keys` for the managed user (`current-access`, `admin`, `paste`, or `skip`).
- Ask whether VPN support should be configured at all. Default to `no`.
- If VPN is enabled, ask which provider to use (`mullvad` or `protonvpn`).
- Ask whether monitoring should be installed at all. Default to `no`.
- If monitoring is enabled, ask whether to enable system monitoring (`auditd` / `auditctl`).
- Persist answers to `/var/lib/vps-setup/answers.env` so re-runs stay idempotent.

## 2. Account Handling
- When a new managed username is requested, provision it with:
  ```bash
  sudo useradd -m -s /bin/bash "${NEW_USER}"
  sudo passwd "${NEW_USER}"
  sudo usermod -aG wheel "${NEW_USER}"
  sudo sed -i 's/^[[:space:]]*#\s*\(%wheel ALL=(ALL:ALL) ALL\)/\1/' /etc/sudoers
  ```
- Suggest reconnecting via SSH as `${NEW_USER}`, relocating the ABB repository under their home, and then offer to remove the legacy `admin` account:
  ```bash
  sudo deluser --remove-home admin || true
  sudo userdel -r admin
  ```
- After logging in as `${NEW_USER}`, require the operator to update and reboot before continuing:
  ```bash
  sudo pacman -Syu
  sudo pacman -S linux
  sudo reboot
  ```
- Ensure the resulting account belongs to `wheel`; warn if provisioning is still happening as `root`.

## 3. Package Manager
- Before installing the helper, integrate the BlackArch repository:
  - Write `/etc/pacman.d/blackarch.conf` with:
  ```
  [blackarch]
  Server = https://www.blackarch.org/blackarch/$repo/os/$arch
  ```
  - Append `Include = /etc/pacman.d/blackarch.conf` to `/etc/pacman.conf` if it is not already present.
  - Temporarily add `SigLevel = Never` to the BlackArch stanza, run `pacman -Sy blackarch-keyring`, then remove the override and force-refresh pacman with `pacman -Syyu`.
  - Enable `multilib` in `/etc/pacman.conf` if missing. Do **not** install the `blackarch` meta-package.
- After reconnecting as the managed user, install and cache the preferred AUR helper (choices: `yay`, `paru`, `pacaur`, `pikaur`, `aura`, `aurman`) and persist the choice so future runs skip reinstallation:
  ```bash
  sudo pacman --needed --noconfirm -S base-devel
  sudo -u "${NEW_USER}" bash -lc '
    tmp=$(mktemp -d)
    helper_pkg="<aur-package-name>" # yay, paru-bin, pacaur, etc.
    git clone "https://aur.archlinux.org/${helper_pkg}.git" "$tmp/${helper_pkg}"
    cd "$tmp/${helper_pkg}" && makepkg -si --noconfirm --needed
  '
  ```
- Store the helper selection in `/var/lib/vps-setup/answers.env` so subsequent tasks rely on it instead of reinstalling.

## 4. System Updates
```bash
sudo pacman -Syu --noconfirm
```
- Reboot if the kernel updates. Re-run the script afterwards (state is cached).

## 5. Network Access
- Keep SSH access management in a dedicated `network-access` task.
- Do not edit the main `sshd_config` (Contabo manages it). ABB owns two drop-ins in `/etc/ssh/sshd_config.d/`: `40-abb-port.conf` (`Port`) and `50-abb-hardening.conf` (key-only, no root, `AllowUsers`, forwarding). The main-config block is only a fallback when drop-ins are not included.
- Access mode is a prompt saved in `answers.env` (`NETWORK_ACCESS_MODE`):
  - `plain-ssh`: public sshd.
  - `tailscale-sshd` (default): tailnet transport, OpenSSH sshd authenticates, `tailscale set --ssh=false`.
  - `tailscale-ssh`: Tailscale SSH (tailscaled authenticates). Warn about Tailworm (forwarding runs as root in tailscaled; public 25.10.2026, unfixed as of 1.104.x) and save `TAILSCALE_SSH_RISK_ACCEPTED=true` when kept.
- Further saved answers: `PUBLIC_SSH_LOCKDOWN` (tailscale modes; `false` keeps public sshd open next to the tailnet), `SSH_FORWARDING` (default `false`: TCP, unix-socket, agent and X11 forwarding off), `SSH_PORT` (default `22`).
- Never close the only working way in. Turning Tailscale SSH off arms `abb-ts-ssh-revert` (systemd-run, 10 min) and needs a confirmed OpenSSH session; from inside a Tailscale SSH session the switch is scheduled and confirmed on the next run. A port change keeps the old port open until a session on the new one is confirmed. fail2ban, firewalld and the VPN `sport` rules follow `SSH_PORT`.
- Allow ABB to seed `authorized_keys` by copying from the current access user, copying from `admin`, or appending a pasted SSH public key.
- If Tailscale is selected, install it via the official installer flow, bring up `tailscaled`, and pause for explicit operator confirmation before removing public SSH exposure.
- Restrict SSH with firewall rules rather than `sshd_config`, allowing SSH on `tailscale0` while removing public SSH from the default zone only after the operator has validated a second session.
- Optional sysctl hardening lives here, not in `security`.

## 6. Logging & Tracking
- Log all stdout/stderr to `/var/log/vps-setup.log` using `tee` while still echoing key status messages.
- Maintain `~${NEW_USER}/installed-tools.txt`, appending each tool once it is installed and detected on `PATH`.

## 7. Language Runtimes (install before tools)
- Python & pipx: `sudo pacman --needed --noconfirm -S python python-pipx python-setuptools`
- Go: `sudo pacman --needed --noconfirm -S go`
- Ruby & build deps: `sudo pacman --needed --noconfirm -S ruby base-devel`
- Rust: `sudo pacman --needed --noconfirm -S rustup` then `rustup default stable` for the managed user.
- ShellCheck: `sudo pacman --needed --noconfirm -S shellcheck` (lints ABB's own modules: `shellcheck -x abb-setup.sh modules/*.sh`).
- Run `pipx ensurepath` for the managed user; record versions for logs.

## 8. System Utilities
- Install (via pacman): `tree`, `tldr` (use the `tealdeer` package), `ripgrep`, `fd`, `zsh`, `bat`, `htop`, `iftop`, `tmux`, `neovim`, `vim`, `curl`, `wget`, `unzip`, `tar`, `firewalld`, `fail2ban`, `zoxide`. VPN packages are not part of utilities.
- Enable services as appropriate (`firewalld`, `fail2ban`). Avoid duplicates across the curated package list.
- Install the requested Node manager (`nvm` or `fnm`) for the managed user.
- With Docker and an active firewalld (`ensure_docker_firewalld`, run after Incus so its zone exists): Docker is a test bench for untrusted tools, not a service host. Tool traffic leaves through gluetun's network namespace (`network_mode: container:<gateway>`) or the tor mesh; the host does not enforce "only via gluetun", the composes do. Policies: `abb-docker-out` (docker -> default zone, ACCEPT, -1), `abb-docker-isolate` (docker -> trusted + incus, DROP, -100), `abb-docker-inbound` (every other zone -> docker, DROP, -100, ahead of Docker's own `docker-forwarding` at -1, so published ports are host-only), and the `docker` zone target ACCEPT -> default (no container access to host services). Docker leaves an existing zone and policy alone, so this survives restarts.
- When Incus is selected (`modules/incus.sh`, after the container engine): install `incus`, root subuid/subgid ranges, `incus.socket`, `incus-admin` membership, `default` pool (btrfs or dir), `incusbr0` on `10.77.0.1/24` (NAT, no IPv6), default profile devices, `incusbr0` in its own firewalld zone `incus` (services dhcp/dns, intra-zone forward off, the default zone's sshd reject rich rules mirrored so the network-access lockdown check holds; an existing bridge is moved out of `trusted`) plus policy `abb-incus-out` (incus -> default zone, ACCEPT), the `wireguard` kernel module loaded and listed in `/etc/modules-load.d/abb-wireguard.conf` (unprivileged containers cannot load it; wg runs inside the boxes), and `ip-forward-no-drop` in Docker's `daemon.json` when Docker is present. Every step is idempotent. <!-- sanitizer:allow -->

## 9. VPN
- VPN support must be opt-in and default to `no`.
- All VPN code lives in `modules/vpn.sh` (`vpn` task). It alone installs `wireguard-tools`, `openresolv` and `openvpn`, and only when `USE_VPN=true`.
- Verify the kernel is >=5.11 before configuring WireGuard-backed VPN access.
- For Mullvad, download `mullvad-wg.sh` to a temporary location, execute it once to generate profiles, and remove the script immediately afterwards.
- For ProtonVPN, prepare for manual WireGuard config import instead of forcing a desktop/client install path on a headless VPS.
- Copy pristine profiles into `/opt/wg-configs/source`, duplicate them into `/opt/wg-configs/pool`, and inject the SSH-preserving `PostUp`/`PreDown` rules only into the pooled copies (leave `/etc/wireguard/*.conf` untouched). Point `/opt/wg-configs/active/wg0.conf` at the profile currently used by Docker.
- Maintain `~/wireguard-profiles.txt` (one profile per line) so helper scripts can pick a config.

## 10. Tool Catalogue
### 10.1 pipx & ProjectDiscovery
- Use `pipx` for: waymore, xnLinkFinder, urless, xnldorker, Sublist3r, dirsearch, sqlmap, knockpy, webscreenshot.
- Install `pdtm` via Go and remind the operator to run `pdtm install ...` (or `pdtm install-all`) manually after the environment is ready; ABB does not auto-install ProjectDiscovery binaries.

### 10.2 Go Tools
- Use `go install ...@latest` for the remaining recon utilities:
  - Recon: anew, assetfinder, gau, gauplus, waybackurls, hakrawler, hakrevdns, ipcdn, puredns, socialhunter, subzy, getJS, crobat, gotator, gowitness, httprobe, gospider, ffuf, gobuster, qsreplace, meg, s3scanner.
  - XSS & parameters: Gxss, bxss, kxss, dalfox, Tok, parameters, Jeeves, galer, quickcert, fuzzuli, anti-burl, unfurl, fff, gron.
  - Misc: github-subdomains, exclude-cdn, dirdar, cero, cf-check, otx-url, mrco24-* binaries.
- Deduplicate anything already managed by `pdtm`.

### 10.3 Trufflehog
- Install trufflehog from the `tools` task via the official script (`curl -sSfL https://raw.githubusercontent.com/trufflesecurity/trufflehog/main/scripts/install.sh | sh -s -- -b /usr/local/bin`).
- If the script fails, offer to build from source or point to the operator's external container/compose repository.

### 10.4 Git/Binary Installs
- Keep cloning into `/opt/vps-tools/<name>` (root:wheel 755). Add wrappers in `/usr/local/bin` when needed.
- Tools & data: teh_s3_bucketeers, lazys3, virtual-host-discovery, lazyrecon, massdns (build via `make`), masscan (build via `make -j && make install`), SecLists (trim Jhaddix wordlist and surface under `~/wordlists`), cent wordlists (symlink to `~/wordlists/cent`), permutations/resolvers text files, JSParser (install via pipx; wrapper under `/usr/local/bin/jsparser`), DNSCewl (downloaded to `/usr/local/bin/DNSCewl`), Aquatone from release binaries, etc.

### 10.5 Docker Assets
- ABB only installs/configures the selected container engine (`docker`, `podman`, or none).
- When Docker is selected, install `docker-compose`; when Podman is selected, install `podman-compose`.
- Docker/container assets, compose files, images, and helper scripts live outside ABB in the operator's dedicated container repository.
- ABB must not sync compose files, Dockerfiles, or wrapper scripts into `/opt` or any ABB-owned path.

### 10.6 Recon Packages
- Install `amass` via pacman (`pacman --needed --noconfirm -S amass`).
- Install feroxbuster from the `tools` task without a separate prompt path.

## 11. Shells & Editors
- After installing zsh + Oh My Zsh, copy the Arch-friendly `.zshrc` and `.aliases` from `dots/zsh/`.
- Update plugin installer to match the curated plugin list (cd-ls, alias-tips, zsh-vi-mode, zsh-history-substring-search, zsh-syntax-highlighting, zsh-autosuggestions, zsh-aur-install).
- Editors:
  - `vim`: copy `dots/vim/.vimrc`.
  - `neovim`: clone LazyVim starter with `git clone https://github.com/LazyVim/starter ~/.config/nvim`, overlay ABB-managed plugin files from `dots/nvim/`, and run `nvim --headless '+Lazy! sync' +qa`.
- Copy the tmux config to `~/.config/tmux/tmux.conf` and bootstrap TPM if missing.

## 12. README
- Create an emoji-free README summarizing:
  - Arch prerequisites and the workflow for migrating away from the pre-existing `admin` account.
  - Modular tasks and how to run them (`./abb-setup.sh prompts`, etc.).
  - Installed languages, yay usage, system utilities, and recon tooling.
  - Log file location and rerun guidance.

## 13. Verification
- Provide a `verify` task that confirms:
  - `pacman -Q` versions for key packages.
  - `yay --version`.
  - `pipx list` output.
  - Location of `installed-tools.txt` and `/var/log/vps-setup.log`.
- Encourage a reboot after full provisioning.

## 14. Monitoring
- Monitoring must be a dedicated final-stage module that runs after the other installation/configuration work.
- Keep monitoring focused on system auditing via `auditd/auditctl`.
- The rules file must open with `-D`, `-b 8192`, `-f 1`. The kernel keeps rules in load order and rejects duplicates with "Rule exists", so without the flush `augenrules --load` fails on every re-run and rules can never be reordered without a reboot.
- `never` exclusions come before the `always` rules they override, because the kernel stops at the first match.
- Exclude the container healthcheck chain by `exe`. An unfiltered `root_action` plus `cred_changes` pair generates roughly 290,000 records a day against a 5s healthcheck, which destroys the audit trail in about 36 hours under the 50MB x 10 rotation this module configures. The healthcheck interval itself belongs to the container repo, so exclusion is the only lever ABB has.
- Pair every syscall rule `b64`/`b32`; multilib is enabled, so a b64-only rule never sees a 32-bit caller. `-w` watch rules need no pair, they match on path.
- End the ruleset with `--loginuid-immutable` and then `-e 2`, in that order and last. `-e 2` must be the final line of the concatenated ruleset.
- Because `-e 2` freezes the rules until reboot, the loader must detect `enabled 2` and ask for a reboot rather than reporting a load failure. Re-runs stay idempotent that way.

## 15. AI Tools
- Keep the `ai-tools` task to CLI agents installed for the managed user, not system-wide.
- Install Node via pacman and the agent CLIs via npm under the user's own prefix (`NPM_CONFIG_PREFIX="$HOME/.local"`), never with a root npm.
- Install `bubblewrap` alongside the runtime: the agent CLIs shell out to it to sandbox untrusted commands and silently run unsandboxed without it.
