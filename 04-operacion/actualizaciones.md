# Actualizaciones (parches y upgrades)

---

## 1. Tipos de actualización

| Tipo | Ejemplo | Frecuencia | Procedimiento |
|---|---|---|---|
| **Patches SO** | Ubuntu kernel CVE | Mensual (3er martes) | Unattended-upgrades + reboot programado |
| **Patches Wazuh menor** | 4.14.5 → 4.14.6 | Cada release menor (~mensual) | Pre-prod → prod |
| **Major Wazuh** | 4.14 → 4.15 | Trimestral aprox. | Cambio mayor — RFC + ventana extendida |
| **Major upgrade** | 4.x → 5.x | Cuando proceda | Proyecto formal |
| **Hotfix CVE crítica** | CVSS ≥ 9.0 | Inmediato (<48h) | Skip pre-prod, aplicar con rollback listo |

---

## 2. Calendario por defecto

- **3er martes de cada mes 21:00-23:00 CET**: ventana de mantenimiento mensual.
- **Avisar a clientes con 7 días de antelación** vía email + dashboard banner.
- **Excluir** clientes en período de crisis declarada (incidente activo).

---

## 3. Pre-requisitos antes de cada actualización

- [ ] Snapshot fresh del Indexer (<6h)
- [ ] Backup de configs de Manager (<6h)
- [ ] Backup Vault (<24h)
- [ ] Estado del cluster: `green`
- [ ] Sin alertas críticas activas en SOC interno
- [ ] Comunicación enviada a clientes
- [ ] Plan de rollback documentado y validado

---

## 4. Orden de actualización en cluster Wazuh

**Crítico**: TODOS los componentes deben acabar en la misma versión exacta.

Orden recomendado por Wazuh:

1. **Wazuh Indexer** (primero)
2. **Wazuh Manager**
3. **Wazuh Dashboard**
4. **Wazuh Agents** (último, cliente a cliente)

Dentro de cada cluster, **uno a uno** (rolling), nunca todos a la vez.

---

## 5. Procedimiento — Indexer rolling

```bash
# Por nodo: wzi-1, luego wzi-2, luego wzi-3
NODE=wzi-1

# 1. Marcar el nodo como excluido del shard allocation (si solo se va a parar brevemente,
#    NO movemos shards; si tarda más, sí)
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://wzi-1:9200/_cluster/settings" \
  -H 'Content-Type: application/json' \
  -d '{"persistent":{"cluster.routing.allocation.exclude._name":"'$NODE'"}}'

# 2. Esperar a que se vacíe (si elegimos ese path)
curl -k -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cat/shards?v" | grep $NODE

# 3. Detener
ssh $NODE 'systemctl stop wazuh-indexer'

# 4. Actualizar
ssh $NODE 'apt-get update && apt-get install -y wazuh-indexer=4.14.6-1'

# 5. Arrancar
ssh $NODE 'systemctl start wazuh-indexer'

# 6. Esperar a que se una al cluster (sleep 60-180s)
curl -k -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cat/nodes?v"

# 7. Quitar exclusión
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://wzi-1:9200/_cluster/settings" \
  -H 'Content-Type: application/json' \
  -d '{"persistent":{"cluster.routing.allocation.exclude._name":null}}'

# 8. Validar health green antes de pasar al siguiente nodo
curl -k -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cluster/health?wait_for_status=green&timeout=30s"
```

Repetir para `wzi-2` y `wzi-3`.

---

## 6. Procedimiento — Manager rolling

```bash
# Empezar por workers, terminar por master

NODE=wzm-worker-1

# 1. Detener
ssh $NODE 'systemctl stop wazuh-manager filebeat'

# 2. Upgrade
ssh $NODE 'apt-get install -y wazuh-manager=4.14.6-1 filebeat'

# 3. Arrancar
ssh $NODE 'systemctl start wazuh-manager filebeat'

# 4. Esperar registro al cluster
ssh wzm-master '/var/ossec/bin/cluster_control -l'

# 5. Validar agentes reportando
ssh $NODE 'tail -f /var/ossec/logs/ossec.log'  # Ctrl+C tras ver "Connected" de varios agentes
```

