#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Execute como root: sudo ./install.sh [ação]"
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

read_manifest() {
  grep -Ev '^[[:space:]]*(#|$)' "$1"
}

install_manifest() {
  local file="$1"
  local -a packages=()

  [[ -f "$file" ]] || {
    echo "Arquivo não encontrado: $file" >&2
    exit 1
  }

  mapfile -t packages < <(read_manifest "$file")
  ((${#packages[@]})) || return 0
  dnf -y install "${packages[@]}"
}

install_gnome() {
  echo "Atualizando metadados do DNF..."
  dnf -y makecache --refresh

  echo "Instalando GNOME mínimo..."
  install_manifest "$REPO_DIR/packages/gnome-minimal.txt"

  echo "Ativando NetworkManager e GDM..."
  systemctl enable NetworkManager.service
  systemctl enable gdm.service
  systemctl set-default graphical.target
}

setup_repositories() {
  echo "Configurando repositórios de terceiros..."
  if [[ "${1:-with-nvidia}" != "without-nvidia" ]]; then
    bash "$REPO_DIR/repositories/third-party/nvidia.sh"
  fi
  bash "$REPO_DIR/repositories/third-party/google-chrome.sh"
  bash "$REPO_DIR/repositories/third-party/vscode.sh"
  bash "$REPO_DIR/repositories/third-party/chatgpt.sh"
  dnf -y makecache --refresh
}

install_third_party_rpm() {
  setup_repositories "$@"
  echo "Instalando aplicativos RPM de terceiros..."
  install_manifest "$REPO_DIR/packages/rpm/third-party-apps.txt"
}

setup_flathub() {
  command -v flatpak >/dev/null 2>&1 || dnf install -y flatpak
  flatpak remote-add --system --if-not-exists flathub \
    https://flathub.org/repo/flathub.flatpakrepo
}

install_flatpak_manifest() {
  local file="$1"
  local app

  [[ -f "$file" ]] || {
    echo "Arquivo não encontrado: $file" >&2
    exit 1
  }

  while IFS= read -r app; do
    [[ -n "$app" ]] || continue
    echo "Instalando Flatpak: $app"
    flatpak install --system -y --noninteractive flathub "$app"
  done < <(read_manifest "$file")
}

install_flatpaks() {
  setup_flathub
  install_flatpak_manifest "$REPO_DIR/packages/flatpak/gnome-apps.txt"
  install_flatpak_manifest "$REPO_DIR/packages/flatpak/third-party-apps.txt"
}

configure_minipc_gaming() {
  local package user home release
  release="$(rpm -E %fedora)"

  echo "Configurando RPM Fusion..."
  for package in free nonfree; do
    if ! rpm -q "rpmfusion-${package}-release" >/dev/null 2>&1; then
      dnf -y install "https://mirrors.rpmfusion.org/${package}/fedora/rpmfusion-${package}-release-${release}.noarch.rpm" || echo "Aviso: RPM Fusion ${package} indisponível." >&2
    fi
  done

  echo "Instalando ferramentas gráficas e de jogos..."
  dnf -y install mesa-dri-drivers mesa-vulkan-drivers
  for package in vulkan-tools glx-utils intel-gpu-tools intel-media-driver libva-utils libavcodec-freeworld gamemode mangohud gamescope thermald gnome-shell-extension-no-overview; do
    dnf -y install "$package" || echo "Aviso: pacote opcional indisponível: $package" >&2
  done
  systemctl enable --now fstrim.timer || true
  if rpm -q thermald >/dev/null 2>&1; then
    systemctl enable --now thermald.service || true
  fi

  user="${SUDO_USER:-}"
  if [[ -z "$user" || "$user" == root ]]; then
    echo "Execute via sudo a partir do usuário desktop para configurar o Big Picture." >&2
    return 0
  fi
  home="$(getent passwd "$user" | cut -d: -f6)"
  runuser -u "$user" -- mkdir -p "$home/.config/autostart" "$home/.local/bin"
  runuser -u "$user" -- tee "$home/.local/bin/minipc-steam" >/dev/null <<'LAUNCHER'
#!/usr/bin/env bash
set -u
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/minipc"
mkdir -p "$state_dir"
exec 9>"$state_dir/steam.lock"
flock -n 9 || exit 0
exec >>"$state_dir/steam.log" 2>&1
echo "=== $(date -Is) ==="

# Wait for the GNOME compositor and its display socket.
for ((i=0; i<30; i++)); do
  if [[ -n "${WAYLAND_DISPLAY:-}" && -S "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$WAYLAND_DISPLAY" ]] ||
     [[ -n "${DISPLAY:-}" && "${XDG_SESSION_TYPE:-}" != wayland ]]; then
    break
  fi
  sleep 1
done
sleep 3

steam_running() {
  flatpak ps --columns=application | grep -Fxq com.valvesoftware.Steam
}
if steam_running; then
  echo "Steam already running; skipping duplicate launch."
  exit 0
fi

if command -v gamescope >/dev/null 2>&1; then
  echo "Starting Gamescope with default resolution and scaling settings."
  gamescope -f -- flatpak run com.valvesoftware.Steam -gamepadui
  status=$?
  echo "Gamescope exited with status $status."
  (( status == 0 )) && exit 0
  if steam_running; then
    echo "Steam still running; skipping duplicate fallback."
    exit 0
  fi
fi
echo "Starting native Big Picture fallback."
exec flatpak run com.valvesoftware.Steam -gamepadui
LAUNCHER
  runuser -u "$user" -- chmod +x "$home/.local/bin/minipc-steam"
  # Disable Steam’s own autostart entry to avoid racing our launcher.
  runuser -u "$user" -- tee "$home/.config/autostart/steam.desktop" >/dev/null <<'STEAM_DISABLED'
[Desktop Entry]
Type=Application
Name=Steam
Hidden=true
STEAM_DISABLED
  runuser -u "$user" -- tee "$home/.config/autostart/minipc-steam.desktop" >/dev/null <<EOF
[Desktop Entry]
Type=Application
Name=Steam Big Picture
Exec="$home/.local/bin/minipc-steam"
Terminal=false
OnlyShowIn=GNOME;
X-GNOME-Autostart-enabled=true
EOF

  # Apply settings in the desktop user's context, never as root.
  local -a session=(runuser -u "$user" -- env "HOME=$home")
  local uid
  uid="$(id -u "$user")"
  if [[ -S "/run/user/$uid/bus" ]]; then
    session+=("XDG_RUNTIME_DIR=/run/user/$uid" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus")
  else
    session+=(dbus-run-session --)
  fi
  "${session[@]}" gsettings set org.gnome.desktop.interface enable-animations false || true
  "${session[@]}" gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type 'nothing' || true
  if rpm -q gnome-shell-extension-no-overview >/dev/null 2>&1; then
    "${session[@]}" gnome-extensions enable no-overview@fthx || echo "Ative a extensão No overview após entrar novamente no GNOME." >&2
  fi
  echo "Big Picture com Gamescope configurado para o próximo login."
}

install_horizon() (
  set -euo pipefail
  local user home
  user="${SUDO_USER:-}"
  [[ -n "$user" && "$user" != root ]] || { echo "Horizon: execute via sudo a partir do usuário desktop." >&2; exit 1; }
  [[ "$(uname -m)" == x86_64 ]] || { echo "Horizon: arquitetura não suportada." >&2; exit 1; }
  home="$(getent passwd "$user" | cut -d: -f6)"
  [[ -n "$home" ]] || exit 1
  dnf -y install curl jq tar gzip coreutils
  runuser -u "$user" -- env HOME="$home" bash -s <<'HORIZON'
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
asset=horizon-launcher-linux-x86_64.tar.gz
curl -fsSL --retry 3 'https://api.github.com/repos/horizon-rust/horizon/releases?per_page=100' > "$tmp/releases.json"
jq -er --arg asset "$asset" '[.[] | select(.draft == false and .prerelease == false and (.tag_name | startswith("launcher@"))) | .assets[] | select(.name == $asset)] | first | [.browser_download_url, .digest] | @tsv' "$tmp/releases.json" > "$tmp/asset"
IFS=
  install_gnome
  install_third_party_rpm without-nvidia
  dnf -y install podman
  setup_flathub
  install_flatpak_manifest "$REPO_DIR/packages/flatpak/minipc.txt"
  configure_minipc_gaming
  install_horizon
  configure_boot
}

install_nvidia() {
  bash "$REPO_DIR/scripts/install-nvidia.sh"
}

configure_boot() {
  bash "$REPO_DIR/scripts/configure-boot.sh"
}

install_icons() {
  bash "$REPO_DIR/scripts/personalize-gnome.sh" icons
}

configure_gnome() {
  bash "$REPO_DIR/scripts/personalize-gnome.sh" settings
}

personalize_gnome() {
  bash "$REPO_DIR/scripts/personalize-gnome.sh" all
}

show_help() {
  cat <<'EOF'
Uso:
  sudo ./install.sh [ação]

Ações:
  gnome        Instala somente o GNOME mínimo
  repos        Configura NVIDIA (Workstation), Chrome, VS Code e ChatGPT
  apps         Instala Chrome, VS Code e ChatGPT via RPM
  flatpaks     Instala Calculadora/Agenda GNOME e aplicativos conhecidos via Flathub
  minipc       Instala GNOME mínimo, aplicativos, otimizações Intel, Gamescope, Big Picture e boot imediato
  horizon      Instala ou atualiza o Horizon para o usuário desktop
  icons        Instala e ativa o tema de ícones LinuxMidnight
  settings     Aplica as preferências pessoais do GNOME
  personalize  Instala LinuxMidnight e aplica as preferências do GNOME
  nvidia       Instala o driver NVIDIA e prepara o MOK/Secure Boot
  boot         Oculta o GRUB, define timeout 0 e configura quiet/rhgb conforme o Plymouth
  all          Instala GNOME mínimo + aplicativos + personalização (não instala NVIDIA nem altera o boot)
  help         Exibe esta ajuda

Sem argumentos, instala somente o GNOME mínimo.
EOF
}

action="${1:-gnome}"

case "$action" in
  gnome) install_gnome ;;
  repos) setup_repositories ;;
  apps) install_third_party_rpm ;;
  flatpaks) install_flatpaks ;;
  minipc) install_minipc ;;
  horizon) install_horizon ;;
  icons) install_icons ;;
  settings) configure_gnome ;;
  personalize) personalize_gnome ;;
  nvidia) install_nvidia ;;
  boot) configure_boot ;;
  all)
    install_gnome
    install_third_party_rpm
    install_flatpaks
    personalize_gnome
    ;;
  help|-h|--help) show_help ;;
  *)
    echo "Ação desconhecida: $action" >&2
    show_help >&2
    exit 2
    ;;
