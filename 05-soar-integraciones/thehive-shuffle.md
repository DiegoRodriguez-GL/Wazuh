# Integración TheHive + Shuffle (SOAR)

> Stack SOAR open-source: **Shuffle** orquesta workflows, **TheHive** gestiona casos, **Cortex** enriquece IOCs. Permite respuesta automática y gestión profesional de incidentes por cliente.

---

## 1. Componentes y rol

| Componente | Versión recomendada | Rol |
|---|---|---|
| **Shuffle** | última stable | Workflows automáticos: enrichment, routing, notificación, respuesta |
| **TheHive** | 5.x | Case management con organizaciones por cliente |
| **Cortex** | 3.x | Engine de analyzers/responders (VirusTotal, AbuseIPDB, MISP, ...) |
| **Wazuh Manager** | 4.14.5 | Origen de alertas |

---

## 2. Despliegue Shuffle

```bash
# En 10.20.0.41
git clone https://github.com/Shuffle/Shuffle
cd Shuffle
docker-compose up -d
```

Acceso: `https://10.20.0.41:3443`. Crear org `GreenLock` y usuario admin.

### Configuración base

- **HTTPS** con cert de PKI interna.
- **Backup**: el volumen `/shuffle-files` y la base de datos van a MinIO diaria.
- **API key** de Shuffle guardada en Vault.

---

## 3. Despliegue TheHive 5

`docker-compose.yml` simplificado:

```yaml
version: "3"
services:
  cassandra:
    image: cassandra:4
    volumes: ["./cassandra-data:/var/lib/cassandra"]
  elasticsearch:
    image: elasticsearch:7.17.18
    environment:
      - discovery.type=single-node
      - xpack.security.enabled=false
    volumes: ["./es-data:/usr/share/elasticsearch/data"]
  thehive:
    image: strangebee/thehive:5.x
    depends_on: [cassandra, elasticsearch]
    ports: ["9000:9000"]
    volumes:
      - ./thehive/application.conf:/etc/thehive/application.conf
      - ./thehive-data:/opt/thp/thehive/files
  cortex:
    image: thehiveproject/cortex:3
    depends_on: [elasticsearch]
    ports: ["9001:9001"]
```

### Configuración multi-tenant en TheHive

TheHive 5 soporta **organizaciones**. Crear una por cliente:

```bash
# Vía API
curl -k -X POST https://thehive:9000/api/organisation \
  -H "Authorization: Bearer $TH_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"name":"acme","description":"ACME Corp tenant","taskRule":"existingOnly","observableRule":"existingOnly"}'
```

Crear usuarios del cliente (si tiene acceso al portal TheHive) en su organización.

---

## 4. Conectar Wazuh → Shuffle

### En el manager (todos los nodos)

`/var/ossec/etc/ossec.conf`:

```xml
<!-- Webhook genérico a Shuffle para alertas críticas -->
<integration>
  <name>custom-shuffle</name>
  <hook_url>https://shuffle.gl.lan:3443/api/v1/hooks/webhook_<UUID></hook_url>
  <level>10</level>
  <alert_format>json</alert_format>
  <api_key>greenlock-shuffle-token</api_key>
</integration>

<!-- Opcional: integración separada para alertas críticas (level >= 12) -->
<integration>
  <name>custom-shuffle-critical</name>
  <hook_url>https://shuffle.gl.lan:3443/api/v1/hooks/webhook_<UUID2></hook_url>
  <level>12</level>
  <alert_format>json</alert_format>
</integration>
```

Crear el script `custom-shuffle` en `/var/ossec/integrations/`:

```bash
#!/bin/sh
# /var/ossec/integrations/custom-shuffle
WPYTHON_BIN="framework/python/bin/python3"
SCRIPT_PATH_NAME="$0"
DIR_NAME="$(cd $(dirname ${SCRIPT_PATH_NAME}); pwd -P)"
SCRIPT_NAME="$(basename ${SCRIPT_PATH_NAME})"
PYTHON_SCRIPT="${DIR_NAME}/${SCRIPT_NAME}.py"
"${DIR_NAME}/${WPYTHON_BIN}" "${PYTHON_SCRIPT}" "$@"
```

