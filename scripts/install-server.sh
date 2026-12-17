#!/usr/bin/env bash
set -euo pipefail

# Maxgus MPRIS Server Installer (Linux systemd --user & macOS launchd)
# Usage:
#   ./scripts/install-server.sh                        # Install latest GitHub release
#   ./scripts/install-server.sh --version v0.1.0       # Install specific release tag
#   ./scripts/install-server.sh --local                # Build/install from local repo or tarball
#   ./scripts/install-server.sh --uninstall [--purge]  # Stop service and remove binaries

REPO="${MAXGUS_REPO:-alejandro-llanes/maxgus-mpris}"
PREFIX="${MAXGUS_PREFIX:-$HOME/.local}"
VERSION="latest"
LOCAL_MODE=0
LOCAL_DIR=""
INSTALL_SERVICE=1
UNINSTALL=0
PURGE=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/maxgus-mpris"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m✖\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Maxgus MPRIS Server Installer

Options:
  --version <tag>     Release tag to install (default: latest)
  --prefix <dir>      Install prefix (default: \$HOME/.local -> binaries in <prefix>/bin)
  --local [dir]       Install from local build/repo or extracted release directory
  --no-service        Do not install/enable systemd (Linux) or launchd (macOS) user service
  --uninstall         Stop/disable the user service and remove installed binaries
  --purge             With --uninstall, also delete configuration, keys, and trusted clients
  -h, --help          Show this help message

Environment:
  MAXGUS_REPO         GitHub repository (default: alejandro-llanes/maxgus-mpris)
  MAXGUS_PREFIX       Default install prefix (default: \$HOME/.local)
  GITHUB_TOKEN        Optional token for downloading from private repositories (or use 'gh auth login')
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            VERSION="${2:-}"
            [[ -n "$VERSION" ]] || die "--version requires a value (e.g. v0.1.0)"
            shift 2
            ;;
        --prefix)
            PREFIX="${2:-}"
            [[ -n "$PREFIX" ]] || die "--prefix requires a directory path"
            shift 2
            ;;
        --local)
            LOCAL_MODE=1
            if [[ $# -ge 2 && "${2:0:1}" != "-" ]]; then
                LOCAL_DIR="$2"
                shift 2
            else
                shift
            fi
            ;;
        --no-service)
            INSTALL_SERVICE=0
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        --purge)
            PURGE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1 (use --help for usage)"
            ;;
    esac
done

BIN_DIR="$PREFIX/bin"
OS_RAW="$(uname -s)"
ARCH_RAW="$(uname -m)"

case "$OS_RAW" in
    Linux)  OS="linux" ;;
    Darwin) OS="macos" ;;
    *)      die "Unsupported operating system: $OS_RAW" ;;
esac

case "$ARCH_RAW" in
    x86_64|amd64)   ARCH="x86_64" ;;
    aarch64|arm64)  ARCH="aarch64" ;;
    *)              die "Unsupported CPU architecture: $ARCH_RAW" ;;
esac

if [[ "$OS" == "linux" ]]; then
    TARGET="${ARCH}-unknown-linux-gnu"
else
    TARGET="${ARCH}-apple-darwin"
fi

# ============================================================================
# Uninstall Flow
# ============================================================================

uninstall_server() {
    log "Uninstalling maxgus-mpris server..."

    if [[ "$OS" == "linux" ]]; then
        local unit_path="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/maxgus-mprisd.service"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl --user disable --now maxgus-mprisd.service 2>/dev/null || true
        fi
        if [[ -f "$unit_path" ]]; then
            rm -f "$unit_path"
            command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload 2>/dev/null || true
            ok "Removed systemd user unit ($unit_path)"
        fi
    else
        local plist_path="$HOME/Library/LaunchAgents/com.maxgus.mprisd.plist"
        local uid
        uid="$(id -u)"
        launchctl bootout "gui/${uid}/com.maxgus.mprisd" 2>/dev/null || true
        if [[ -f "$plist_path" ]]; then
            rm -f "$plist_path"
            ok "Removed launchd LaunchAgent ($plist_path)"
        fi
    fi

    rm -f "$BIN_DIR/maxgus-mprisd" "$BIN_DIR/maxgus-mpris-ctl"
    ok "Removed binaries from $BIN_DIR"

    if [[ "$PURGE" -eq 1 ]]; then
        rm -rf "$CONFIG_DIR"
        ok "Purged configuration and keys at $CONFIG_DIR"
    else
        log "Preserved configuration and paired clients in $CONFIG_DIR (pass --purge to remove)"
    fi
    exit 0
}

