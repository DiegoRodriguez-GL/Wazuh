# Fase 5 — Post-instalación: scaffolding multi-tenant

> Una vez instalados manager, indexer y dashboard, antes del primer cliente debemos preparar todo el armazón multi-tenant: roles globales, plantillas, ISM policies, integración Vault, repositorio de scripts.

Esto se hace **una sola vez** al montar la plataforma. Cada cliente posterior solo "instancia" estas plantillas.

---

## 1. Cargar la política ISM global de retención

Aplicar la política definida en [`../04-operacion/ism-policies.json`](../04-operacion/ism-policies.json):

```bash
ADMIN_PWD=$(vault kv get -field=password secret/wazuh/indexer/admin)

curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://10.20.0.20:9200/_plugins/_ism/policies/wazuh-alerts-policy" \
  -H 'Content-Type: application/json' \
  -d @../04-operacion/ism-policies.json
```

Verificar:

```bash
curl -k -u "admin:${ADMIN_PWD}" \
  "https://10.20.0.20:9200/_plugins/_ism/policies/wazuh-alerts-policy?pretty"
```

---

## 2. Crear pipeline de routing por cliente

```bash
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://10.20.0.20:9200/_ingest/pipeline/route-by-customer" \
  -H 'Content-Type: application/json' -d '{
  "description": "Route alerts to per-customer index based on agent.labels.customer",
  "processors": [
    {
      "set": {
        "field": "_index",
        "value": "wazuh-alerts-{{agent.labels.customer}}-{{_ingest.timestamp}}",
        "if": "ctx?.agent?.labels?.customer != null && ctx?.agent?.labels?.customer != \"\"",
        "ignore_failure": false
      }
    },
    {
      "set": {
        "field": "_index",
        "value": "wazuh-alerts-_orphan-{{_ingest.timestamp}}",
        "if": "ctx?.agent?.labels?.customer == null || ctx?.agent?.labels?.customer == \"\"",
        "ignore_failure": false
      }
    },
    {
      "date_index_name": {
        "field": "@timestamp",
        "index_name_prefix": "",
        "date_rounding": "d",
        "date_formats": ["UNIX_MS","ISO8601","yyyy-MM-dd'T'HH:mm:ss.SSSZ"]
      }
    }
  ]
}'
```

---

## 3. Configurar Filebeat del manager para usar el pipeline

En cada manager, en `/etc/filebeat/filebeat.yml`:

```yaml
output.elasticsearch:
  hosts: [...]
  pipeline: "route-by-customer"
  ...
```

Reiniciar Filebeat:

```bash
sudo systemctl restart filebeat
```

---

## 4. Crear template global para índices de cliente

```bash
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://10.20.0.20:9200/_index_template/wazuh-alerts-customer-template" \
  -H 'Content-Type: application/json' -d '{
  "index_patterns": ["wazuh-alerts-*-*"],
  "priority": 100,
  "template": {
    "settings": {
      "number_of_shards": 1,
      "number_of_replicas": 1,
      "plugins.index_state_management.policy_id": "wazuh-alerts-policy",
      "refresh_interval": "5s",
      "codec": "best_compression"
    }
  }
}'
```

> Esto se aplica automáticamente cuando se crea un índice nuevo `wazuh-alerts-acme-2026.04.27`.

---

## 5. Roles globales para el SOC interno

```bash
# Rol L1 — solo lectura sobre todos los clientes
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://10.20.0.20:9200/_plugins/_security/api/roles/role_soc_l1" \
  -H 'Content-Type: application/json' -d '{
  "cluster_permissions": ["cluster_composite_ops_ro"],
  "index_permissions": [{
    "index_patterns": ["wazuh-*"],
    "allowed_actions": ["read", "indices:data/read/*"]
  }],
  "tenant_permissions": [{
    "tenant_patterns": ["*"],
    "allowed_actions": ["kibana_all_read"]
  }]
}'

# Rol L2 — lectura/escritura, gestión de casos
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://10.20.0.20:9200/_plugins/_security/api/roles/role_soc_l2" \
  -H 'Content-Type: application/json' -d '{
  "cluster_permissions": ["cluster_composite_ops"],
  "index_permissions": [{
    "index_patterns": ["wazuh-*"],
    "allowed_actions": ["read", "write", "delete", "indices:*"]
  }],
  "tenant_permissions": [{
    "tenant_patterns": ["*"],
    "allowed_actions": ["kibana_all_write"]
  }]
}'

# Rol Detection Eng — todos los permisos sobre reglas y configuraciones
# (se gestiona vía Wazuh API, no Indexer; añadir rol equivalente en API)
```

---

## 6. Roles internos en la Wazuh API (server-side)

Crear roles equivalentes para que la API de Wazuh respete los mismos límites:

```bash
API_PWD=$(vault kv get -field=password secret/wazuh/api/wazuh)
TOKEN=$(curl -sk -u "wazuh:${API_PWD}" -X POST "https://wzm-master:55000/security/user/authenticate" | jq -r .data.token)

curl -sk -H "Authorization: Bearer $TOKEN" -X POST \
  "https://wzm-master:55000/security/roles" \
  -d '{"name": "soc_l1"}'

curl -sk -H "Authorization: Bearer $TOKEN" -X POST \
  "https://wzm-master:55000/security/policies" \
  -d '{
    "name": "policy_read_all",
    "policy": {
      "actions": ["agent:read","group:read","manager:read","cluster:read","rules:read","decoders:read"],
      "resources": ["*:*:*"],
      "effect": "allow"
    }
  }'

# Asociar policy ↔ role (anotar role_id y policy_id)
curl -sk -H "Authorization: Bearer $TOKEN" -X POST \
  "https://wzm-master:55000/security/roles/<role_id>/policies?policy_ids=<policy_id>"
```

