# Plan de pruebas y validación pre-producción

> **Política**: la plataforma NO se abre comercialmente hasta que todas las pruebas de este documento pasen en verde, documentadas y firmadas por el responsable técnico.

---

## 1. Categorías de prueba

| Categoría | Objetivo | Frecuencia |
|---|---|---|
| **Funcionales** | Cada componente hace su trabajo | Tras instalación y tras cada upgrade |
| **Aislamiento multi-tenant** | Un cliente no ve a otro | Tras instalación y tras cada cliente nuevo |
| **Resiliencia / HA** | La plataforma sobrevive a caídas | Tras instalación y trimestral |
| **Backup / Restore** | Los snapshots restauran | Mensual |
| **Seguridad** | Hardening efectivo | Trimestral + tras cambios mayores |
| **Rendimiento / capacidad** | Cumple los SLA proyectados | Pre-prod y al añadir cliente Gold |
| **End-to-end de cliente** | Flujo completo de alerta funciona | Tras cada onboarding |

---

## 2. Pruebas funcionales

### 2.1 Cluster Manager

```bash
# 3 nodos visibles
ssh wzm-master '/var/ossec/bin/cluster_control -l'
# Esperado: 3 nodos "connected"

# Sincronización funciona
echo "test-sync-$(date)" | ssh wzm-master 'cat > /var/ossec/etc/shared/all-customers/test.txt'
sleep 30
ssh wzm-worker-1 'cat /var/ossec/etc/shared/all-customers/test.txt'
# Esperado: mismo contenido

# Limpiar
ssh wzm-master 'rm /var/ossec/etc/shared/all-customers/test.txt'
```

### 2.2 Cluster Indexer

```bash
ADMIN_PWD=$(vault kv get -field=password secret/wazuh/indexer/admin)

# Health green
curl -sk -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cluster/health" | jq '.status'
# Esperado: "green"

# 3 nodos
curl -sk -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cat/nodes?v"

# Escritura distribuida
curl -sk -u "admin:${ADMIN_PWD}" -X PUT \
  "https://wzi-1:9200/test-write" \
  -H 'Content-Type: application/json' \
  -d '{"settings":{"number_of_shards":3,"number_of_replicas":1}}'

curl -sk -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cat/shards/test-write?v"
# Esperado: shards distribuidos en los 3 nodos

curl -sk -u "admin:${ADMIN_PWD}" -X DELETE "https://wzi-1:9200/test-write"
```

### 2.3 Filebeat → Indexer

```bash
ssh wzm-master 'filebeat test output'
# Esperado: connection successful

# Generar alerta sintética
ssh wzm-master 'echo "Apr 27 10:00:00 testhost sshd[1234]: Failed password for invalid user test from 1.2.3.4 port 22 ssh2" >> /var/log/auth.log'
sleep 10
curl -sk -u "admin:${ADMIN_PWD}" \
  "https://wzi-1:9200/wazuh-alerts-*/_search?q=data.srcip:1.2.3.4&size=1" | jq '.hits.total.value'
# Esperado: > 0
```

### 2.4 Dashboard

- [ ] `https://dashboard.gl.lan` carga
- [ ] Login con usuario admin OK
- [ ] App Wazuh visible y conecta al manager
- [ ] Tenants visibles en menú de usuario
- [ ] Dev tools del Indexer accesible

### 2.5 Wazuh API

```bash
API_PWD=$(vault kv get -field=password secret/wazuh/api/wazuh)
TOKEN=$(curl -sk -u "wazuh:${API_PWD}" -X POST "https://wzm-master:55000/security/user/authenticate" | jq -r .data.token)

curl -sk -H "Authorization: Bearer $TOKEN" "https://wzm-master:55000/manager/info" | jq .data
# Esperado: info del manager
```

---

## 3. Pruebas de aislamiento multi-tenant (críticas)

> Estas pruebas se ejecutan **antes de abrir comercialmente** y **tras cada onboarding**.

### 3.1 Setup de prueba

Crear 2 tenants ficticios:

```bash
sudo /opt/greenlock/scripts/crear-tenant-cliente.sh \
  --slug _test_alfa --name "TEST ALFA" --tier silver \
  --primary-contact test@greenlock.com --slack-channel '#test' --vpn-mode appliance

sudo /opt/greenlock/scripts/crear-tenant-cliente.sh \
  --slug _test_beta --name "TEST BETA" --tier silver \
  --primary-contact test@greenlock.com --slack-channel '#test' --vpn-mode appliance
```

Generar tráfico simulado en cada uno (script aparte que inyecta eventos JSON con labels distintos):

```bash
sudo /opt/greenlock/scripts/test-inject-events.sh _test_alfa 1000
sudo /opt/greenlock/scripts/test-inject-events.sh _test_beta 1000
sleep 60
```

### 3.2 Pruebas

Crear un usuario para cada tenant:

```bash
# Usuario alfa, mapeado a role_alfa_readonly
curl -sk -u "admin:${ADMIN_PWD}" -X PUT \
  "https://wzi-1:9200/_plugins/_security/api/internalusers/test_alfa_user" \
  -H 'Content-Type: application/json' \
  -d '{"password":"test-pwd-alfa","backend_roles":[]}'

curl -sk -u "admin:${ADMIN_PWD}" -X PUT \
  "https://wzi-1:9200/_plugins/_security/api/rolesmapping/role__test_alfa_readonly" \
  -H 'Content-Type: application/json' \
  -d '{"users":["test_alfa_user"]}'
```

Pruebas (todas DEBEN PASAR):

```bash
TEST_PWD="test-pwd-alfa"

# 1. Usuario alfa SÍ ve sus alertas
RES=$(curl -sk -u "test_alfa_user:${TEST_PWD}" \
  "https://wzi-1:9200/wazuh-alerts-_test_alfa-*/_search?size=0" | jq '.hits.total.value')
[[ $RES -gt 0 ]] && echo "PASS: alfa ve sus datos ($RES eventos)" || echo "FAIL"

# 2. Usuario alfa NO debe ver alertas de beta
RES=$(curl -sk -u "test_alfa_user:${TEST_PWD}" \
  "https://wzi-1:9200/wazuh-alerts-_test_beta-*/_search?size=0" 2>&1 | jq -r '.error.type // .hits.total.value // "UNKNOWN"')
[[ "$RES" == "security_exception" ]] && echo "PASS: alfa NO ve datos de beta" || echo "FAIL: $RES"

# 3. Usuario alfa NO puede listar otros índices
curl -sk -u "test_alfa_user:${TEST_PWD}" \
  "https://wzi-1:9200/_cat/indices/wazuh-alerts-_test_beta-*?v" | grep -q "security_exception" && echo "PASS" || echo "FAIL"

# 4. Usuario alfa NO puede hacer wildcard ataque
curl -sk -u "test_alfa_user:${TEST_PWD}" \
  "https://wzi-1:9200/wazuh-alerts-*/_search?size=1" | jq '.hits.hits[0]._index' | grep -q "_test_alfa" && echo "PASS" || echo "FAIL: ve fuera de su tenant"

# 5. Usuario alfa NO puede acceder al tenant de beta en Dashboard
curl -sk -u "test_alfa_user:${TEST_PWD}" \
  -H "securitytenant: _test_beta" \
  "https://wzd-1:5601/api/saved_objects/_find?type=dashboard" | grep -q "Forbidden\|Unauthorized" && echo "PASS" || echo "FAIL"

# 6. Usuario alfa NO puede ver agentes de beta vía Wazuh API
TOKEN_ALFA=$(curl -sk -u "test_alfa_user:${TEST_PWD}" -X POST "https://wzm-master:55000/security/user/authenticate" | jq -r .data.token)
curl -sk -H "Authorization: Bearer $TOKEN_ALFA" \
  "https://wzm-master:55000/agents?group=customer-_test_beta" | jq '.data.affected_items | length' | grep -q "^0$" && echo "PASS" || echo "FAIL"
```

### 3.3 Limpieza

```bash
sudo /opt/greenlock/scripts/borrar-tenant-cliente.sh --slug _test_alfa --purge-data
sudo /opt/greenlock/scripts/borrar-tenant-cliente.sh --slug _test_beta --purge-data
```

**Si CUALQUIER prueba falla → escalar inmediatamente. NO abrir tenant de cliente real.**

---

## 4. Pruebas de resiliencia / HA

### 4.1 Caída de un Indexer

```bash
ssh wzi-2 'systemctl stop wazuh-indexer'

# Validar
curl -sk -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cluster/health" | jq .status
# Esperado: "yellow" (sigue sirviendo)

# Inyectar eventos: deben seguir indexándose
ssh wzm-master 'echo "$(date) test" >> /var/ossec/logs/alerts/alerts.log'

# Volver a arrancar
ssh wzi-2 'systemctl start wazuh-indexer'
sleep 60
curl -sk -u "admin:${ADMIN_PWD}" "https://wzi-1:9200/_cluster/health" | jq .status
# Esperado: "green"
```

### 4.2 Caída de un Worker Manager

```bash
ssh wzm-worker-1 'systemctl stop wazuh-manager'

# Agentes que apuntaban a wzm-worker-1 deben reconectar a wzm-worker-2
sleep 60
ssh wzm-worker-2 'tail -20 /var/ossec/logs/ossec.log' | grep "Started"

# Restaurar
ssh wzm-worker-1 'systemctl start wazuh-manager'
```

### 4.3 Caída del LB del dashboard

```bash
ssh lb-1 'systemctl stop haproxy'

# Acceso por LB secundario debe funcionar (si keepalived)
curl -sk https://dashboard.gl.lan/api/status

ssh lb-1 'systemctl start haproxy'
```

### 4.4 Pérdida de WireGuard concentrador 1

```bash
ssh vpn1 'systemctl stop wg-quick@wg0'

# Agente cliente debe reconectar a vpn2
# (validar viendo eventos del cliente seguir llegando)

ssh vpn1 'systemctl start wg-quick@wg0'
```

---

## 5. Pruebas de backup / restore