if [[ "$UNINSTALL" -eq 1 ]]; then
    uninstall_server
fi

# ============================================================================
# Helper Functions
# ============================================================================

verify_sha256() {
    local file="$1"
    local expected="$2"
    local actual=""
    if command -v sha256sum >/dev/null 2>&1; then
        actual="$(sha256sum "$file" | awk '{print $1}')"
    elif command -v shasum >/dev/null 2>&1; then
        actual="$(shasum -a 256 "$file" | awk '{print $1}')"
    else
        warn "Neither sha256sum nor shasum found; skipping checksum verification"
        return 0
    fi
    if [[ "$actual" != "$expected" ]]; then
        die "SHA-256 mismatch for $(basename "$file"): expected $expected, got $actual"
    fi
    ok "Verified SHA-256 checksum for $(basename "$file")"
}

write_default_config() {
    mkdir -p "$CONFIG_DIR"
    local cfg="$CONFIG_DIR/config.toml"
    if [[ ! -f "$cfg" ]]; then
        cat > "$cfg" <<'EOF'
# Maxgus MPRIS Daemon configuration
bind = "0.0.0.0:9876"
enable_mdns = true
enable_spectrum = true
extra_tls_sans = []
EOF
        chmod 600 "$cfg"
        ok "Created default config at $cfg"
    else
        log "Keeping existing configuration at $cfg"
    fi
}

install_linux_service() {
    local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    local unit_path="$unit_dir/maxgus-mprisd.service"
    mkdir -p "$unit_dir"

    cat > "$unit_path" <<EOF
[Unit]
Description=Maxgus MPRIS Network Daemon (MPRIS2 + PipeWire/PulseAudio over TLS 1.3 mTLS)
Documentation=https://github.com/${REPO}
After=graphical-session.target network-online.target pipewire-pulse.service pulseaudio.service
Wants=network-online.target
PartOf=graphical-session.target

[Service]
Type=simple
Environment=RUST_LOG=info
ExecStart=${BIN_DIR}/maxgus-mprisd
Restart=on-failure
RestartSec=3
TimeoutStopSec=10
NoNewPrivileges=yes
PrivateTmp=yes

[Install]
WantedBy=graphical-session.target default.target
EOF

    ok "Installed systemd user unit at $unit_path"

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl --user daemon-reload 2>/dev/null; then
            if systemctl --user is-active --quiet maxgus-mprisd.service 2>/dev/null; then
                systemctl --user restart maxgus-mprisd.service
                ok "Restarted maxgus-mprisd.service"
            else
                systemctl --user enable --now maxgus-mprisd.service
                ok "Enabled and started maxgus-mprisd.service"
            fi
            log "Check logs with: journalctl --user -u maxgus-mprisd.service -f"
        else
            warn "Could not reach systemd user bus. Enable manually inside your desktop session:"
            warn "  systemctl --user daemon-reload && systemctl --user enable --now maxgus-mprisd.service"
        fi
    else
        warn "systemctl not found; start the daemon manually with: ${BIN_DIR}/maxgus-mprisd"
    fi
}

