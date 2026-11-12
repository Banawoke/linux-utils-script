#!/usr/bin/env bash
#
# Script de persistance pour corriger les icônes et le groupement des PWA Chromium / Chrome sur Wayland (GNOME / Mutter)
#
# Problèmes résolus :
# 1. Regroupement Wayland : Sur Wayland, Chromium attribue aux fenêtres PWA un app_id au format 'chrome-<app_id>-<profile>'.
#    Cependant, les fichiers .desktop générés par Chromium/Flatpak continuent d'écrire 'StartupWMClass=crx_<app_id>'.
#    GNOME Shell ne trouvant pas de correspondance, il regroupe la fenêtre PWA sous l'icône générique du navigateur.
# 2. Icônes vides ou manquantes : Chromium Flatpak écrit souvent dans le fichier .desktop un chemin absolu vers son sandbox
#    interne (~/.var/app/org.chromium.Chromium/data/icons/...) au lieu du nom standard de l'icône du thème hicolor,
#    ou alors les icônes ne sont pas résolues par GNOME Shell sur l'hôte.
# 3. Raccourcis masqués : Chromium/flextop peut ajouter 'NoDisplay=true', cachant la PWA du lanceur.
#
# Fonctionnalités de ce script :
# 1. 100% Espace Utilisateur (aucun droit root / sudo nécessaire).
# 2. Correction automatique du StartupWMClass selon l'app_id et le profil réel.
# 3. Correction automatique de la clé Icon= vers le nom standard d'icône hicolor (résolution des chemins sandbox Flatpak).
# 4. Suppression de NoDisplay=true pour éviter la disparition des raccourcis PWA du menu.
# 5. Création préventive des liens symboliques de compatibilité ~/.var/app/*/data/icons -> ~/.local/share/icons.
# 6. Autonome et persistant : installe un watcher systemd --user (Path/Service)
#    qui s'exécute automatiquement dès qu'un raccourci PWA est créé ou modifié.
# 7. Suppression des anciens hacks d'accélération matérielle obsolètes.
# 8. Création automatique d'un raccourci dédié Chromium sur GPU NVIDIA sous Wayland si dGPU détecté.

set -euo pipefail

# Configuration des répertoires utilisateur (XDG)
APP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
ICON_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor"
BIN_DIR="${HOME}/.local/bin"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
NVIDIA_DESKTOP_FILE="${APP_DIR}/org.chromium.Chromium-nvidia.desktop"

INSTALLED_SCRIPT_NAME="hotfix_chromium_pwa.sh"
INSTALLED_SCRIPT_PATH="${BIN_DIR}/${INSTALLED_SCRIPT_NAME}"

SERVICE_NAME="chromium-pwa-fix.service"
PATH_UNIT_NAME="chromium-pwa-fix.path"
SERVICE_FILE="${SYSTEMD_USER_DIR}/${SERVICE_NAME}"
PATH_UNIT_FILE="${SYSTEMD_USER_DIR}/${PATH_UNIT_NAME}"

# Avertissement si exécuté avec sudo / root
check_not_root() {
    if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
        echo "Attention : Ce script doit être exécuté avec votre utilisateur normal (sans sudo)." >&2
        echo "Les raccourcis et services concernés se trouvent dans votre espace personnel (\$HOME)." >&2
        exit 1
    fi
}

# Assure la présence des liens symboliques dans les sandboxes Flatpak des navigateurs
ensure_flatpak_symlinks() {
    local verbose="${1:-false}"
    local browsers=(
        "org.chromium.Chromium"
        "com.google.Chrome"
        "com.brave.Browser"
        "com.microsoft.Edge"
    )

    for b in "${browsers[@]}"; do
        local data_dir="${HOME}/.var/app/${b}/data"
        if [[ -d "$data_dir" ]]; then
            # Symlink pour les icônes (si absent ou lien mort)
            if [[ ! -e "${data_dir}/icons" ]]; then
                mkdir -p "$ICON_DIR"
                ln -sfn "${XDG_DATA_HOME:-$HOME/.local/share}/icons" "${data_dir}/icons"
                [[ "$verbose" == "true" ]] && echo "[FIX] Symlink icônes Flatpak créé : ${data_dir}/icons -> ${XDG_DATA_HOME:-$HOME/.local/share}/icons"
            fi
            # Symlink pour les applications (si absent ou lien mort)
            if [[ ! -e "${data_dir}/applications" ]]; then
                mkdir -p "$APP_DIR"
                ln -sfn "$APP_DIR" "${data_dir}/applications"
                [[ "$verbose" == "true" ]] && echo "[FIX] Symlink applications Flatpak créé : ${data_dir}/applications -> $APP_DIR"
            fi
        fi
    done
}