---

## 7. Procedimiento — Dashboard

```bash
# wzd-1 primero (el LB redirige a wzd-2 mientras tanto)
ssh wzd-1 'systemctl stop wazuh-dashboard'
ssh wzd-1 'apt-get install -y wazuh-dashboard=4.14.6-1'
ssh wzd-1 'systemctl start wazuh-dashboard'

# Esperar 60s y validar acceso por el LB
curl -k https://dashboard.gl.lan/api/status

# wzd-2
# (idem)
```

---

## 8. Procedimiento — Agents

> Los agentes pueden estar en versiones N-1 respecto al manager temporalmente. Wazuh garantiza compatibilidad de un release menor de diferencia.

Estrategia recomendada:

1. **Lote piloto**: actualizar 5% de los agentes de un cliente piloto interno.
2. **Esperar 48h** monitorizando errores.
3. **Lote por tier**:
   - Bronze: 25% el día siguiente, resto en 1 semana.
   - Silver: 10% el día siguiente, resto en 2 semanas.
   - Gold: requiere RFC firmado por cliente, ventana específica.

### Despliegue masivo de agentes

- **Windows**: actualizar el MSI en GPO/Intune. Forzar reboot opcional.
- **Linux**: Ansible playbook `roles/wazuh-agent` con vars del cliente.
- **macOS**: Munki/JAMF policy.

---

## 9. Rollback

### Indexer

Restaurar desde snapshot pre-upgrade:

1. Detener el cluster (`systemctl stop wazuh-indexer` en los 3).
2. Reinstalar versión anterior.
3. Restaurar snapshot pre-upgrade.

> Esto solo es posible si no han llegado eventos nuevos durante el upgrade. Para cluster con tráfico, prefer rollback "forward fix" (instalar el siguiente patch).

### Manager

Reinstalar paquete anterior:

```bash
apt-get install -y --allow-downgrades wazuh-manager=4.14.5-1
```

Restaurar `/var/ossec/etc/` desde backup pre-upgrade.

---

## 10. Seguimiento de CVEs

- **Suscripción**: `wazuh-announcements@googlegroups.com`, NVD feeds, OSV.
- **Watch list**: paquetes a vigilar — `wazuh-*`, `opensearch`, `filebeat`, kernel, openssl.
- **Severity gate**:
  - CVSS ≥ 9.0 → patching de emergencia <48h
  - CVSS 7.0–8.9 → patch en próximo ciclo (<2 semanas)
  - CVSS <7.0 → ciclo mensual normal

Lista de chequeo de CVE: `04-operacion/cve-watchlist.md` (mantener al día).

---

## 11. Validación post-upgrade

Tras cada actualización, ejecutar (idealmente automatizado en CI):

```bash
# Versión homogénea
ssh wzm-master '/var/ossec/bin/wazuh-control info' | grep VERSION
ssh wzi-1 'curl -sk -u "admin:${ADMIN_PWD}" https://localhost:9200 | jq .version.number'
ssh wzd-1 'cat /usr/share/wazuh-dashboard/VERSION'

# Cluster health
curl -sk -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cluster/health" | jq .status

# Filebeat enviando
ssh wzm-master 'filebeat test output'

# Sin errores en logs
ssh wzm-master 'grep -iE "error|fatal" /var/ossec/logs/ossec.log | tail -20'
ssh wzi-1 'grep -iE "error|exception" /var/log/wazuh-indexer/wazuh-cluster.log | tail -20'

# Agentes reportando (debe ser similar al pre-upgrade)
curl -sk -H "Authorization: Bearer $TOKEN" "${WAZUH_API}/agents/summary/status" | jq
```

Documentar resultados en `04-operacion/upgrade-history/YYYY-MM-DD.md`.