install_macos_service() {
    local agents_dir="$HOME/Library/LaunchAgents"
    local logs_dir="$HOME/Library/Logs"
    local runtime_dir="$HOME/Library/Caches/maxgus-mpris"
    local plist_path="$agents_dir/com.maxgus.mprisd.plist"

    mkdir -p "$agents_dir" "$logs_dir" "$runtime_dir"

    cat > "$plist_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.maxgus.mprisd</string>

    <key>ProgramArguments</key>
    <array>
        <string>${BIN_DIR}/maxgus-mprisd</string>
        <string>--mock</string>
    </array>

    <key>EnvironmentVariables</key>
    <dict>
        <key>RUST_LOG</key>
        <string>info</string>
        <key>XDG_CONFIG_HOME</key>
        <string>${HOME}/.config</string>
        <key>XDG_RUNTIME_DIR</key>
        <string>${runtime_dir}</string>
    </dict>

    <key>RunAtLoad</key>
    <true/>

    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>

    <key>ProcessType</key>
    <string>Background</string>

    <key>StandardOutPath</key>
    <string>${logs_dir}/maxgus-mprisd.log</string>

    <key>StandardErrorPath</key>
    <string>${logs_dir}/maxgus-mprisd.err.log</string>
</dict>
</plist>
EOF

    ok "Installed launchd LaunchAgent at $plist_path"

    local uid
    uid="$(id -u)"
    launchctl bootout "gui/${uid}/com.maxgus.mprisd" 2>/dev/null || true
    if launchctl bootstrap "gui/${uid}" "$plist_path" 2>/dev/null; then
        ok "Loaded com.maxgus.mprisd LaunchAgent"
        log "Logs: $logs_dir/maxgus-mprisd.log"
        log "CLI socket: export XDG_RUNTIME_DIR=\"$runtime_dir\" or pass --socket \"$runtime_dir/maxgus-mpris.sock\""
    else
        warn "launchctl bootstrap failed (headless session?); load manually with:"
        warn "  launchctl bootstrap gui/${uid} \"$plist_path\""
    fi
}

# ============================================================================
# Acquire Binaries (Local or GitHub Release)
# ============================================================================

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

SOURCE_BIN_DIR=""

if [[ "$LOCAL_MODE" -eq 1 ]]; then
    search_root="${LOCAL_DIR:-$SCRIPT_DIR}"
    if [[ -x "$search_root/bin/maxgus-mprisd" && -x "$search_root/bin/maxgus-mpris-ctl" ]]; then
        SOURCE_BIN_DIR="$search_root/bin"
    elif [[ -x "$search_root/maxgus-mprisd" && -x "$search_root/maxgus-mpris-ctl" ]]; then
        SOURCE_BIN_DIR="$search_root"
    else
        repo_root="$search_root"
        [[ -d "$repo_root/server" ]] || repo_root="$(cd "$SCRIPT_DIR/.." 2>/dev/null && pwd || pwd)"
        [[ -f "$repo_root/server/Cargo.toml" ]] || die "Could not locate server/Cargo.toml or prebuilt binaries in $search_root"

        if [[ ! -x "$repo_root/server/target/release/maxgus-mprisd" || ! -x "$repo_root/server/target/release/maxgus-mpris-ctl" ]]; then
            command -v cargo >/dev/null 2>&1 || die "cargo not found; install Rust or run without --local to download release binaries"
            log "Building release server binaries via cargo..."
            cargo build --release --manifest-path "$repo_root/server/Cargo.toml" --bins
        fi
        SOURCE_BIN_DIR="$repo_root/server/target/release"
    fi
elif [[ -x "$SCRIPT_DIR/bin/maxgus-mprisd" && -x "$SCRIPT_DIR/bin/maxgus-mpris-ctl" ]]; then
    # Running from an extracted release tarball (`./install.sh`)
    log "Detected prebuilt binaries in extracted release bundle"
    SOURCE_BIN_DIR="$SCRIPT_DIR/bin"