# Vérifie la présence d'un GPU NVIDIA
has_nvidia_gpu() {
    grep -q "0x10de" /sys/bus/pci/devices/*/vendor 2>/dev/null \
        || command -v nvidia-smi &>/dev/null \
        || [[ -d /proc/driver/nvidia ]]
}

# Crée ou met à jour le raccourci dédié Chromium pour GPU NVIDIA (Vulkan + WebGPU)
setup_nvidia_shortcut() {
    local verbose="${1:-false}"

    if ! has_nvidia_gpu; then
        [[ "$verbose" == "true" ]] && echo "Aucun GPU NVIDIA détecté : pas de raccourci dédié."
        return 0
    fi

    local exec_cmd=""
    local exec_new_win=""
    local exec_incognito=""
    local vk_flags="--ozone-platform=x11 --enable-features=Vulkan --use-vulkan --enable-unsafe-webgpu --ignore-gpu-blocklist"

    if flatpak info org.chromium.Chromium &>/dev/null || [[ -d "/var/lib/flatpak/app/org.chromium.Chromium" ]] || [[ -d "${HOME}/.local/share/flatpak/app/org.chromium.Chromium" ]]; then
        exec_cmd="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only /usr/bin/flatpak run --branch=stable --arch=x86_64 --command=/app/bin/chromium --file-forwarding org.chromium.Chromium ${vk_flags} @@u %U @@"
        exec_new_win="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only /usr/bin/flatpak run --branch=stable --arch=x86_64 --command=/app/bin/chromium org.chromium.Chromium ${vk_flags}"
        exec_incognito="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only /usr/bin/flatpak run --branch=stable --arch=x86_64 --command=/app/bin/chromium org.chromium.Chromium ${vk_flags} --incognito"
    elif command -v chromium &>/dev/null; then
        exec_cmd="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only $(command -v chromium) ${vk_flags} %U"
        exec_new_win="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only $(command -v chromium) ${vk_flags}"
        exec_incognito="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only $(command -v chromium) ${vk_flags} --incognito"
    elif command -v chromium-browser &>/dev/null; then
        exec_cmd="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only $(command -v chromium-browser) ${vk_flags} %U"
        exec_new_win="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only $(command -v chromium-browser) ${vk_flags}"
        exec_incognito="/usr/bin/env __NV_PRIME_RENDER_OFFLOAD=1 __GLX_VENDOR_LIBRARY_NAME=nvidia __VK_LAYER_NV_optimus=NVIDIA_only $(command -v chromium-browser) ${vk_flags} --incognito"
    else
        [[ "$verbose" == "true" ]] && echo "Chromium non trouvé : raccourci NVIDIA ignoré."
        return 0
    fi

    mkdir -p "$APP_DIR"

    local expected_content
    expected_content="[Desktop Entry]
Version=1.0
Name=Chromium (GPU NVIDIA)
GenericName=Web Browser
GenericName[fr]=Navigateur Web
Comment=Access the Internet using discrete NVIDIA GPU with Vulkan and WebGPU
Comment[fr]=Accéder à Internet avec le GPU dédié NVIDIA (Vulkan et WebGPU)
Exec=${exec_cmd}
StartupWMClass=chromium-browser
StartupNotify=true
Terminal=false
Icon=org.chromium.Chromium
Type=Application
Categories=Network;WebBrowser;
MimeType=application/pdf;application/rdf+xml;application/rss+xml;application/xhtml+xml;application/xhtml_xml;application/xml;image/gif;image/jpeg;image/png;image/webp;text/html;text/xml;x-scheme-handler/http;x-scheme-handler/https;
Actions=new-window;new-private-window;
PrefersNonDefaultGPU=true

[Desktop Action new-window]
Name=New Window
Name[fr]=Nouvelle fenêtre
Exec=${exec_new_win}

[Desktop Action new-private-window]
Name=New Incognito Window
Name[fr]=Nouvelle fenêtre de navigation privée
Exec=${exec_incognito}"

    # Évite de réécrire le fichier s'il est identique pour ne pas déclencher le watcher systemd
    if [[ -f "$NVIDIA_DESKTOP_FILE" ]] && [[ "$(<"$NVIDIA_DESKTOP_FILE")" == "$expected_content" ]]; then
        [[ "$verbose" == "true" ]] && echo "Raccourci Chromium NVIDIA déjà à jour : $NVIDIA_DESKTOP_FILE"
        return 0
    fi

    printf '%s\n' "$expected_content" > "$NVIDIA_DESKTOP_FILE"
    echo "[FIX] Raccourci Chromium NVIDIA configuré : $NVIDIA_DESKTOP_FILE"
    update-desktop-database "$APP_DIR" 2>/dev/null || true
}

# Fonction principale de correction des fichiers .desktop
fix_pwa_desktop_files() {
    local verbose="${1:-false}"
    local modified_count=0
    local total_count=0

    # Assurer les liens symboliques Flatpak sandbox vers les dossiers hôte
    ensure_flatpak_symlinks "$verbose"

    if [[ ! -d "$APP_DIR" ]]; then
        [[ "$verbose" == "true" ]] && echo "Répertoire d'applications introuvable : $APP_DIR"
        return 0
    fi

    shopt -s nullglob
    local desktop_files=("$APP_DIR"/*.desktop)
    shopt -u nullglob

    for file in "${desktop_files[@]}"; do
        [[ -f "$file" ]] || continue

        # Détecter si le fichier est un lanceur PWA Chromium / Chrome / Flatpak
        if ! grep -q -E "(--app-id=|StartupWMClass=crx_|flextop\.chrome-|flextop\.[a-zA-Z0-9.]+)" "$file"; then
            continue
        fi

        ((total_count++)) || true

        # 1. Extraire l'ID de l'application
        local app_id=""
        if grep -q -E -- "--app-id=[a-zA-Z0-9]+" "$file"; then
            app_id=$(grep -o -E -- "--app-id=[a-zA-Z0-9]+" "$file" | head -n1 | cut -d'=' -f2)
        elif grep -q -E "^StartupWMClass=crx_[a-zA-Z0-9]+" "$file"; then
            app_id=$(grep -o -E "^StartupWMClass=crx_[a-zA-Z0-9]+" "$file" | head -n1 | sed 's/^StartupWMClass=crx_//')
        elif [[ "$file" =~ flextop\.[a-zA-Z0-9.]+-([a-zA-Z0-9]+)- ]]; then
            app_id="${BASH_REMATCH[1]}"
        fi

        [[ -z "$app_id" ]] && continue

        # 2. Extraire le profil utilisateur (ex: Default, Profile_1)
        local profile="Default"
        if grep -q -E -- "--profile-directory=" "$file"; then
            profile=$(grep -o -E -- "--profile-directory=['\"]?[^'\" ]+['\"]?" "$file" | head -n1 | sed -E "s/--profile-directory=['\"]?//; s/['\"]?$//")
            profile="${profile// /_}" # Normalisation des espaces en underscore pour Wayland
        elif grep -q -E "^Icon=[^[:space:]]+-[a-zA-Z0-9_]+(\.png)?" "$file"; then
            profile=$(grep -o -E "^Icon=[^[:space:]]+" "$file" | head -n1 | sed -E 's/\.png$//' | awk -F'-' '{print $NF}')
        elif [[ "$file" =~ flextop\.[a-zA-Z0-9.]+-[a-zA-Z0-9]+-(.+)\.desktop$ ]]; then
            profile="${BASH_REMATCH[1]}"
        fi

        # 3. Déterminer le préfixe (chrome, msedge, brave)
        local prefix="chrome"
        if grep -q -i "msedge" "$file"; then
            prefix="msedge"
        elif grep -q -i "brave" "$file"; then
            prefix="brave"
        fi

        local expected_wmclass="${prefix}-${app_id}-${profile}"
        local current_wmclass=""
        if grep -q "^StartupWMClass=" "$file"; then
            current_wmclass=$(grep "^StartupWMClass=" "$file" | head -n1 | cut -d'=' -f2)
        fi

        local current_icon=""
        if grep -q "^Icon=" "$file"; then
            current_icon=$(grep "^Icon=" "$file" | head -n1 | cut -d'=' -f2-)
        fi

        local app_name
        app_name=$(grep "^Name=" "$file" | head -n1 | cut -d'=' -f2 || basename "$file")
        local file_modified=false

        # 4. Correction du StartupWMClass si nécessaire
        if [[ "$current_wmclass" != "$expected_wmclass" ]]; then
            if grep -q "^StartupWMClass=" "$file"; then
                sed -i "s|^StartupWMClass=.*|StartupWMClass=${expected_wmclass}|" "$file"
            else
                sed -i "/^\[Desktop Entry\]/a StartupWMClass=${expected_wmclass}" "$file"
            fi
            echo "[FIX] $app_name : StartupWMClass mis à jour ('${current_wmclass}' -> '${expected_wmclass}')"
            file_modified=true
        fi

        # 5. Correction de la clé Icon si nécessaire
        local target_icon="${expected_wmclass}"
        local need_icon_fix=false

        if [[ "$current_icon" != "$target_icon" ]]; then
            if [[ -z "$current_icon" || "$current_icon" =~ ^crx_ || "$current_icon" =~ \.var/app/ ]]; then
                need_icon_fix=true
            elif [[ "$current_icon" =~ ^/ && ! -f "$current_icon" ]]; then
                need_icon_fix=true
            elif [[ "$current_icon" =~ \.png$ && "$current_icon" =~ ${expected_wmclass} ]]; then
                need_icon_fix=true
            fi
        fi

        if [[ "$need_icon_fix" == "true" ]]; then
            if grep -q "^Icon=" "$file"; then
                sed -i "0,/^Icon=/s|^Icon=.*|Icon=${target_icon}|" "$file"
            else
                sed -i "/^\[Desktop Entry\]/a Icon=${target_icon}" "$file"
            fi
            echo "[FIX] $app_name : Icon mise à jour ('${current_icon}' -> '${target_icon}')"
            file_modified=true
        fi

        # 6. Suppression de NoDisplay=true pour réafficher la PWA dans le lanceur
        if grep -q -E "^NoDisplay=true[[:space:]]*$" "$file"; then
            sed -i -E "/^NoDisplay=true[[:space:]]*$/d" "$file"
            echo "[FIX] $app_name : NoDisplay=true supprimé"
            file_modified=true
        fi

        if [[ "$file_modified" == "true" ]]; then
            ((modified_count++)) || true
        fi
    done

    # 7. Mettre à jour les bases de données et le cache d'icônes si des modifications ont eu lieu
    if [[ $modified_count -gt 0 ]]; then
        echo "Succès : $modified_count raccourci(s) PWA corrigé(s) (sur $total_count analysé(s))."
        update-desktop-database "$APP_DIR" 2>/dev/null || true
        if [[ -d "$ICON_DIR" ]]; then
            gtk-update-icon-cache -q -f -t "$ICON_DIR" 2>/dev/null || true
        fi
    elif [[ "$verbose" == "true" ]]; then
        echo "Tous les raccourcis PWA ($total_count analysé(s)) ont déjà un StartupWMClass, une icône et une visibilité valides."
    fi
}

# Création et activation des unités systemd --user (watcher + service)
install_systemd_user() {
    echo "=== Installation de la persistance utilisateur (systemd --user) ==="

    mkdir -p "$BIN_DIR" "$SYSTEMD_USER_DIR"

    # Copier le script actuel vers ~/.local/bin/
    local current_script
    current_script="$(readlink -f "$0")"
    if [[ "$current_script" != "$INSTALLED_SCRIPT_PATH" ]]; then
        cp -f "$current_script" "$INSTALLED_SCRIPT_PATH"
        chmod +x "$INSTALLED_SCRIPT_PATH"
        echo "Script copié vers : $INSTALLED_SCRIPT_PATH"
    fi

    # Création du service systemd
    cat > "$SERVICE_FILE" << EOF
[Unit]
Description=Fix Chromium PWA Wayland StartupWMClass and Icons
Documentation=https://github.com/flathub/org.chromium.Chromium/issues/216

[Service]
Type=oneshot
ExecStart=$INSTALLED_SCRIPT_PATH fix
EOF

    # Création du path watcher systemd
    cat > "$PATH_UNIT_FILE" << EOF
[Unit]
Description=Watch for new or modified Chromium PWA desktop files
Documentation=https://github.com/flathub/org.chromium.Chromium/issues/216

[Path]
PathModified=%h/.local/share/applications
Unit=$SERVICE_NAME

[Install]
WantedBy=default.target
EOF

    echo "Unités créées :"
    echo "  - Service : $SERVICE_FILE"
    echo "  - Path    : $PATH_UNIT_FILE"

    # Recharger et activer
    systemctl --user daemon-reload
    systemctl --user enable --now "$PATH_UNIT_NAME"
    echo "Watcher systemd activé avec succès !"

    # Exécution immédiate des corrections
    echo ""
    echo "Exécution initiale des correctifs..."
    fix_pwa_desktop_files true
    setup_nvidia_shortcut true
    echo ""
    echo "Installation terminée. Vos PWA et raccourcis sont configurés."
}

# Désinstallation de la persistance systemd
uninstall_systemd_user() {
    echo "=== Désinstallation de la persistance utilisateur ==="

    systemctl --user disable --now "$PATH_UNIT_NAME" 2>/dev/null || true
    systemctl --user stop "$SERVICE_NAME" 2>/dev/null || true

    rm -f "$SERVICE_FILE" "$PATH_UNIT_FILE"
    systemctl --user daemon-reload 2>/dev/null || true

    if [[ -f "$INSTALLED_SCRIPT_PATH" ]]; then
        rm -f "$INSTALLED_SCRIPT_PATH"
        echo "Script supprimé : $INSTALLED_SCRIPT_PATH"
    fi

    if [[ -f "$NVIDIA_DESKTOP_FILE" ]]; then
        rm -f "$NVIDIA_DESKTOP_FILE"
        echo "Raccourci NVIDIA supprimé : $NVIDIA_DESKTOP_FILE"
        update-desktop-database "$APP_DIR" 2>/dev/null || true
    fi

    echo "Unités systemd désactivées et supprimées."
}

# Affichage du statut
show_status() {
    echo "=== Statut du correctif PWA Chromium (Wayland & Icônes) ==="
    echo "Répertoire des applications : $APP_DIR"
    echo "Répertoire des icônes       : $ICON_DIR"
    echo ""

    if [[ -f "$PATH_UNIT_FILE" ]]; then
        echo "Watcher systemd ($PATH_UNIT_NAME) : INSTALLÉ"
        systemctl --user is-active --quiet "$PATH_UNIT_NAME" && echo "  État  : ACTIF" || echo "  État  : INACTIF"
        systemctl --user is-enabled --quiet "$PATH_UNIT_NAME" && echo "  Boot  : ACTIVÉ" || echo "  Boot  : DÉSACTIVÉ"
    else
        echo "Watcher systemd : NON INSTALLÉ"
    fi

    echo ""
    echo "Compatibilité Flatpak sandboxes (~/.var/app/*/data/icons) :"
    local browsers=("org.chromium.Chromium" "com.google.Chrome" "com.brave.Browser" "com.microsoft.Edge")
    for b in "${browsers[@]}"; do
        if [[ -d "${HOME}/.var/app/${b}" ]]; then
            if [[ -L "${HOME}/.var/app/${b}/data/icons" ]]; then
                echo "  - $b : LIEN ACTIF -> $(readlink "${HOME}/.var/app/${b}/data/icons")"
            elif [[ -d "${HOME}/.var/app/${b}/data/icons" ]]; then
                echo "  - $b : DOSSIER LOCAL"
            else
                echo "  - $b : MANQUANT (sera créé automatiquement)"
            fi
        fi
    done

    echo ""
    echo "Support GPU NVIDIA :"
    if has_nvidia_gpu; then
        echo "  - Matériel NVIDIA    : DÉTECTÉ"
        if [[ -f "$NVIDIA_DESKTOP_FILE" ]]; then
            echo "  - Raccourci dédié    : INSTALLÉ ($NVIDIA_DESKTOP_FILE)"
        else
            echo "  - Raccourci dédié    : NON INSTALLÉ"
        fi
    else
        echo "  - Matériel NVIDIA    : NON DÉTECTÉ"
    fi

    echo ""
    echo "Vérification des raccourcis PWA existants :"
    fix_pwa_desktop_files true
}