esac
\t' read -r url digest < "$tmp/asset"
[[ "$url" == https://github.com/horizon-rust/horizon/releases/download/* && "$digest" =~ ^sha256:[a-f0-9]{64}$ ]]
curl -fsSL --retry 3 "$url" -o "$tmp/$asset"
printf '%s  %s\n' "${digest#sha256:}" "$tmp/$asset" | sha256sum --check
mkdir "$tmp/extracted"
tar -xzf "$tmp/$asset" -C "$tmp/extracted" --no-same-owner
binary="$(find "$tmp/extracted" -type f -name horizon-launcher -print -quit)"
[[ -n "$binary" && -x "$binary" ]]
mkdir -p "$HOME/.local/bin" "${XDG_DATA_HOME:-$HOME/.local/share}/applications"
install -m 755 "$binary" "$HOME/.local/bin/horizon-launcher.new"
mv -f "$HOME/.local/bin/horizon-launcher.new" "$HOME/.local/bin/horizon-launcher"
cat > "${XDG_DATA_HOME:-$HOME/.local/share}/applications/horizon-launcher.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Horizon
Exec="$HOME/.local/bin/horizon-launcher"
Terminal=false
Categories=Game;
EOF
HORIZON
)

install_minipc() {
  install_gnome
  install_third_party_rpm without-nvidia
  dnf -y install podman
  setup_flathub
  install_flatpak_manifest "$REPO_DIR/packages/flatpak/minipc.txt"
  configure_minipc_gaming
  configure_boot
}

install_nvidia() {
  bash "$REPO_DIR/scripts/install-nvidia.sh"
}

configure_boot() {
  bash "$REPO_DIR/scripts/configure-boot.sh"
}

install_icons() {
  bash "$REPO_DIR/scripts/personalize-gnome.sh" icons
}

configure_gnome() {
  bash "$REPO_DIR/scripts/personalize-gnome.sh" settings
}

personalize_gnome() {
  bash "$REPO_DIR/scripts/personalize-gnome.sh" all
}

show_help() {
  cat <<'EOF'
Uso:
  sudo ./install.sh [ação]

Ações:
  gnome        Instala somente o GNOME mínimo
  repos        Configura NVIDIA (Workstation), Chrome, VS Code e ChatGPT
  apps         Instala Chrome, VS Code e ChatGPT via RPM
  flatpaks     Instala Calculadora/Agenda GNOME e aplicativos conhecidos via Flathub
  minipc       Instala GNOME mínimo, aplicativos, otimizações Intel, Gamescope, Big Picture e boot imediato
  icons        Instala e ativa o tema de ícones LinuxMidnight
  settings     Aplica as preferências pessoais do GNOME
  personalize  Instala LinuxMidnight e aplica as preferências do GNOME
  nvidia       Instala o driver NVIDIA e prepara o MOK/Secure Boot
  boot         Oculta o GRUB, define timeout 0 e configura quiet/rhgb conforme o Plymouth
  all          Instala GNOME mínimo + aplicativos + personalização (não instala NVIDIA nem altera o boot)
  help         Exibe esta ajuda

Sem argumentos, instala somente o GNOME mínimo.
EOF
}

action="${1:-gnome}"

case "$action" in
  gnome) install_gnome ;;
  repos) setup_repositories ;;
  apps) install_third_party_rpm ;;
  flatpaks) install_flatpaks ;;
  minipc) install_minipc ;;
  icons) install_icons ;;
  settings) configure_gnome ;;
  personalize) personalize_gnome ;;
  nvidia) install_nvidia ;;
  boot) configure_boot ;;
  all)
    install_gnome
    install_third_party_rpm
    install_flatpaks
    personalize_gnome
    ;;
  help|-h|--help) show_help ;;
  *)
    echo "Ação desconhecida: $action" >&2
    show_help >&2
    exit 2
    ;;
esac
