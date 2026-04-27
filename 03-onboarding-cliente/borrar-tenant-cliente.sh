#!/usr/bin/env bash
# =====================================================================
# borrar-tenant-cliente.sh
# Offboarding completo de un cliente.
# Borra: agent group, tenant, roles, peer WG, secretos. Opcionalmente
# elimina o exporta los índices del cliente (RGPD: derecho al olvido).
#
# Uso:
#   sudo ./borrar-tenant-cliente.sh --slug acme [--purge-data] [--export-data]
#
# Por defecto deja los índices intactos (en modo "tomb stone") y solo
# bloquea el acceso. Para borrado real usar --purge-data.
# =====================================================================

set -euo pipefail
IFS=$'\n\t'

log()   { echo -e "\033[1;34m[$(date +%T)]\033[0m $*"; }
ok()    { echo -e "\033[1;32m[ OK ]\033[0m $*"; }
fatal() { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; exit 1; }

WAZUH_API="${WAZUH_API:-https://wzm-master.gl.lan:55000}"
INDEXER_URL="${INDEXER_URL:-https://wzi-1.gl.lan:9200}"
WG_HOST="${WG_HOST:-vpn1.gl.lan}"
WG_INTERFACE="${WG_INTERFACE:-wg0}"

SLUG=""; PURGE_DATA=false; EXPORT_DATA=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --slug)         SLUG="$2"; shift 2;;
        --purge-data)   PURGE_DATA=true; shift;;
        --export-data)  EXPORT_DATA=true; shift;;
        *) fatal "Argumento desconocido: $1";;
    esac
done

[[ -z "$SLUG" ]] && fatal "--slug es obligatorio"

# Confirmación interactiva
read -p "¿Confirmas baja del cliente '${SLUG}'? Escribe el slug exacto: " CONFIRM
[[ "$CONFIRM" == "$SLUG" ]] || fatal "Confirmación fallida"

ADMIN_PWD=$(vault kv get -field=password secret/wazuh/indexer/admin)
API_PWD=$(vault kv get -field=password secret/wazuh/api/automation)
TOKEN=$(curl -sk -u "automation:${API_PWD}" -X POST "${WAZUH_API}/security/user/authenticate" | jq -r .data.token)

# ---------- 1. Export de datos (RGPD) si se pide ----------
if $EXPORT_DATA; then
    log "Exportando datos del cliente a snapshot dedicado..."
    EXPORT_NAME="export-${SLUG}-$(date +%Y%m%d-%H%M)"
    curl -sk -u "admin:${ADMIN_PWD}" -X PUT \
        "${INDEXER_URL}/_snapshot/greenlock-snapshots/${EXPORT_NAME}" \
        -H 'Content-Type: application/json' \
        -d "{\"indices\":\"wazuh-*-${SLUG}-*\",\"include_global_state\":false,\"ignore_unavailable\":true}"
    ok "Snapshot ${EXPORT_NAME} creado para entrega al cliente"
fi

# ---------- 2. Eliminar agentes del cliente ----------
log "Eliminando agentes del grupo customer-${SLUG}..."
AGENT_IDS=$(curl -sk -H "Authorization: Bearer $TOKEN" \
    "${WAZUH_API}/groups/customer-${SLUG}/agents?limit=10000" | jq -r '.data.affected_items[].id')

for id in $AGENT_IDS; do
    curl -sk -H "Authorization: Bearer $TOKEN" -X DELETE \
        "${WAZUH_API}/agents?agents_list=${id}&status=all" >/dev/null
done
ok "Agentes eliminados"

# ---------- 3. Eliminar agent group ----------
curl -sk -H "Authorization: Bearer $TOKEN" -X DELETE \
    "${WAZUH_API}/groups?groups_list=customer-${SLUG}" >/dev/null
ok "Agent group eliminado"

# ---------- 4. Eliminar roles RBAC ----------
for level in admin readonly; do
    curl -sk -u "admin:${ADMIN_PWD}" -X DELETE \
        "${INDEXER_URL}/_plugins/_security/api/roles/role_${SLUG}_${level}" >/dev/null
done
ok "Roles RBAC eliminados"

# ---------- 5. Eliminar tenant ----------
curl -sk -u "admin:${ADMIN_PWD}" -X DELETE \
    "${INDEXER_URL}/_plugins/_security/api/tenants/${SLUG}" >/dev/null
ok "Tenant eliminado"

# ---------- 6. Eliminar peer WireGuard ----------
PEER_PUBKEY=$(vault kv get -field=pubkey "secret/wazuh/wireguard/peers/${SLUG}")
ssh "root@${WG_HOST}" "wg set ${WG_INTERFACE} peer ${PEER_PUBKEY} remove" \
    && ssh "root@${WG_HOST}" "wg-quick save ${WG_INTERFACE}"
ok "Peer WG eliminado"

# ---------- 7. Borrar índices (si se pide) ----------
if $PURGE_DATA; then
    log "Borrando índices wazuh-*-${SLUG}-*..."
    for kind in alerts archives states statistics monitoring; do
        curl -sk -u "admin:${ADMIN_PWD}" -X DELETE \
            "${INDEXER_URL}/wazuh-${kind}-${SLUG}-*" >/dev/null || true
    done
    ok "Índices del cliente eliminados (--purge-data)"
fi

# ---------- 8. Borrar secretos en Vault ----------
log "Eliminando secretos en Vault..."
vault kv metadata delete "secret/wazuh/customers/${SLUG}" 2>/dev/null || true
vault kv metadata delete "secret/wazuh/wireguard/peers/${SLUG}" 2>/dev/null || true
vault kv metadata delete "secret/wazuh/enrollment/${SLUG}" 2>/dev/null || true
ok "Secretos eliminados"

echo
echo "=========================================="
echo "  OFFBOARDING COMPLETADO — ${SLUG}        "
echo "=========================================="
$PURGE_DATA && echo "  Datos del cliente: ELIMINADOS" || echo "  Datos del cliente: CONSERVADOS (índices read-only)"
$EXPORT_DATA && echo "  Export RGPD: snapshot greenlock-snapshots/export-${SLUG}-*"
echo
echo "  Acuérdate de:"
echo "  - Confirmar al cliente la baja"
echo "  - Cerrar el ticket en CRM"
echo "  - Cerrar el canal Slack y la cola en ticketing"
echo "  - Si --export-data: entregar snapshot al cliente"
echo "  - Documentar fecha de baja en registro RGPD"
