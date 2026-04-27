#!/usr/bin/env bash
# =====================================================================
# install-macos.sh
# Instalador de agente Wazuh para endpoints macOS del cliente __SLUG__
#
# Uso:
#   sudo bash install-macos.sh
#
# Compatible con macOS 12 Monterey en adelante (Intel y Apple Silicon)
# =====================================================================

set -euo pipefail

WAZUH_MANAGER="__MANAGER__"
WAZUH_GROUP="customer-__SLUG__"
ENROLLMENT_PWD="__ENROLLMENT_PWD__"
CUSTOMER_ID="__CUSTOMER_ID__"
SLUG="__SLUG__"

LOG="/tmp/wazuh-install-${SLUG}.log"
exec > >(tee -a "$LOG") 2>&1

log() { echo -e "[$(date +'%F %T')] $*"; }

log "Inicio instalación Wazuh Agent para tenant ${SLUG}"

[[ $EUID -eq 0 ]] || { log "ERROR: requiere sudo"; exit 1; }

# ---------- Detección de arquitectura ----------
ARCH=$(uname -m)
if [[ "$ARCH" == "arm64" ]]; then
    PKG_URL="https://packages.wazuh.com/4.x/macos/wazuh-agent-4.14.5-1.arm64.pkg"
else
    PKG_URL="https://packages.wazuh.com/4.x/macos/wazuh-agent-4.14.5-1.intel64.pkg"
fi
log "Arquitectura: $ARCH → $PKG_URL"

# ---------- Conectividad ----------
log "Comprobando conectividad con ${WAZUH_MANAGER}:1514..."
if ! /usr/bin/nc -z -G 5 "${WAZUH_MANAGER}" 1514; then
    log "ERROR: no se conecta a ${WAZUH_MANAGER}:1514. Revisa VPN."
    exit 1
fi

# ---------- Descargar pkg ----------
PKG="/tmp/wazuh-agent.pkg"
log "Descargando $PKG_URL..."
curl -fLo "$PKG" "$PKG_URL"

# ---------- Variables del instalador ----------
echo "WAZUH_MANAGER=${WAZUH_MANAGER}"             > /tmp/wazuh.env
echo "WAZUH_AGENT_GROUP=${WAZUH_GROUP}"          >> /tmp/wazuh.env
echo "WAZUH_REGISTRATION_PASSWORD=${ENROLLMENT_PWD}" >> /tmp/wazuh.env

# ---------- Instalar ----------
log "Instalando pkg..."
installer -pkg "$PKG" -target / >/dev/null
log "Instalación pkg OK"

# ---------- Configuración manual de labels (macOS pkg no acepta vars) ----------
CONF="/Library/Ossec/etc/ossec.conf"
HOSTNAME=$(hostname)

if ! grep -q "<labels>" "$CONF"; then
    log "Inyectando labels en $CONF..."
    sed -i '' "/<\/ossec_config>/i\\
  <labels>\\
    <label key=\"customer\">${SLUG}</label>\\
    <label key=\"customer_id\">${CUSTOMER_ID}</label>\\
    <label key=\"hostname\">${HOSTNAME}</label>\\
  </labels>
" "$CONF"
fi

# Forzar manager
sed -i '' "s|<address>.*</address>|<address>${WAZUH_MANAGER}</address>|" "$CONF"

# ---------- Registrar agente vía agent-auth ----------
log "Registrando agente..."
/Library/Ossec/bin/agent-auth -m "$WAZUH_MANAGER" -P "$ENROLLMENT_PWD" -G "$WAZUH_GROUP" || {
    log "ERROR: agent-auth falló. Revisa password de enrollment."
    exit 1
}

# ---------- Iniciar ----------
log "Cargando launchd..."
launchctl unload /Library/LaunchDaemons/com.wazuh.agent.plist 2>/dev/null || true
launchctl load -w /Library/LaunchDaemons/com.wazuh.agent.plist
sleep 5

# ---------- Validar ----------
if /Library/Ossec/bin/wazuh-control status | grep -q "running"; then
    log "Wazuh Agent RUNNING"
else
    log "ERROR: agente no está running"
    /Library/Ossec/bin/wazuh-control status
    exit 1
fi

# Limpiar
rm -f "$PKG" /tmp/wazuh.env
log "Instalación completada. Log: $LOG"
