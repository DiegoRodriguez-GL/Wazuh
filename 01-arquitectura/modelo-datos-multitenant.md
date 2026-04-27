# Modelo de datos multi-tenant

## Principios

1. **Cada cliente es un tenant aislado.** Datos, dashboards, usuarios y permisos.
2. **El aislamiento se construye en capas** (defensa en profundidad): IDs, grupos, índices, RBAC, tenants.
3. **Lo que no es del cliente, no se ve.** Por defecto, un usuario de un cliente no puede ni siquiera *intuir* la existencia de otros tenants.
4. **El equipo SOC de GreenLock** ve todos los tenants (rol global). Pero las acciones quedan auditadas con el usuario real.

---

## Capas de aislamiento

### Capa 1 — Numeración de IDs de agente

Reservar un rango fijo por cliente. Permite identificar visualmente y filtrar fácilmente.

| Cliente | Slug | Rango IDs |
|---|---|---|
| Reservado SOC | `_soc` | 1-99 |
| ACME Corp | `acme` | 1000-1999 |
| Globex | `globex` | 2000-2999 |
| Initech | `initech` | 3000-3999 |
| ... | ... | XX000-XX999 |

Se gestiona vía **enrollment con ID forzado** (option `-i <id>` en agent-auth) o por reglas custom en authd. La asignación se mantiene en el script `crear-tenant-cliente.sh` y en una tabla en Vault.

### Capa 2 — Agent groups

Cada cliente recibe un agent group con su slug:
- `customer-acme`
- `customer-globex`
- ...

El group define:
- **Configuración compartida** (`/var/ossec/etc/shared/customer-acme/agent.conf`): qué módulos están activos, frecuencia FIM, listas de exclusión, servidores syslog del cliente, etc.
- **Reglas custom específicas** (en directorio dedicado, ver Capa 4).
- **Labels obligatorios** (Capa 3).

Plantilla `agent.conf` por cliente:

```xml
<agent_config>
  <labels>
    <label key="customer">acme</label>
    <label key="customer_id">1001</label>
    <label key="environment">production</label>
    <label key="tier">silver</label>
  </labels>

  <syscheck>
    <frequency>43200</frequency>
    <directories check_all="yes" realtime="yes">/etc,/usr/bin,/usr/sbin</directories>
    <directories check_all="yes" realtime="yes">/var/www</directories>
    <ignore>/etc/mtab</ignore>
    <ignore>/etc/random-seed</ignore>
  </syscheck>

  <wodle name="vulnerability-detector">
    <disabled>no</disabled>
    <interval>5m</interval>
  </wodle>

  <wodle name="cis-cat">
    <disabled>no</disabled>
    <timeout>1800</timeout>
    <interval>1d</interval>
  </wodle>

  <localfile>
    <log_format>syslog</log_format>
    <location>/var/log/auth.log</location>
  </localfile>
</agent_config>
```

### Capa 3 — Labels en cada alerta

Cada agente arrastra labels que el manager inyecta en cada alerta (`agent.labels.customer = "acme"`). Estos labels viajan al indexer y se usan para:

- **Routing a índice del cliente** vía pipeline en el indexer.
- **Filtrado en dashboards**.
- **Routing de alertas a canales** del cliente en Shuffle.