```python
# /var/ossec/integrations/custom-shuffle.py
import json, sys, urllib.request, ssl

alert_file = sys.argv[1]
api_key    = sys.argv[2] if len(sys.argv) > 2 else ""
hook_url   = sys.argv[3]

with open(alert_file) as f:
    alert = json.load(f)

ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE  # cert PKI interna

req = urllib.request.Request(
    hook_url,
    data=json.dumps(alert).encode("utf-8"),
    headers={
        "Content-Type": "application/json",
        "Authorization": f"Bearer {api_key}"
    }
)
with urllib.request.urlopen(req, context=ctx, timeout=10) as r:
    pass
```

Permisos:

```bash
sudo chown root:wazuh /var/ossec/integrations/custom-shuffle*
sudo chmod 750 /var/ossec/integrations/custom-shuffle*
```

Reiniciar managers.

---

## 5. Workflows de Shuffle (recomendados)

### 5.1 Workflow `route-by-customer`

Recibe la alerta, lee `agent.labels.customer`, y la enruta al sub-workflow específico:

```
[Webhook trigger]
   ↓
[Get value: $alert.agent.labels.customer]
   ↓
[Switch on customer]
   ├── acme → execute "alert-acme"
   ├── globex → execute "alert-globex"
   └── default → execute "alert-default"
```

### 5.2 Workflow `alert-<slug>` (uno por cliente)

```
[Trigger] (recibe alerta del workflow padre)
   ↓
[Filter: rule.level]
   ├── < 7  → DROP (no acción)
   ├── 7-11 → workflow "low-severity"
   ├── 12-13 → workflow "high-severity"
   └── 14+ → workflow "critical-severity"
```

#### Workflow `low-severity`
- Crear ticket en cola del cliente (low priority).
- Notificar canal Slack del cliente con info compacta.

#### Workflow `high-severity`
- Crear caso en TheHive (org del cliente) con observables.
- Lanzar analyzer de Cortex (VirusTotal sobre IPs/hashes).
- Notificar Slack y email del cliente.
- Ticket de SOC L1 para triage.
- Esperar 30min: si no se actualiza → escalar L2.

#### Workflow `critical-severity`
- Todo lo de "high-severity" más:
  - PagerDuty al SOC on-call.
  - Llamada automática (Twilio) al contacto del cliente si tier Gold.
  - Si Active Response autorizado: ejecutar (firewall-drop, account-disable).

### 5.3 Workflow `enrichment-pipeline`

Para cada alerta con IPs/hashes:
- VirusTotal (puntuación malicious)
- AbuseIPDB (reputación IP)
- AlienVault OTX (pulses)
- MISP (matching IOCs)

Adjunta resultados al caso TheHive.

### 5.4 Workflow `auto-response-firewall-drop`

Solo si autorizado por contrato del cliente:
- Recibe IP maliciosa.
- Llama a `POST /active-response` de la Wazuh API con comando `firewall-drop`.
- Espera confirmación.
- Documenta acción en el caso TheHive.

---

## 6. Conectar Shuffle → TheHive

En Shuffle, configurar la app TheHive con:

- URL: `https://thehive.gl.lan:9000`
- API Key: del usuario `shuffle-bot` con rol "analyst" en la organización del cliente
- Por cada cliente: una API Key distinta, almacenada en Shuffle como secret.

Ejemplo de creación de caso desde un workflow:

```python
# Pseudo-código del nodo TheHive
title = f"[{alert.rule.level}] {alert.rule.description}"
description = f"Agente: {alert.agent.name} ({alert.agent.id})\n..."
severity = 1 if alert.rule.level < 10 else 2 if alert.rule.level < 13 else 3

th.create_case(
    title=title,
    description=description,
    severity=severity,
    organisation=alert.agent.labels.customer,
    tags=["wazuh", alert.rule.id, alert.agent.labels.tier],
    observables=[{"data": ip, "dataType": "ip"} for ip in extracted_ips]
)
```