Procedimiento mensual obligatorio (ver [`../04-operacion/backup-restore.md`](../04-operacion/backup-restore.md) sección 8).

Resumen:
- [ ] Levantar VMs limpias
- [ ] Restaurar último snapshot
- [ ] Validar índices y búsquedas
- [ ] Documentar tiempo total y problemas

---

## 6. Pruebas de seguridad

### 6.1 Externos

- [ ] **Pentest externo anual** sobre superficie pública (VPN, dashboard si público).
- [ ] **Bug bounty** privado tras 6 meses de operación.

### 6.2 Internos

- [ ] **Red team trimestral**: simulación de compromiso de un agente cliente.
  - Con un agente comprometido, ¿puede llegar al manager? ¿al indexer?
  - ¿Puede inyectar eventos falsos en otro tenant?
  - ¿Puede ejecutar RCE vía algún mecanismo de Wazuh?
- [ ] **Verificación de hardening** con scripts CIS.
- [ ] **Análisis de logs de auditoría** mensual buscando patrones sospechosos.

### 6.3 Específicas Wazuh

- [ ] Comprobar que ningún endpoint público expone más que VPN.
- [ ] Cert pinning de los agentes (cuando esté disponible en futuras versiones).
- [ ] Validar que `client.keys` no se filtra por logs.

---

## 7. Pruebas de rendimiento

### 7.1 Antes de abrir comercialmente

Simular carga prevista (ver [`../01-arquitectura/dimensionado-hardware.md`](../01-arquitectura/dimensionado-hardware.md)):

```bash
# Tool: wazuh-bench (community) o ossec-tester
# Generar 2.000 EPS sostenido durante 1 hora

# Validar:
# - JVM heap < 80%
# - CPU < 70%
# - Sin lag en Filebeat
# - Sin pérdida de eventos
# - Latencia búsqueda dashboard < 3s
```

### 7.2 Tras añadir un cliente Gold

Repetir test con la nueva carga proyectada para validar headroom.

---

## 8. End-to-end por cliente (post-onboarding)

Cada nuevo cliente debe pasar:

```bash
SLUG=acme

# 1. Agente conectado
TOKEN=$(curl -sk -u "automation:${API_PWD}" -X POST "https://wzm-master:55000/security/user/authenticate" | jq -r .data.token)
curl -sk -H "Authorization: Bearer $TOKEN" \
  "https://wzm-master:55000/agents?group=customer-${SLUG}&status=active" | jq '.data.total_affected_items'
# Esperado: > 0

# 2. Eventos llegando al índice del cliente
sleep 300  # 5min
curl -sk -u "admin:${ADMIN_PWD}" \
  "https://wzi-1:9200/wazuh-alerts-${SLUG}-*/_search?size=0" | jq '.hits.total.value'
# Esperado: > 0

# 3. Provocar alerta sintética y verificar flujo SOAR
ssh agent-test-${SLUG} 'sudo bash -c "for i in {1..10}; do ssh root@8.8.8.8 -o ConnectTimeout=1 2>&1; done"'
sleep 60

# Verificar:
# a) Alerta en wazuh-alerts-${SLUG}
# b) Caso creado en TheHive (organización del cliente)
# c) Mensaje en Slack #soc-${SLUG}
# d) Email recibido en distribución del cliente

# 4. Verificar aislamiento (test simplificado del bloque 3)
# 5. Verificar dashboard del cliente accesible y filtrado correctamente
```

Cumplimentar el bloque "Validación post-onboarding" de [`../03-onboarding-cliente/checklist-cliente-nuevo.md`](../03-onboarding-cliente/checklist-cliente-nuevo.md).

---

## 9. Checklist de "Listo para producción"

Marcar SOLO cuando la prueba pasa documentada:

- [ ] **Funcionales**: cluster manager OK, indexer OK, dashboard OK, API OK, Filebeat OK
- [ ] **Aislamiento multi-tenant**: las 6 pruebas del bloque 3 PASAN
- [ ] **Resiliencia**: las 4 pruebas del bloque 4 PASAN
- [ ] **Backup**: snapshot reciente verificado, restore probado en pre-prod
- [ ] **Hardening**: CIS Level 1 aplicado, passwords default eliminadas, MFA en bastión
- [ ] **PKI**: emisión y rotación automática funcionando
- [ ] **Vault**: HA, backup, audit log
- [ ] **Monitorización propia**: Prometheus/Grafana scrapeando todos los nodos, alertas configuradas
- [ ] **SOAR**: workflow de prueba ejecuta correctamente con notificación a canal interno de prueba
- [ ] **Rendimiento**: simulación 2.000 EPS pasa sin pérdida
- [ ] **Documentación**: este repo completo y al día
- [ ] **Equipo**: SOC L1 y L2 entrenados, on-call schedule activo
- [ ] **Comercial**: contratos plantilla, DPA, anexos técnicos preparados
- [ ] **Pentest externo**: ejecutado, hallazgos críticos remediados
- [ ] **Tabletop exercise**: ejercicio de incidente realizado con el equipo

✅ Cuando TODO lo anterior está marcado y revisado por el responsable técnico → **OK para abrir comercialmente**.