# Aide
show_help() {
    cat << EOF
Usage: $(basename "$0") [action]

Corrige les icônes/regroupement des PWA Chromium et configure le raccourci GPU NVIDIA dédié.

Actions:
  install       Installe le script dans ~/.local/bin, active le watcher systemd --user
                et applique les corrections immédiatement. (Action par défaut)
  fix, run      Exécute la vérification et la correction immédiate des raccourcis PWA et NVIDIA.
  status        Affiche l'état du service systemd, des raccourcis PWA et du raccourci NVIDIA.
  uninstall     Désactive et supprime le watcher, le service systemd --user et le raccourci NVIDIA.
  -h, --help    Affiche cette aide.

Exemples:
  $(basename "$0")          # Installe et active la persistance
  $(basename "$0") fix      # Corrige les raccourcis à la volée
  $(basename "$0") status   # Vérifie l'état
EOF
}

# Point d'entrée
check_not_root

action="${1:-install}"
case "$action" in
    install)
        install_systemd_user
        ;;
    fix|run)
        fix_pwa_desktop_files "${2:-true}"
        setup_nvidia_shortcut "${2:-true}"
        ;;
    status)
        show_status
        ;;
    uninstall)
        uninstall_systemd_user
        ;;
    -h|--help)
        show_help
        ;;
    *)
        echo "Erreur: Action '$action' non reconnue." >&2
        echo ""
        show_help
        exit 1
        ;;
esac