---

## 7. Active Response controlado

### Política

- **NUNCA por defecto.** Solo si el cliente firma un anexo de autorización con la lista de respuestas permitidas.
- **Firewall-drop** y **host-deny** solo en hosts del propio cliente.
- **Disable-account** requiere autorización adicional por incidente.
- **Aislamiento de host** (cuarentena de red) solo en tier Gold con cláusula explícita.

### Implementación en Shuffle

Workflow recibe alerta crítica → comprueba en Vault si el cliente tiene `auto_response_authorized: true` para ese tipo de respuesta → si sí, ejecuta vía Wazuh API → si no, solo crea caso y deja al SOC decidir.

```python
# Pseudo-código
authorized = vault_get(f"secret/wazuh/customers/{slug}/auto_response/firewall_drop")
if authorized:
    wazuh_api.active_response(
        agent_id=alert.agent.id,
        command="firewall-drop",
        arguments=[malicious_ip]
    )
    th.add_log_to_case(case_id, f"Auto-response: bloqueado {malicious_ip}")
else:
    th.add_log_to_case(case_id, "Pendiente decisión SOC L2")
```

---

## 8. Notificaciones — canales por cliente

Cada cliente tiene definido en su entrada de Vault:

```yaml
slack_webhook: https://hooks.slack.com/services/T01/B02/xxx
email_distribution: soc-acme@acme.com
ticketing_endpoint: https://acme.itsm.com/api/incidents
phone_oncall: +34999111222   # solo Gold
```

Shuffle lee esta config dinámicamente al ejecutar el workflow del cliente.

### Plantilla de mensaje Slack

```
🚨 [Wazuh / ACME] *{{ rule.description }}*
Severidad: {{ rule.level }}
Host: `{{ agent.name }}` ({{ agent.id }})
MITRE: {{ rule.mitre.id }}
Origen: {{ data.srcip }}
[Ver caso en TheHive]({{ thehive_url }})
[Ver alerta en Wazuh]({{ wazuh_url }})
```

---

## 9. Plantillas TheHive — case templates por cliente

Crear plantillas de caso por tipo de incidente, con tareas estándar:

- "Phishing reportado" → tareas: extraer headers, comprobar URLs, buscar otros usuarios afectados, bloquear remitente.
- "Malware detectado" → tareas: aislar host, hash en Cortex, buscar lateral movement.
- "Acceso anómalo" → tareas: validar con usuario, revisar geolocalización, cambiar credenciales.
- "Vulnerabilidad crítica" → tareas: asignar a TI cliente, plazo según SLA.

Estas plantillas se importan tras crear cada organización de cliente.

---

## 10. Gestión del ciclo de vida de un caso

```
[Wazuh alert level >= 12]
   ↓
[Shuffle: enriquece + crea caso TheHive (status: New)]
   ↓
[SOC L1 toma el caso]
   → Status: Open
   → Triage inicial (15 min objetivo)
   ↓
[Si necesita escalar]
   → Status: Open + asignado a L2
   ↓
[Investigación / contención]
   → Tareas se completan
   ↓
[Resolución]
   → Status: Resolved + resolución en plantilla (TruePositive / FalsePositive / Indeterminate)
   ↓
[Comunicación al cliente]
   → Email automático al cerrar (en idioma del cliente)
   ↓
[Caso cerrado]
   → KPIs actualizados (MTTD/MTTR)
```

---

## 11. Métricas SOAR para reporting

- Casos creados / cerrados por cliente y mes
- Tiempo medio de respuesta por severidad
- % casos con auto-response ejecutada
- Top 10 IOCs detectados
- Cobertura MITRE ATT&CK detectada (matriz de heatmap)

Todas exportables a Grafana via la API de TheHive y como input al informe ejecutivo mensual.
