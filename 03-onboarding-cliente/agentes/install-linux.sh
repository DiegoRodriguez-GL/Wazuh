#!/usr/bin/env bash
# =====================================================================
# install-linux.sh
# Instalador de agente Wazuh para endpoints Linux del cliente __SLUG__
#
# Uso:
#   sudo bash install-linux.sh
#
# Soporta: Ubuntu/Debian, RHEL/CentOS/Rocky/Alma, SLES
# =====================================================================

set -euo pipefail
IFS=$'\n\t'

WAZUH_MANAGER="__MANAGER__"
WAZUH_GROUP="customer-__SLUG__"
ENROLLMENT_PWD="__ENROLLMENT_PWD__"
CUSTOMER_ID="__CUSTOMER_ID__"
SLUG="__SLUG__"

LOG="/var/log/wazuh-install-${SLUG}.log"
exec > >(tee -a "$LOG") 2>&1

log() { echo -e "[$(date +'%F %T')] $*"; }

log "Inicio instalación Wazuh Agent para tenant ${SLUG}"

# ---------- Detección de SO ----------
if [[ -f /etc/os-release ]]; then
    . /etc/os-release
    OS_FAMILY="${ID_LIKE:-$ID}"
else
    log "ERROR: /etc/os-release no encontrado"
    exit 1
fi
log "SO detectado: $PRETTY_NAME"

# ---------- Verificar privilegios y conectividad ----------
[[ $EUID -eq 0 ]] || { log "ERROR: necesita ejecutarse como root"; exit 1; }

log "Comprobando conectividad con ${WAZUH_MANAGER}:1514..."
if ! timeout 5 bash -c "</dev/tcp/${WAZUH_MANAGER}/1514" 2>/dev/null; then
    log "ERROR: no se puede conectar a ${WAZUH_MANAGER}:1514. Verifica VPN."
    exit 1
fi

# ---------- Instalar repo y paquete ----------
case "$OS_FAMILY" in
    *debian*|*ubuntu*)
        log "Configurando repo APT..."
        apt-get update
        apt-get install -y curl gnupg apt-transport-https ca-certificates
        curl -s https://packages.wazuh.com/key/GPG-KEY-WAZUH | \
            gpg --no-default-keyring --keyring gnupg-ring:/usr/share/keyrings/wazuh.gpg --import
        chmod 644 /usr/share/keyrings/wazuh.gpg
        echo "deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" \
            > /etc/apt/sources.list.d/wazuh.list

        apt-get update
        WAZUH_MANAGER="$WAZUH_MANAGER" \
        WAZUH_AGENT_GROUP="$WAZUH_GROUP" \
        WAZUH_REGISTRATION_PASSWORD="$ENROLLMENT_PWD" \
        apt-get install -y wazuh-agent
        ;;

    *rhel*|*centos*|*fedora*|*rocky*|*alma*)
        log "Configurando repo YUM..."
        cat > /etc/yum.repos.d/wazuh.repo <<EOF
[wazuh]
gpgcheck=1
gpgkey=https://packages.wazuh.com/key/GPG-KEY-WAZUH
enabled=1
name=EL-\$releasever - Wazuh
baseurl=https://packages.wazuh.com/4.x/yum/
protect=1
EOF
        WAZUH_MANAGER="$WAZUH_MANAGER" \
        WAZUH_AGENT_GROUP="$WAZUH_GROUP" \
        WAZUH_REGISTRATION_PASSWORD="$ENROLLMENT_PWD" \
        yum install -y wazuh-agent
        ;;

    *suse*|*sles*)
        log "Configurando repo Zypper..."
        rpm --import https://packages.wazuh.com/key/GPG-KEY-WAZUH
        cat > /etc/zypp/repos.d/wazuh.repo <<EOF
[wazuh]
name=Wazuh
gpgcheck=1
gpgkey=https://packages.wazuh.com/key/GPG-KEY-WAZUH
enabled=1
baseurl=https://packages.wazuh.com/4.x/yum/
protect=1
EOF
        WAZUH_MANAGER="$WAZUH_MANAGER" \
        WAZUH_AGENT_GROUP="$WAZUH_GROUP" \
        WAZUH_REGISTRATION_PASSWORD="$ENROLLMENT_PWD" \
        zypper install -y wazuh-agent
        ;;

    *)
        log "ERROR: SO no soportado por este script"
        exit 1
        ;;
esac

# ---------- Inyectar labels en ossec.conf ----------
log "Inyectando labels..."
HOSTNAME=$(hostname -f 2>/dev/null || hostname)

# Solo inyectar si no existen ya
if ! grep -q "<labels>" /var/ossec/etc/ossec.conf; then
    sed -i "/<\/ossec_config>/i\\
  <labels>\\
    <label key=\"customer\">${SLUG}</label>\\
    <label key=\"customer_id\">${CUSTOMER_ID}</label>\\
    <label key=\"hostname\">${HOSTNAME}</label>\\
  </labels>" /var/ossec/etc/ossec.conf
fi

# ---------- Habilitar y arrancar ----------
log "Habilitando y arrancando wazuh-agent..."
systemctl daemon-reload
systemctl enable wazuh-agent
systemctl restart wazuh-agent

sleep 10

# ---------- Validar ----------
if systemctl is-active --quiet wazuh-agent; then
    log "Servicio wazuh-agent ACTIVO"
else
    log "ERROR: servicio no está activo"
    journalctl -u wazuh-agent --since "1 minute ago" --no-pager | tail -30
    exit 1
fi

if grep -q "Connected to the server" /var/ossec/logs/ossec.log; then
    log "ÉXITO: agente conectado al manager"
else
    log "AVISO: no se detecta 'Connected' aún. Esperando 30s más..."
    sleep 30
    grep "Connected to the server" /var/ossec/logs/ossec.log && log "OK ahora sí" || log "Sigue sin conectar; revisar."
fi

log "Instalación completada. Log: $LOG"
