#!/bin/bash
set -euo pipefail

export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

SCRIPT_NAME="$(basename "$0")"
CONTAINER_NAME="pxe-server-$$"
IMAGE="docker.io/library/debian:trixie-slim"

IFACE=""
ISO_PATH=""
PXE_IP="10.0.0.1"
SUBNET_CIDR="24"
DHCP_START=""
DHCP_END=""
HTTP_PORT="8080"
DNS_SERVERS="1.1.1.1,8.8.8.8"
ENABLE_NAT=true

SUDO=""
[[ $EUID -ne 0 ]] && SUDO="sudo"

WORK_DIR=""
ISO_MNT=""
WAN_IFACE=""
NAT_ADDED=false
FWD_OUT_ADDED=false
FWD_IN_ADDED=false
IP_CONFIGURED=false
CONTAINER_STARTED=false
CLEANUP_DONE=false

BOOT_LABEL=""
BOOT_TYPE=""
KERNEL_CMD=""
INITRD_URL=""
KERNEL_URL=""
NETBOOT_CODENAME=""
NETBOOT_MAJOR=""

usage() {
    cat <<EOF
Usage: $SCRIPT_NAME -i <chemin.iso> [-e <interface>] [options]

Options:
  -i, --iso <fichier>         ISO Linux cible (Ubuntu Live/Server, Debian Live ou Debian netinst)
  -e, --iface <interface>     Interface Ethernet vers le client PXE (menu si omis)
      --ip <adresse>          IP du serveur PXE (défaut: $PXE_IP)
      --cidr <masque>         Masque CIDR du sous-réseau (défaut: $SUBNET_CIDR)
      --dhcp-range <s,e>      Plage DHCP début,fin (défaut: .100,.200 du sous-réseau)
      --http-port <port>      Port HTTP pour l'ISO et iPXE (défaut: $HTTP_PORT)
      --dns <ip1,ip2>         Serveurs DNS poussés par DHCP (défaut: $DNS_SERVERS)
      --image <image>         Image Podman (défaut: $IMAGE)
      --no-nat                Ne pas activer le partage Internet (NAT)
  -h, --help                  Afficher cette aide

Exemples:
  $SCRIPT_NAME -i ~/Téléchargements/ubuntu-24.04.1-live-server-amd64.iso -e enx0c3796d52b21
  $SCRIPT_NAME ~/Téléchargements/debian-live-12.7.0-amd64-xfce.iso
EOF
}

die() {
    echo "[!] $*" >&2
    exit 1
}