else
    log "Downloading maxgus-mpris server (${VERSION}) for ${TARGET} from ${REPO}..."
    ARCHIVE_GLOB="maxgus-mpris-server-*-${TARGET}.tar.gz"

    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        gh_args=(release download --repo "$REPO" --dir "$TMP_DIR" --pattern "$ARCHIVE_GLOB" --pattern "SHA256SUMS.txt")
        if [[ "$VERSION" != "latest" ]]; then
            gh_args=(release download "$VERSION" --repo "$REPO" --dir "$TMP_DIR" --pattern "$ARCHIVE_GLOB" --pattern "SHA256SUMS.txt")
        fi
        gh "${gh_args[@]}"
    else
        command -v curl >/dev/null 2>&1 || die "curl or gh CLI is required to download release artifacts"
        auth_header=()
        if [[ -n "${GITHUB_TOKEN:-}" ]]; then
            auth_header=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
        fi

        if [[ "$VERSION" == "latest" ]]; then
            api_url="https://api.github.com/repos/${REPO}/releases/latest"
            VERSION="$(curl -fsSL ${auth_header[@]+"${auth_header[@]}"} "$api_url" | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
            [[ -n "$VERSION" ]] || die "Failed to resolve latest release tag for ${REPO} (for private repos, set GITHUB_TOKEN or login with 'gh auth login')"
        fi

        archive_name="maxgus-mpris-server-${VERSION}-${TARGET}.tar.gz"
        base_url="https://github.com/${REPO}/releases/download/${VERSION}"
        curl -fsSL ${auth_header[@]+"${auth_header[@]}"} -o "$TMP_DIR/$archive_name" "$base_url/$archive_name"
        curl -fsSL ${auth_header[@]+"${auth_header[@]}"} -o "$TMP_DIR/SHA256SUMS.txt" "$base_url/SHA256SUMS.txt" || true
    fi

    archive_path="$(find "$TMP_DIR" -maxdepth 1 -name "$ARCHIVE_GLOB" | head -n 1)"
    [[ -n "$archive_path" ]] || die "No release archive matching ${ARCHIVE_GLOB} was downloaded"

    if [[ -f "$TMP_DIR/SHA256SUMS.txt" ]]; then
        archive_base="$(basename "$archive_path")"
        expected_hash="$(awk -v f="$archive_base" '$2 == f || $2 == ("*" f) {print $1; exit}' "$TMP_DIR/SHA256SUMS.txt")"
        if [[ -n "$expected_hash" ]]; then
            verify_sha256 "$archive_path" "$expected_hash"
        fi
    fi

    tar -xzf "$archive_path" -C "$TMP_DIR"
    extracted_dir="$(find "$TMP_DIR" -maxdepth 2 -type d -name "bin" | head -n 1)"
    [[ -n "$extracted_dir" ]] || die "Archive did not contain a bin/ directory"
    SOURCE_BIN_DIR="$extracted_dir"
fi

# ============================================================================
# Install Binaries, Config, and Service
# ============================================================================

mkdir -p "$BIN_DIR"
install -m 0755 "$SOURCE_BIN_DIR/maxgus-mprisd" "$BIN_DIR/maxgus-mprisd"
install -m 0755 "$SOURCE_BIN_DIR/maxgus-mpris-ctl" "$BIN_DIR/maxgus-mpris-ctl"
ok "Installed maxgus-mprisd and maxgus-mpris-ctl to $BIN_DIR"

write_default_config

if [[ "$INSTALL_SERVICE" -eq 1 ]]; then
    if [[ "$OS" == "linux" ]]; then
        install_linux_service
    else
        install_macos_service
    fi
else
    log "Skipping service installation (--no-service)"
fi

if [[ ":$PATH:" != *":$BIN_DIR:"* ]]; then
    warn "$BIN_DIR is not in your PATH. Add this to your shell profile:"
    warn "  export PATH=\"$BIN_DIR:\$PATH\""
fi

ok "Maxgus MPRIS server installation complete!"
log "Verify status: maxgus-mpris-ctl status"
