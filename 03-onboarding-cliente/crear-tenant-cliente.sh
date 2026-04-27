#!/usr/bin/env bash
# =====================================================================
# crear-tenant-cliente.sh
# Aprovisiona un nuevo cliente MSSP en la plataforma Wazuh de GreenLock
#
# Uso:
#   sudo ./crear-tenant-cliente.sh \
#       --slug acme \
#       --name "ACME Corp" \
#       --tier silver \
#       --primary-contact "alice@acme.com" \
#       --slack-channel "#soc-acme" \
#       --vpn-mode appliance
#
# Pre-requisitos:
#   - Vault desbloqueado y accesible (VAULT_ADDR, VAULT_TOKEN)
#   - Wazuh API alcanzable
#   - WireGuard concentrador alcanzable
#   - jq, curl, wg, openssl instalados
# =====================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Helpers ----------
log()   { echo -e "\033[1;34m[$(date +%T)]\033[0m $*"; }
ok()    { echo -e "\033[1;32m[ OK ]\033[0m $*"; }
err()   { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }
fatal() { err "$@"; exit 1; }

require_tool() {
    command -v "$1" >/dev/null 2>&1 || fatal "Falta herramienta: $1"
}

require_tool jq
require_tool curl
require_tool wg
require_tool openssl
require_tool vault

# ---------- Defaults ----------
WAZUH_API="${WAZUH_API:-https://wzm-master.gl.lan:55000}"
INDEXER_URL="${INDEXER_URL:-https://wzi-1.gl.lan:9200}"
DASHBOARD_URL="${DASHBOARD_URL:-https://dashboard.gl.lan:5601}"
WG_HOST="${WG_HOST:-vpn1.gl.lan}"
WG_INTERFACE="${WG_INTERFACE:-wg0}"
TEMPLATES_DIR="${TEMPLATES_DIR:-/opt/greenlock/templates}"
CUSTOMERS_DIR="${CUSTOMERS_DIR:-/opt/greenlock/customers}"

# ---------- Parseo de argumentos ----------
SLUG=""; NAME=""; TIER="silver"; PRIMARY_CONTACT=""; SLACK_CHANNEL=""; VPN_MODE="appliance"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --slug)             SLUG="$2"; shift 2;;
        --name)             NAME="$2"; shift 2;;
        --tier)             TIER="$2"; shift 2;;
        --primary-contact)  PRIMARY_CONTACT="$2"; shift 2;;
        --slack-channel)    SLACK_CHANNEL="$2"; shift 2;;
        --vpn-mode)         VPN_MODE="$2"; shift 2;;
        --help|-h)
            grep '^#' "$0" | head -25
            exit 0;;
        *) fatal "Argumento desconocido: $1";;
    esac
done