cleanup() {
    $CLEANUP_DONE && return
    CLEANUP_DONE=true

    if ! $CONTAINER_STARTED && [[ -z "$WORK_DIR" ]] && ! $NAT_ADDED && ! $FWD_OUT_ADDED && ! $FWD_IN_ADDED && ! $IP_CONFIGURED; then
        return
    fi

    echo ""
    echo "==> Nettoyage..."
    if $CONTAINER_STARTED; then
        $SUDO podman rm -f "$CONTAINER_NAME" &>/dev/null || true
    fi

    if [[ -n "$ISO_MNT" ]] && mountpoint -q "$ISO_MNT" 2>/dev/null; then
        $SUDO umount "$ISO_MNT" 2>/dev/null || true
    fi

    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi

    if $FWD_OUT_ADDED && [[ -n "$WAN_IFACE" && -n "$IFACE" ]]; then
        $SUDO iptables -D FORWARD -i "$IFACE" -o "$WAN_IFACE" -j ACCEPT 2>/dev/null || true
    fi

    if $FWD_IN_ADDED && [[ -n "$WAN_IFACE" && -n "$IFACE" ]]; then
        $SUDO iptables -D FORWARD -i "$WAN_IFACE" -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    fi

    if $NAT_ADDED && [[ -n "$WAN_IFACE" ]]; then
        local subnet_net
        subnet_net="$(network_cidr "$PXE_IP" "$SUBNET_CIDR")"
        $SUDO iptables -t nat -D POSTROUTING -s "$subnet_net" -o "$WAN_IFACE" -j MASQUERADE 2>/dev/null || true
    fi

    if $IP_CONFIGURED && [[ -n "$IFACE" ]]; then
        $SUDO ip addr del "${PXE_IP}/${SUBNET_CIDR}" dev "$IFACE" 2>/dev/null || true
    fi
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

network_cidr() {
    local ip="$1" cidr="$2"
    local IFS=.
    read -r a b c d <<< "$ip"
    local ip_int=$(( (a << 24) + (b << 16) + (c << 8) + d ))
    local mask=$(( 0xFFFFFFFF << (32 - cidr) & 0xFFFFFFFF ))
    local net=$(( ip_int & mask ))
    echo "$(( (net >> 24) & 255 )).$(( (net >> 16) & 255 )).$(( (net >> 8) & 255 )).$(( net & 255 ))/${cidr}"
}

cidr_to_netmask() {
    local cidr="$1"
    local mask=$(( 0xFFFFFFFF << (32 - cidr) & 0xFFFFFFFF ))
    echo "$(( (mask >> 24) & 255 )).$(( (mask >> 16) & 255 )).$(( (mask >> 8) & 255 )).$(( mask & 255 ))"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i|--iso)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                ISO_PATH="$2"
                shift 2
                ;;
            -e|--iface)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                IFACE="$2"
                shift 2
                ;;
            --ip)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                PXE_IP="$2"
                shift 2
                ;;
            --cidr)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                SUBNET_CIDR="$2"
                shift 2
                ;;
            --dhcp-range)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                [[ "$2" == *,* ]] || die "Format attendu pour --dhcp-range: DEBUT,FIN"
                DHCP_START="${2%%,*}"
                DHCP_END="${2#*,}"
                shift 2
                ;;
            --http-port)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                HTTP_PORT="$2"
                shift 2
                ;;
            --dns)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                DNS_SERVERS="$2"
                shift 2
                ;;
            --image)
                [[ $# -lt 2 ]] && die "Option $1 requiert un argument"
                IMAGE="$2"
                shift 2
                ;;
            --no-nat)
                ENABLE_NAT=false
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -*)
                die "Option inconnue: $1 (utilise --help)"
                ;;
            *)
                if [[ -z "$ISO_PATH" ]]; then
                    ISO_PATH="$1"
                    shift
                else
                    die "Argument inattendu: $1"
                fi
                ;;
        esac
    done
}

check_deps() {
    local cmd
    for cmd in podman ip mount umount iptables; do
        command -v "$cmd" &>/dev/null || die "Commande requise introuvable: $cmd"
    done
}