Repetir para `soc_l2`, `detection_eng`, etc.

---

## 7. Plantilla de dashboards pre-construidos

Crear un tenant `_template_customer` con dashboards modelo:
- Vista general (eventos, alertas, top hosts).
- Mapa MITRE ATT&CK.
- Compliance (ENS, PCI, ISO).
- FIM activity.
- Vulnerabilidades.

Exportar via Saved Objects API:

```bash
curl -k -u "admin:${ADMIN_PWD}" -X POST \
  "https://10.20.0.30:5601/api/saved_objects/_export" \
  -H 'osd-xsrf: true' -H 'Content-Type: application/json' -H 'securitytenant: _template_customer' \
  -d '{"type":["dashboard","visualization","index-pattern","search"]}' \
  > /opt/greenlock/templates/dashboards-template.ndjson
```

Cuando llegue un cliente, su tenant clona estos dashboards (script de onboarding lo hace).

---

## 8. Sistema de gestión de plantillas de cliente

Estructurar en disco:

```
/opt/greenlock/
├── templates/
│   ├── agent.conf.j2                 # plantilla agent.conf
│   ├── customer-rules.xml.j2         # plantilla reglas custom
│   ├── opensearch-role.json.j2       # plantilla rol OpenSearch
│   ├── opensearch-tenant.json.j2     # plantilla tenant
│   ├── wazuh-api-role.json.j2        # plantilla rol API
│   ├── wireguard-peer.conf.j2        # plantilla WG peer
│   ├── dashboards-template.ndjson    # objetos saved
│   └── slack-channel.json.j2         # creación canal Slack via API
├── scripts/
│   ├── crear-tenant-cliente.sh       # script maestro
│   ├── crear-agente.sh
│   ├── borrar-tenant-cliente.sh      # offboarding
│   └── helpers.sh
└── customers/
    └── <slug>/                       # data por cliente (configs generadas)
```

Plantillas y scripts se versionan en repo Git **privado**.

---

## 9. Integración con Vault para secretos

Estructura de paths en Vault:

```
secret/wazuh/
├── indexer/
│   ├── admin                 # password admin
│   ├── kibanaserver
│   └── filebeat
├── api/
│   ├── wazuh
│   ├── wazuh-wui
│   └── automation
├── manager/
│   └── cluster_key
├── enrollment/
│   ├── acme                  # secretos por cliente
│   ├── globex
│   └── ...
└── wireguard/
    ├── server-private
    ├── peers/
    │   ├── acme/private
    │   ├── acme/public
    │   ├── globex/private
    │   └── ...
```

Política Vault para automatización:

```hcl
# policy: wazuh-automation
path "secret/data/wazuh/*" {
  capabilities = ["read", "list"]
}
path "secret/data/wazuh/enrollment/*" {
  capabilities = ["create", "update", "read", "list"]
}
path "secret/data/wazuh/wireguard/peers/*" {
  capabilities = ["create", "update", "read"]
}
```

---

## 10. Sentinel — alerta interna sobre eventos huérfanos

Crear regla custom en el manager `/var/ossec/etc/rules/local_rules.xml`:

```xml
<group name="greenlock_internal,">
  <rule id="900100" level="12">
    <decoded_as>json</decoded_as>
    <field name="agent.labels.customer" type="empty">^.*$</field>
    <description>GREENLOCK INTERNAL: agente sin label customer detectado, agent_id=$(agent.id)</description>
    <group>greenlock_orphan_agent,</group>
  </rule>
</group>
```

Esta regla genera alerta crítica que llega al canal SOC interno (no al cliente). Indica que algo falló en el onboarding o que un agente fue removido del grupo.

Adicionalmente, Watcher/cron diario que cuente documentos en `wazuh-alerts-_orphan-*` y avise si > 0.

---

## 11. Dashboards internos del SOC

Tenant `_soc_internal` con dashboards de:
- Salud de la plataforma (CPU/RAM/disco de todos los nodos vía Prometheus).
- Estado del cluster (managers, indexer).
- Lag de Filebeat hacia Indexer.
- Agentes desconectados por cliente.
- Audit log del Indexer (quién accede a qué).
- Capacity planning (uso de disco, EPS por cliente).

---

## 12. Validación post-multitenant

Ejecutar el script de aislamiento (ver [`../06-pruebas-validacion/plan-pruebas.md`](../06-pruebas-validacion/plan-pruebas.md)):

```bash
cd /opt/greenlock/scripts
sudo bash test-aislamiento.sh
```

El script crea 2 tenants ficticios (`_test_a`, `_test_b`), genera tráfico simulado, verifica que un usuario del tenant A no puede ver datos del tenant B, y limpia.

---

## Checklist final de scaffolding

- [ ] ISM policy `wazuh-alerts-policy` cargada
- [ ] Pipeline `route-by-customer` activo
- [ ] Filebeat de los 3 managers usa el pipeline
- [ ] Template `wazuh-alerts-customer-template` creado
- [ ] Roles `role_soc_l1`, `role_soc_l2` creados
- [ ] Roles equivalentes en Wazuh API
- [ ] Plantillas en `/opt/greenlock/templates/` versionadas en Git
- [ ] Scripts `crear-tenant-cliente.sh` y `borrar-tenant-cliente.sh` validados con tenant ficticio
- [ ] Integración Vault funcionando
- [ ] Regla orphan agent activa y testeada
- [ ] Dashboards internos SOC visibles
- [ ] Test de aislamiento ejecutado correctamente

✅ Continuar a [`06-hardening.md`](06-hardening.md).
