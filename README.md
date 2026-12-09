# Arch Linux Package Repository

Personal Arch Linux package repository built on GitHub Actions.

## Usage

### aarch64 (Arch Linux ARM)

Add to `/etc/pacman.conf`:

```ini
[mdrv]
SigLevel = Optional TrustAll
Server = https://mdrv.github.io/alarm/aarch64
```

### x86_64

Several packages are also available for x86_64 (see list below).

```ini
[mdrv]
SigLevel = Optional TrustAll
Server = https://mdrv.github.io/alarm/x86_64
```

Then update and install:

```bash
sudo pacman -Syu
```

## Available Packages

### aarch64

- **bun** - Fast JavaScript runtime, bundler, test runner, and package manager (prebuilt binary from official releases)
- **f3d** - Fast and minimalist 3D viewer with ray tracing support (prebuilt aarch64 binary)
- **herdr-oc-quota** - GLM / Z.AI Coding Plan quota indicator for the Herdr tab bar (prebuilt static musl binary from GitHub releases)
- **impin** - Floating reference-image pins above your canvas: drag, zoom, pan, opacity (prebuilt binary from GitHub releases)
- **inkscape-1.5-bin** - Inkscape 1.5 preview snapshot (GTK4 UI, tabbed documents). x86_64 ships the upstream AppImage; aarch64 ships only a launcher — the ~1 GB beta app is fetched from Flathub by flatpak on first run (the wrapper offers to do it), not by pacman
- **mdrv-oc** - OpenCode session database manager (list, move, export/import, inspect sessions)
- **mdrv-bar** - Touch-friendly Wayland/Hyprland bar on Native Shell: strip, on-screen keyboard, emoji picker, control card (prebuilt binary from GitHub releases)
- **mdrvserve** - Markdown preview server for AI coding agents (live reload; static musl binary from GitHub releases)
- **mdrv-tuya** - Self-hosted BLE daemon + live web UI for Tuya smart lamps (in-lite INSM044), no cloud (binary from GitHub releases)
- **ospray** - Ray Tracing Based Rendering Engine for High-Fidelity Visualization (prebuilt aarch64 binary from official releases)
- **opencode** - AI coding agent for the terminal
- **runit** - UNIX init scheme with service supervision
- **surrealdb** - Scalable, distributed, collaborative document-graph database
- **suemo** - Personal schedule + activity record: engine daemon, CLI, and full-screen GPUI overlay (prebuilt binary from GitHub releases)
- **tofi** - Tiny rofi / dmenu replacement for wlroots-based Wayland compositors
- **turso** - In-process SQL database engine compatible with SQLite
- **upperadd** - Wayland layer-shell overlay to jump into markdown notes (prebuilt binary from GitHub releases)

### x86_64

- **bun** - Fast JavaScript runtime, bundler, test runner, and package manager
- **caddy-mdrv** - Caddy web server with extra modules
- **herdr-oc-quota** - GLM / Z.AI Coding Plan quota indicator for the Herdr tab bar (prebuilt static musl binary from GitHub releases)
- **impin** - Floating reference-image pins above your canvas: drag, zoom, pan, opacity (prebuilt binary from GitHub releases)
- **inkscape-1.5-bin** - Inkscape 1.5 preview snapshot (GTK4 UI, tabbed documents) as prebuilt AppImage; runs alongside repo inkscape
- **mdrv-bt** - Sync Windows Bluetooth pairing keys into the BlueZ store (dual-boot, no re-pairing; static musl binary from GitHub releases)
- **mdrv-oc** - OpenCode session database manager (list, move, export/import, inspect sessions)
- **mdrv-bar** - Touch-friendly Wayland/Hyprland bar on Native Shell: strip, on-screen keyboard, emoji picker, control card (prebuilt binary from GitHub releases)
- **mdrvserve** - Markdown preview server for AI coding agents (live reload; static musl binary from GitHub releases)
- **mdrv-tuya** - Self-hosted BLE daemon + live web UI for Tuya smart lamps (in-lite INSM044), no cloud (binary from GitHub releases)
- **surrealdb** - Scalable, distributed, collaborative document-graph database
- **suemo** - Personal schedule + activity record: engine daemon, CLI, and full-screen GPUI overlay (prebuilt binary from GitHub releases)
- **turso** - In-process SQL database engine compatible with SQLite
- **upperadd** - Wayland layer-shell overlay to jump into markdown notes (prebuilt binary from GitHub releases)

## Package Signing

Packages are **unsigned**. Add `SigLevel = Optional TrustAll` in `/etc/pacman.conf`.

## Building

Packages are automatically built on GitHub Actions:

- **aarch64**: native ARM runners (`ubuntu-24.04-arm`) with `archlinuxarm:base-devel`
- **x86_64**: standard runners (`ubuntu-latest`) with `archlinux:base-devel`

## License

Each package follows its own license. See individual package sources for details.