select_interface() {
    if [[ -n "$IFACE" ]]; then
        ip link show "$IFACE" &>/dev/null || die "Interface $IFACE introuvable"
        return
    fi

    local candidates=()
    local dev state mac
    while read -r dev; do
        [[ -z "$dev" ]] && continue
        case "$dev" in
            lo|wl*|tun*|tap*|br*|docker*|podman*|veth*|virbr*|cscotun*|peer*) continue ;;
        esac
        candidates+=("$dev")
    done < <(ip -o link show | awk -F': ' '{print $2}' | cut -d@ -f1)

    [[ ${#candidates[@]} -eq 0 ]] && die "Aucune interface Ethernet détectée (spécifie -e <iface>)"

    if [[ ${#candidates[@]} -eq 1 ]]; then
        IFACE="${candidates[0]}"
        echo "==> Interface Ethernet détectée automatiquement: $IFACE"
        return
    fi

    echo "Interfaces Ethernet disponibles :"
    local i=1
    for dev in "${candidates[@]}"; do
        state=$(cat "/sys/class/net/$dev/operstate" 2>/dev/null || echo "unknown")
        mac=$(cat "/sys/class/net/$dev/address" 2>/dev/null || echo "?")
        printf "  [%d] %-20s état=%-6s mac=%s\n" "$i" "$dev" "$state" "$mac"
        ((i++))
    done

    local choice
    read -rp "Choix [1-${#candidates[@]}]: " choice
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#candidates[@]} )) || die "Choix invalide"
    IFACE="${candidates[$((choice - 1))]}"
}

configure_network() {
    if [[ "$(cat "/sys/class/net/$IFACE/operstate" 2>/dev/null)" != "up" ]] && \
       [[ "$(cat "/sys/class/net/$IFACE/carrier" 2>/dev/null)" != "1" ]]; then
        echo "[!] Interface $IFACE down — branche le câble avant de continuer"
        echo "    État actuel: $(cat "/sys/class/net/$IFACE/operstate" 2>/dev/null || echo 'inconnu')"
        read -rp "Continuer quand même ? [y/N] " REPLY
        [[ "$REPLY" =~ ^[Yy]$ ]] || exit 1
    fi

    echo "==> Libération de $IFACE (NetworkManager / bridge)"
    if command -v nmcli &>/dev/null; then
        local nm_conn
        nm_conn=$(nmcli -g GENERAL.CONNECTION device show "$IFACE" 2>/dev/null | head -1 || true)
        if [[ -n "$nm_conn" && "$nm_conn" != "--" ]]; then
            echo "    Déconnexion profil NM: $nm_conn"
            $SUDO nmcli connection down "$nm_conn" 2>/dev/null || true
        fi
    fi

    if ip link show "$IFACE" 2>/dev/null | grep -q "master"; then
        local bridge
        bridge=$(ip link show "$IFACE" | grep -oP 'master \K\S+' || true)
        [[ -n "$bridge" ]] && echo "    Retrait du bridge: $bridge"
        $SUDO ip link set "$IFACE" nomaster 2>/dev/null || true
    fi

    echo "==> Configuration IP de $IFACE ($PXE_IP/$SUBNET_CIDR)"
    $SUDO ip addr flush dev "$IFACE"
    $SUDO ip addr add "${PXE_IP}/${SUBNET_CIDR}" dev "$IFACE"
    $SUDO ip link set "$IFACE" up
    IP_CONFIGURED=true

    if $ENABLE_NAT; then
        WAN_IFACE=$(ip route show default 2>/dev/null | awk '{print $5}' | head -1 || true)
        if [[ -n "$WAN_IFACE" && "$WAN_IFACE" != "$IFACE" ]]; then
            local subnet_net
            subnet_net="$(network_cidr "$PXE_IP" "$SUBNET_CIDR")"
            $SUDO sysctl -w net.ipv4.ip_forward=1 >/dev/null
            if ! $SUDO iptables -t nat -C POSTROUTING -s "$subnet_net" -o "$WAN_IFACE" -j MASQUERADE 2>/dev/null; then
                $SUDO iptables -t nat -A POSTROUTING -s "$subnet_net" -o "$WAN_IFACE" -j MASQUERADE
                NAT_ADDED=true
            fi
            if ! $SUDO iptables -C FORWARD -i "$IFACE" -o "$WAN_IFACE" -j ACCEPT 2>/dev/null; then
                $SUDO iptables -I FORWARD 1 -i "$IFACE" -o "$WAN_IFACE" -j ACCEPT
                FWD_OUT_ADDED=true
            fi
            if ! $SUDO iptables -C FORWARD -i "$WAN_IFACE" -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; then
                $SUDO iptables -I FORWARD 1 -i "$WAN_IFACE" -o "$IFACE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
                FWD_IN_ADDED=true
            fi
            echo "==> NAT et FORWARD activés via $WAN_IFACE"
        else
            echo "[!] Pas de route par défaut exploitable — client PXE sans accès Internet"
        fi
    fi
}

first_existing() {
    local base="$1"
    shift
    local rel
    for rel in "$@"; do
        if [[ -e "${base}/${rel}" ]]; then
            echo "$rel"
            return 0
        fi
    done
    return 1
}

detect_iso_boot() {
    local base_url="http://${PXE_IP}:${HTTP_PORT}"
    local iso_name
    iso_name="$(basename "$ISO_PATH")"

    if [[ -d "$ISO_MNT/casper" ]]; then
        local kernel_rel initrd_rel
        kernel_rel=$(first_existing "$ISO_MNT" "casper/vmlinuz" "casper/vmlinuz.efi") || \
            die "Noyau introuvable dans casper/ de $iso_name"
        initrd_rel=$(first_existing "$ISO_MNT" "casper/initrd" "casper/initrd.lz" "casper/initrd.gz" "casper/initrd.zst") || \
            die "Initrd introuvable dans casper/ de $iso_name"

        BOOT_TYPE="Ubuntu Live/Server (casper)"
        BOOT_LABEL="$iso_name"
        KERNEL_URL="${base_url}/iso/${kernel_rel}"
        INITRD_URL="${base_url}/iso/${initrd_rel}"
        KERNEL_CMD="initrd=initrd.magic boot=casper root=/dev/ram0 ramdisk_size=1500000 ip=dhcp cloud-config-url=/dev/null url=${base_url}/boot.iso ---"

        local iso_bytes
        iso_bytes=$(stat -c%s "$ISO_PATH")
        if (( iso_bytes > 2147483648 )); then
            echo "[!] ISO casper de $((iso_bytes / 1048576)) Mo : le client chargera l'ISO complète en RAM"
        fi
        return
    fi

    if [[ -d "$ISO_MNT/live" && -f "$ISO_MNT/live/filesystem.squashfs" ]]; then
        local vmlinuz_path initrd_path
        vmlinuz_path=$(find "$ISO_MNT/live" -maxdepth 1 \( -type f -o -type l \) -name 'vmlinuz*' | sort | head -n1)
        initrd_path=$(find "$ISO_MNT/live" -maxdepth 1 \( -type f -o -type l \) -name 'initrd*' | sort | head -n1)
        [[ -n "$vmlinuz_path" && -n "$initrd_path" ]] || \
            die "Noyau ou initrd introuvable dans live/ de $iso_name"

        BOOT_TYPE="Debian Live (live-boot)"
        BOOT_LABEL="$iso_name"
        KERNEL_URL="${base_url}/iso/live/$(basename "$vmlinuz_path")"
        INITRD_URL="${base_url}/iso/live/$(basename "$initrd_path")"
        KERNEL_CMD="initrd=initrd.magic boot=live components fetch=${base_url}/iso/live/filesystem.squashfs"
        return
    fi

    if [[ -d "$ISO_MNT/install.amd" ]]; then
        local disk_info=""
        [[ -f "$ISO_MNT/.disk/info" ]] && disk_info="$(cat "$ISO_MNT/.disk/info")"
        NETBOOT_CODENAME="$(printf '%s' "$disk_info" | sed -n 's/.*"\([^"]*\)".*/\1/p' | tr '[:upper:]' '[:lower:]')"
        NETBOOT_MAJOR="$(printf '%s' "$disk_info" | grep -oE 'Debian GNU/Linux [0-9]+' | awk '{print $3}' || true)"
        [[ -n "$NETBOOT_CODENAME" ]] || NETBOOT_CODENAME="trixie"

        BOOT_TYPE="Debian Netboot (${NETBOOT_CODENAME})"
        BOOT_LABEL="$iso_name"
        KERNEL_URL="${base_url}/netboot/linux"
        INITRD_URL="${base_url}/netboot/initrd.gz"
        KERNEL_CMD="initrd=initrd.magic vga=788 --- quiet"
        return
    fi

    die "Structure ISO non reconnue dans $iso_name (ni /casper ni /live/filesystem.squashfs)"
}

generate_configs() {
    mkdir -p "$WORK_DIR/http"
    chmod 755 "$WORK_DIR" "$WORK_DIR/http"

    local netmask
    netmask="$(cidr_to_netmask "$SUBNET_CIDR")"

    cat > "$WORK_DIR/dnsmasq.conf" <<EOF
interface=${IFACE}
bind-interfaces
port=0

dhcp-range=${DHCP_START},${DHCP_END},${netmask},12h
dhcp-option=option:router,${PXE_IP}
dhcp-option=option:dns-server,${DNS_SERVERS}

enable-tftp
tftp-root=/srv/tftp

dhcp-match=set:ipxe,175
dhcp-match=set:efi-x86_64,option:client-arch,7
dhcp-match=set:efi-x86_64,option:client-arch,9
dhcp-match=set:bios,option:client-arch,0

dhcp-boot=tag:!ipxe,tag:bios,undionly.kpxe
dhcp-boot=tag:!ipxe,tag:efi-x86_64,ipxe.efi
dhcp-boot=tag:ipxe,http://${PXE_IP}:${HTTP_PORT}/boot.ipxe

log-dhcp
EOF

    cat > "$WORK_DIR/nginx.conf" <<EOF
user root;
worker_processes 1;
pid /run/nginx.pid;

events {
    worker_connections 256;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    sendfile on;
    tcp_nopush on;
    access_log /dev/stdout;
    error_log /dev/stderr;

    server {
        listen ${PXE_IP}:${HTTP_PORT};
        root /srv/http;
        autoindex on;
    }
}
EOF

    cat > "$WORK_DIR/http/boot.ipxe" <<EOF
#!ipxe
echo Demarrage PXE : ${BOOT_LABEL} (${BOOT_TYPE})
kernel ${KERNEL_URL} ${KERNEL_CMD}
initrd ${INITRD_URL}
boot || shell
EOF
}

main() {
    parse_args "$@"

    [[ -n "$ISO_PATH" ]] || { usage; exit 1; }
    ISO_PATH="$(realpath -e "$ISO_PATH" 2>/dev/null)" || die "ISO introuvable: $ISO_PATH"
    [[ -f "$ISO_PATH" ]] || die "Chemin invalide (pas un fichier): $ISO_PATH"

    if [[ -z "$DHCP_START" || -z "$DHCP_END" ]]; then
        local ip_prefix="${PXE_IP%.*}"
        DHCP_START="${ip_prefix}.100"
        DHCP_END="${ip_prefix}.200"
    fi

    check_deps
    select_interface

    WORK_DIR="$(mktemp -d /tmp/pxe-server.XXXXXX)"
    ISO_MNT="$WORK_DIR/mnt"
    mkdir -p "$ISO_MNT"

    echo "==> Montage lecture seule de $(basename "$ISO_PATH")"
    $SUDO mount -o loop,ro "$ISO_PATH" "$ISO_MNT"

    detect_iso_boot
    configure_network
    generate_configs

    echo ""
    echo "==> Démarrage du serveur PXE éphémère (Ctrl+C pour arrêter)"
    echo "    ISO        : $ISO_PATH ($BOOT_TYPE)"
    echo "    Interface  : $IFACE ($PXE_IP/$SUBNET_CIDR)"
    echo "    DHCP       : $DHCP_START - $DHCP_END"
    echo "    HTTP       : http://${PXE_IP}:${HTTP_PORT}/boot.ipxe"
    echo ""

    CONTAINER_STARTED=true
    $SUDO podman run --rm --name "$CONTAINER_NAME" --network host \
        --cap-add=NET_ADMIN --cap-add=NET_BIND_SERVICE --cap-add=NET_RAW \
        -e NETBOOT_CODENAME="$NETBOOT_CODENAME" \
        -e NETBOOT_MAJOR="$NETBOOT_MAJOR" \
        -v "$WORK_DIR/dnsmasq.conf:/etc/dnsmasq.pxe.conf:ro" \
        -v "$WORK_DIR/nginx.conf:/etc/nginx/pxe.conf:ro" \
        -v "$WORK_DIR/http/boot.ipxe:/srv/http/boot.ipxe:ro" \
        -v "$ISO_MNT:/srv/http/iso:ro" \
        -v "$ISO_PATH:/srv/http/boot.iso:ro" \
        "$IMAGE" \
        sh -c '
            set -e
            apt-get update -qq
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends -qq dnsmasq-base ipxe nginx-light >/dev/null
            if [ -n "$NETBOOT_CODENAME" ]; then
                mkdir -p /srv/http/netboot
                if [ "$NETBOOT_MAJOR" = "13" ] || [ "$NETBOOT_CODENAME" = "trixie" ]; then
                    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends -qq debian-installer-13-netboot-amd64 >/dev/null
                    cp /usr/lib/debian-installer/images/13/amd64/text/debian-installer/amd64/linux /srv/http/netboot/linux
                    cp /usr/lib/debian-installer/images/13/amd64/text/debian-installer/amd64/initrd.gz /srv/http/netboot/initrd.gz
                else
                    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends -qq ca-certificates curl >/dev/null
                    base="https://deb.debian.org/debian/dists/${NETBOOT_CODENAME}/main/installer-amd64/current/images/netboot/debian-installer/amd64"
                    curl -fsSL "$base/linux" -o /srv/http/netboot/linux
                    curl -fsSL "$base/initrd.gz" -o /srv/http/netboot/initrd.gz
                fi
            fi
            mkdir -p /srv/tftp
            cp /usr/lib/ipxe/undionly.kpxe /srv/tftp/undionly.kpxe
            cp /usr/lib/ipxe/ipxe.efi /srv/tftp/ipxe.efi
            nginx -c /etc/nginx/pxe.conf
            exec dnsmasq -k --log-facility=- --conf-file=/etc/dnsmasq.pxe.conf
        '
}

main "$@"