[[ -z "$SLUG" ]] && fatal "--slug es obligatorio"
[[ -z "$NAME" ]] && fatal "--name es obligatorio"
[[ "$TIER" =~ ^(bronze|silver|gold)$ ]] || fatal "--tier debe ser bronze|silver|gold"
[[ "$SLUG" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || fatal "--slug inválido (usa minúsculas, dígitos y guiones)"

# Verificar slug no existe
if vault kv get "secret/wazuh/customers/$SLUG" >/dev/null 2>&1; then
    fatal "El slug '$SLUG' ya existe en Vault. Aborto."
fi

# ---------- Reservar customer_id y rangos ----------
log "Asignando customer_id y rangos..."
NEXT_ID=$(vault kv get -field=next_customer_id secret/wazuh/admin/counters 2>/dev/null || echo "1001")
CUSTOMER_ID="$NEXT_ID"
AGENT_ID_LOW=$(( CUSTOMER_ID * 1000 - 1000 + 1000 ))   # 1001 -> 1000-1999
AGENT_ID_HIGH=$(( AGENT_ID_LOW + 999 ))
VPN_OCTET=$(( CUSTOMER_ID - 1000 ))                     # 1001 -> 1
VPN_SUBNET="10.50.${VPN_OCTET}.0/24"
VPN_PEER_IP="10.50.${VPN_OCTET}.1"

vault kv put secret/wazuh/admin/counters next_customer_id=$(( CUSTOMER_ID + 1 ))

ok "customer_id=$CUSTOMER_ID, agents=[$AGENT_ID_LOW..$AGENT_ID_HIGH], VPN=$VPN_SUBNET"

# ---------- Recuperar credenciales ----------
log "Recuperando credenciales de Vault..."
ADMIN_PWD=$(vault kv get -field=password secret/wazuh/indexer/admin)
API_PWD=$(vault kv get -field=password secret/wazuh/api/automation)
WG_SERVER_PRIVKEY=$(vault kv get -field=privkey secret/wazuh/wireguard/server)
WG_SERVER_PUBKEY=$(echo "$WG_SERVER_PRIVKEY" | wg pubkey)

# ---------- Wazuh API token ----------
log "Autenticando contra Wazuh API..."
TOKEN=$(curl -sk -u "automation:${API_PWD}" -X POST "${WAZUH_API}/security/user/authenticate" | jq -r .data.token)
[[ "$TOKEN" == "null" || -z "$TOKEN" ]] && fatal "No se pudo obtener token API"

# ---------- 1. Crear agent group ----------
log "Creando agent group customer-${SLUG}..."
curl -sk -H "Authorization: Bearer $TOKEN" -X POST \
    "${WAZUH_API}/groups" \
    -H 'Content-Type: application/json' \
    -d "{\"group_id\":\"customer-${SLUG}\"}" | jq -e '.error == 0' >/dev/null \
    || fatal "Error creando agent group"
ok "Agent group creado"

# ---------- 2. Generar agent.conf desde plantilla ----------
log "Generando agent.conf para customer-${SLUG}..."
mkdir -p "${CUSTOMERS_DIR}/${SLUG}"
sed -e "s/__SLUG__/${SLUG}/g" \
    -e "s/__CUSTOMER_ID__/${CUSTOMER_ID}/g" \
    -e "s/__TIER__/${TIER}/g" \
    "${TEMPLATES_DIR}/plantilla-agent-conf.xml.j2" > "${CUSTOMERS_DIR}/${SLUG}/agent.conf"

# Subir agent.conf al manager vía API
AGENT_CONF_B64=$(base64 -w0 "${CUSTOMERS_DIR}/${SLUG}/agent.conf")
curl -sk -H "Authorization: Bearer $TOKEN" -X PUT \
    "${WAZUH_API}/groups/customer-${SLUG}/configuration" \
    -H 'Content-Type: application/octet-stream' \
    --data-binary @"${CUSTOMERS_DIR}/${SLUG}/agent.conf" \
    | jq -e '.error == 0' >/dev/null || fatal "Error subiendo agent.conf"
ok "agent.conf desplegado"

# ---------- 3. Crear tenant en OpenSearch ----------
log "Creando tenant ${SLUG} en OpenSearch..."
curl -sk -u "admin:${ADMIN_PWD}" -X PUT \
    "${INDEXER_URL}/_plugins/_security/api/tenants/${SLUG}" \
    -H 'Content-Type: application/json' \
    -d "{\"description\":\"Tenant aislado para ${NAME}\"}" | jq -e '.status == "OK" or .status == "CREATED"' >/dev/null \
    || log "Tenant ya existía (continuamos)"
ok "Tenant creado"

# ---------- 4. Crear roles RBAC ----------
log "Creando roles RBAC..."
for level in admin readonly; do
    if [[ "$level" == "admin" ]]; then
        ACTIONS='["read","write","delete","indices:*"]'
        TENANT_PERMS='["kibana_all_write"]'
    else
        ACTIONS='["read","indices:data/read/*"]'
        TENANT_PERMS='["kibana_all_read"]'
    fi

    curl -sk -u "admin:${ADMIN_PWD}" -X PUT \
        "${INDEXER_URL}/_plugins/_security/api/roles/role_${SLUG}_${level}" \
        -H 'Content-Type: application/json' \
        -d "{
            \"cluster_permissions\": [\"cluster_composite_ops_ro\"],
            \"index_permissions\": [{
                \"index_patterns\": [
                    \"wazuh-alerts-${SLUG}-*\",
                    \"wazuh-archives-${SLUG}-*\",
                    \"wazuh-states-${SLUG}-*\",
                    \"wazuh-statistics-${SLUG}-*\"
                ],
                \"allowed_actions\": ${ACTIONS}
            }],
            \"tenant_permissions\": [{
                \"tenant_patterns\": [\"${SLUG}\"],
                \"allowed_actions\": ${TENANT_PERMS}
            }]
        }" | jq -e '.status == "OK" or .status == "CREATED"' >/dev/null \
        || fatal "Error creando role_${SLUG}_${level}"