> ⚠️ **Limitación conocida**: los labels NO se pueden usar dentro de las propias reglas de Wazuh para hacer matching condicional (issue #3130 del repo wazuh). Para reglas específicas de cliente, usar Capa 4 (subdirectorios de reglas) o matchear por hostname/IP.

### Capa 4 — Reglas y decoders custom por cliente

Estructura en el manager:

```
/var/ossec/etc/
├── rules/
│   ├── 0010-rules-config.xml          # base (no tocar)
│   ├── local_rules.xml                # reglas comunes a todos los clientes
│   └── customers/
│       ├── acme/
│       │   ├── 100000-acme-baseline.xml
│       │   ├── 100100-acme-applications.xml
│       │   └── 100200-acme-tuning.xml
│       ├── globex/
│       │   └── ...
│       └── initech/
│           └── ...
└── decoders/
    └── customers/
        ├── acme/
        └── globex/
```

Las reglas custom de un cliente solo se disparan para sus agentes (matching por `agent.id`, `agent.group` o `hostname`). Ejemplo:

```xml
<group name="customer_acme,">
  <rule id="100100" level="10">
    <if_group>authentication_failed</if_group>
    <field name="agent.group">customer-acme</field>
    <description>ACME — fallos de autenticación contra LDAP corporativo</description>
    <group>acme_compliance,</group>
  </rule>
</group>
```

### Capa 5 — Índices separados en el Wazuh Indexer

**Patrón de nombres de índice por cliente:**

| Tipo | Patrón | Ejemplo |
|---|---|---|
| Alertas | `wazuh-alerts-<slug>-YYYY.MM.DD` | `wazuh-alerts-acme-2026.04.27` |
| Archives (todos los eventos) | `wazuh-archives-<slug>-YYYY.MM.DD` | `wazuh-archives-acme-2026.04.27` |
| Estados (vuln + monitoring) | `wazuh-states-<slug>-vulnerabilities-<id>` | `wazuh-states-acme-vulnerabilities-1001` |
| Statistics | `wazuh-statistics-<slug>-*` | `wazuh-statistics-acme-2026.04.27` |

**Routing vía pipeline en el indexer:**

```json
PUT _ingest/pipeline/route-by-customer
{
  "description": "Route alerts to per-customer index based on agent label",
  "processors": [
    {
      "set": {
        "field": "_index",
        "value": "wazuh-alerts-{{agent.labels.customer}}-{{date_year}}.{{date_month}}.{{date_day}}",
        "if": "ctx.agent?.labels?.customer != null"
      }
    },
    {
      "set": {
        "field": "_index",
        "value": "wazuh-alerts-_orphan-{{date_year}}.{{date_month}}.{{date_day}}",
        "if": "ctx.agent?.labels?.customer == null"
      }
    }
  ]
}
```

> El índice `_orphan-*` recoge eventos sin label customer → debe disparar alerta interna en SOC: hay un agente mal configurado.

**Templates de índice por cliente** (obligatorio, creados al onboarding):

```json
PUT _index_template/wazuh-alerts-acme
{
  "index_patterns": ["wazuh-alerts-acme-*"],
  "template": {
    "settings": {
      "number_of_shards": 1,
      "number_of_replicas": 1,
      "index.lifecycle.name": "wazuh-alerts-policy",
      "index.lifecycle.rollover_alias": "wazuh-alerts-acme"
    },
    "mappings": { ... heredado de wazuh template ... }
  }
}
```

### Capa 6 — RBAC y tenants en OpenSearch (Wazuh Indexer)

**Tenants** (espacios de configuración aislados en OpenSearch Dashboards):

```bash
# Crear tenant para ACME
curl -k -u admin:$ADMIN_PWD -X PUT \
  "https://wzi-1:9200/_plugins/_security/api/tenants/acme" \
  -H 'Content-Type: application/json' \
  -d '{"description": "Tenant aislado para ACME Corp"}'
```

**Roles RBAC:** dos roles por cliente:
- `role_acme_admin`: lectura/escritura sobre sus índices y tenant.
- `role_acme_readonly`: solo lectura, para usuarios del cliente que solo consultan.

```json
PUT _plugins/_security/api/roles/role_acme_readonly
{
  "cluster_permissions": [
    "cluster_composite_ops_ro"
  ],
  "index_permissions": [
    {
      "index_patterns": [
        "wazuh-alerts-acme-*",
        "wazuh-states-acme-*",
        "wazuh-archives-acme-*",
        "wazuh-statistics-acme-*"
      ],
      "allowed_actions": ["read", "indices:data/read/*"]
    }
  ],
  "tenant_permissions": [
    {
      "tenant_patterns": ["acme"],
      "allowed_actions": ["kibana_all_read"]
    }
  ]
}
```

**Mapeo de usuarios:**

```json
PUT _plugins/_security/api/rolesmapping/role_acme_readonly
{
  "users": ["acme.user1", "acme.user2"],
  "backend_roles": ["acme_users"]   // si usas SAML/LDAP grupos
}
```

### Capa 7 — Wazuh API RBAC (server-side)

La Wazuh API también tiene su propio RBAC. Crear roles equivalentes:

```bash
# Ejemplo: rol que solo permite ver/gestionar agentes del grupo customer-acme
POST /security/roles
{
  "name": "soc_acme_l1"
}

POST /security/policies
{
  "name": "policy_acme_agents",
  "policy": {
    "actions": ["agent:read", "group:read"],
    "resources": ["agent:group:customer-acme", "group:id:customer-acme"],
    "effect": "allow"
  }
}

POST /security/roles/<role_id>/policies
```

---

## Aislamiento del equipo SOC interno (GreenLock)

El SOC de GreenLock necesita ver TODOS los tenants. Pero también necesitamos **trazabilidad** de qué analista accede a qué cliente.

- **NO** dar a nadie el usuario `admin` directamente.
- Crear cuentas individuales (`alice@greenlock`, `bob@greenlock`) con rol `soc_global_l2`.
- Habilitar **auditoría** del Indexer:

```yaml
# /etc/wazuh-indexer/opensearch.yml
plugins.security.audit.type: internal_opensearch
plugins.security.audit.config.disabled_rest_categories: NONE
plugins.security.audit.config.disabled_transport_categories: NONE
```

- Cada acceso queda en `.opendistro_security_audit_log-*` que se exporta a un índice fuera del alcance del SOC habitual (revisado solo por DPO / responsable seguridad interna).

---

## Tabla maestra de clientes

Mantener en Vault o en repo Git **privado** una tabla maestra:

```yaml
customers:
  - slug: acme
    name: "ACME Corp"
    customer_id: 1001
    agent_id_range: [1000, 1999]
    vpn_subnet: 10.50.1.0/24
    tier: silver
    onboarded: 2026-05-15
    primary_contact: alice@acme.com
    enrollment_password_vault_path: secret/wazuh/enrollment/acme
    slack_channel: "#soc-acme"
    ticketing_queue: SOC-ACME

  - slug: globex
    name: "Globex Industries"
    customer_id: 1002
    agent_id_range: [2000, 2999]
    vpn_subnet: 10.50.2.0/24
    tier: gold
    ...
```

Esta tabla es la **fuente de verdad** para todo el aprovisionamiento automatizado. Los scripts de onboarding leen de aquí.

---

## Cómo evitar fugas entre tenants — checklist

- [ ] Templates de índice creados por cliente con patrón restrictivo
- [ ] Pipeline de routing por label `customer` configurado
- [ ] Alerta interna si llegan eventos al índice `_orphan-*`
- [ ] Rol RBAC del cliente con `index_patterns` solo de su slug
- [ ] Tenant OpenSearch creado y mapeado al rol
- [ ] Usuarios del cliente NO en el grupo `all_access`
- [ ] Wazuh API: rol con resources solo de su agent group
- [ ] Auditoría de OpenSearch habilitada
- [ ] Test post-creación: usuario del cliente no puede listar otros índices

El [`06-pruebas-validacion/plan-pruebas.md`](../06-pruebas-validacion/plan-pruebas.md) detalla cómo validar todo esto.