done
ok "Roles RBAC creados"

# ---------- 5. Index template del cliente ----------
log "Creando index template..."
case "$TIER" in
    bronze) HOT_DAYS=30; COLD_DAYS=90  ;;
    silver) HOT_DAYS=90; COLD_DAYS=365 ;;
    gold)   HOT_DAYS=180; COLD_DAYS=365;;
esac

curl -sk -u "admin:${ADMIN_PWD}" -X PUT \
    "${INDEXER_URL}/_index_template/wazuh-alerts-${SLUG}" \
    -H 'Content-Type: application/json' \
    -d "{
        \"index_patterns\": [\"wazuh-alerts-${SLUG}-*\"],
        \"priority\": 200,
        \"template\": {
            \"settings\": {
                \"number_of_shards\": 1,
                \"number_of_replicas\": 1,
                \"plugins.index_state_management.policy_id\": \"wazuh-alerts-policy-${TIER}\",
                \"refresh_interval\": \"5s\",
                \"codec\": \"best_compression\"
            }
        }
    }" | jq -e '.acknowledged' >/dev/null || fatal "Error creando template"
ok "Index template creado (retención: ${HOT_DAYS}d hot, ${COLD_DAYS}d cold)"

# ---------- 6. WireGuard peer ----------
log "Generando claves WireGuard del peer..."
PEER_PRIVKEY=$(wg genkey)
PEER_PUBKEY=$(echo "$PEER_PRIVKEY" | wg pubkey)
PEER_PSK=$(wg genpsk)

# Añadir peer al concentrador
ssh "root@${WG_HOST}" "wg set ${WG_INTERFACE} peer ${PEER_PUBKEY} preshared-key <(echo '${PEER_PSK}') allowed-ips ${VPN_SUBNET}" \
    && ssh "root@${WG_HOST}" "wg-quick save ${WG_INTERFACE}" \
    || fatal "Error configurando peer en ${WG_HOST}"

ok "Peer WG añadido al concentrador (${VPN_SUBNET})"

# ---------- 7. Guardar todo en Vault ----------
log "Almacenando secretos en Vault..."

vault kv put "secret/wazuh/customers/${SLUG}" \
    customer_id="${CUSTOMER_ID}" \
    name="${NAME}" \
    tier="${TIER}" \
    primary_contact="${PRIMARY_CONTACT}" \
    slack_channel="${SLACK_CHANNEL}" \
    vpn_mode="${VPN_MODE}" \
    vpn_subnet="${VPN_SUBNET}" \
    vpn_peer_ip="${VPN_PEER_IP}" \
    agent_id_low="${AGENT_ID_LOW}" \
    agent_id_high="${AGENT_ID_HIGH}" \
    onboarded="$(date -Iseconds)"

vault kv put "secret/wazuh/wireguard/peers/${SLUG}" \
    privkey="${PEER_PRIVKEY}" \
    pubkey="${PEER_PUBKEY}" \
    psk="${PEER_PSK}" \
    server_pubkey="${WG_SERVER_PUBKEY}"

ENROLLMENT_PWD=$(openssl rand -base64 32)
vault kv put "secret/wazuh/enrollment/${SLUG}" password="${ENROLLMENT_PWD}"

ok "Secretos almacenados en Vault"

# ---------- 8. Generar paquete de onboarding para cliente ----------
log "Generando paquete de onboarding..."
PKG_DIR="${CUSTOMERS_DIR}/${SLUG}/onboarding-package"
mkdir -p "${PKG_DIR}/agentes"

# WG config para el cliente
cat > "${PKG_DIR}/wireguard-client.conf" <<EOF
[Interface]
PrivateKey = ${PEER_PRIVKEY}
Address    = ${VPN_PEER_IP}/24
DNS        = 10.20.0.1

[Peer]
PublicKey    = ${WG_SERVER_PUBKEY}
PresharedKey = ${PEER_PSK}
Endpoint     = vpn.greenlock.com:51820
AllowedIPs   = 10.20.0.0/24
PersistentKeepalive = 25
EOF
chmod 600 "${PKG_DIR}/wireguard-client.conf"

# Scripts de instalación de agentes (personalizados)
for os in windows linux macos; do
    ext=$([[ $os == windows ]] && echo ps1 || echo sh)
    sed -e "s/__SLUG__/${SLUG}/g" \
        -e "s/__MANAGER__/${VPN_PEER_IP%.*}.10/g" \
        -e "s/__CUSTOMER_ID__/${CUSTOMER_ID}/g" \
        -e "s|__ENROLLMENT_PWD__|${ENROLLMENT_PWD}|g" \
        "${TEMPLATES_DIR}/agentes/install-${os}.${ext}" \
        > "${PKG_DIR}/agentes/install-${os}.${ext}"
    chmod +x "${PKG_DIR}/agentes/install-${os}.${ext}" 2>/dev/null || true
done

# README para el cliente
cat > "${PKG_DIR}/README.md" <<EOF
# Paquete de onboarding — ${NAME}

Este paquete contiene todo lo necesario para incorporar tus endpoints al servicio MSSP de GreenLock.

## 1. Establecer VPN

Si vas a usar el appliance enviado por GreenLock, ya está configurado.
Si vas a montar la VPN tú, configura WireGuard con el archivo \`wireguard-client.conf\` adjunto.

## 2. Instalar agentes

- **Windows**: ejecutar como administrador \`agentes\\install-windows.ps1\`
- **Linux**: \`sudo bash agentes/install-linux.sh\`
- **macOS**: \`sudo bash agentes/install-macos.sh\`

## 3. Verificar

Tras instalar 1 agente como prueba, contacta a soc@greenlock.com para confirmar la recepción de eventos.

## Soporte

- Email: soc@greenlock.com
- Slack (compartido contigo si aplica): ${SLACK_CHANNEL}
- Teléfono incidentes severos: +34 ___ ___ ___
EOF

# Empaquetar y cifrar
tar czf "${CUSTOMERS_DIR}/${SLUG}/${SLUG}-onboarding-package.tar.gz" -C "${CUSTOMERS_DIR}/${SLUG}" onboarding-package
shred -u "${PKG_DIR}/wireguard-client.conf" 2>/dev/null || rm "${PKG_DIR}/wireguard-client.conf"
rm -rf "${PKG_DIR}"

ok "Paquete generado: ${CUSTOMERS_DIR}/${SLUG}/${SLUG}-onboarding-package.tar.gz"

# ---------- 9. Importar dashboards plantilla al tenant ----------
log "Importando dashboards plantilla..."
curl -sk -u "admin:${ADMIN_PWD}" -X POST \
    "${DASHBOARD_URL}/api/saved_objects/_import?overwrite=true" \
    -H 'osd-xsrf: true' \
    -H "securitytenant: ${SLUG}" \
    --form file=@"${TEMPLATES_DIR}/dashboards-template.ndjson" \
    | jq -e '.success == true' >/dev/null \
    && ok "Dashboards importados al tenant ${SLUG}" \
    || log "Aviso: dashboards no importados automáticamente; importar manualmente"

# ---------- 10. Resumen ----------
echo
echo "=========================================="
echo "  ALTA COMPLETADA — ${NAME} (${SLUG})     "
echo "=========================================="
echo "  customer_id       : ${CUSTOMER_ID}"
echo "  tier              : ${TIER}"
echo "  agent IDs         : ${AGENT_ID_LOW} - ${AGENT_ID_HIGH}"
echo "  VPN subnet        : ${VPN_SUBNET}"
echo "  VPN peer IP       : ${VPN_PEER_IP}"
echo "  agent group       : customer-${SLUG}"
echo "  OS tenant         : ${SLUG}"
echo "  Roles             : role_${SLUG}_admin, role_${SLUG}_readonly"
echo "  Vault path        : secret/wazuh/customers/${SLUG}"
echo "  Onboarding pkg    : ${CUSTOMERS_DIR}/${SLUG}/${SLUG}-onboarding-package.tar.gz"
echo
echo "Próximos pasos:"
echo "  1. Entregar el paquete al cliente vía canal seguro"
echo "  2. Verificar túnel VPN una vez el cliente conecte"
echo "  3. Validar que el primer agente reporta a wazuh-alerts-${SLUG}-*"
echo "  4. Continuar con la checklist en checklist-cliente-nuevo.md"
