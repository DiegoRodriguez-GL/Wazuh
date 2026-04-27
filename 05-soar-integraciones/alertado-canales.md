# Canales de alertado por cliente

> Configuración de los distintos canales de notificación: Slack, email, ticketing, móvil. Todos parametrizados por cliente desde el script de onboarding.

---

## 1. Matriz de canales por severidad y tier

| Tier / Severidad | Slack canal cliente | Email | Ticketing | PagerDuty / Llamada |
|---|---|---|---|---|
| **Bronze** L<7 | — | — | — | — |
| **Bronze** L 7-11 | dashboard-only | — | — | — |
| **Bronze** L 12+ | — | sí | sí | — |
| **Silver** L<7 | — | — | — | — |
| **Silver** L 7-11 | sí | — | sí | — |
| **Silver** L 12-13 | sí | sí | sí | — |
| **Silver** L 14+ | sí | sí | sí | sí (fuera horario) |
| **Gold** L<7 | — | — | — | — |
| **Gold** L 7-11 | sí | — | sí | — |
| **Gold** L 12+ | sí | sí | sí | sí (24x7) |

---

## 2. Slack — configuración por cliente

### Crear canal por cliente

Vía API Slack (con bot del workspace de GreenLock):

```bash
curl -X POST https://slack.com/api/conversations.create \
  -H "Authorization: Bearer ${SLACK_BOT_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "{\"name\":\"soc-${SLUG}\",\"is_private\":true}"
```

### Invitar usuarios

- 2 analistas SOC L1 + 1 SOC L2 + AM del cliente.
- 1-3 usuarios del cliente (decisión cliente).

### Webhook por canal

Crear webhook entrante apuntando al canal y guardar la URL en Vault:

```bash
vault kv put secret/wazuh/customers/${SLUG}/slack \
  webhook_url="https://hooks.slack.com/services/..." \
  channel_id="C123456789"
```

### Plantilla de mensaje (Block Kit)

```json
{
  "blocks": [
    {
      "type": "header",
      "text": { "type": "plain_text", "text": "🚨 Alerta {{rule.level}} — {{rule.description}}" }
    },
    {
      "type": "section",
      "fields": [
        { "type": "mrkdwn", "text": "*Cliente:* {{customer}}" },
        { "type": "mrkdwn", "text": "*Severidad:* {{rule.level}}" },
        { "type": "mrkdwn", "text": "*Host:* `{{agent.name}}`" },
        { "type": "mrkdwn", "text": "*MITRE:* {{rule.mitre.id}}" }
      ]
    },
    {
      "type": "section",
      "text": { "type": "mrkdwn", "text": "*Detalle:*\n```{{json}}```" }
    },
    {
      "type": "actions",
      "elements": [
        { "type": "button", "text": { "type": "plain_text", "text": "Ver en TheHive" }, "url": "{{thehive_url}}" },
        { "type": "button", "text": { "type": "plain_text", "text": "Ver en Wazuh" }, "url": "{{wazuh_url}}" }
      ]
    }
  ]
}
```

---

## 3. Email — configuración

### SMTP

Servidor SMTP propio de GreenLock (postfix, mailcow, o servicio gestionado tipo SES/SendGrid).

Configurar en Shuffle como app SMTP con:
- Host: `smtp.greenlock.com`
- Auth: cuenta `soc-noreply@greenlock.com`
- TLS obligatorio

### Plantilla email (Markdown → HTML)

Asunto: `[GreenLock SOC] {{customer}} — {{rule.level}}: {{rule.description}}`

Cuerpo:

```markdown
Hola equipo de {{customer_name}},

Hemos detectado una alerta en vuestra infraestructura monitorizada por GreenLock SOC:

**Severidad:** {{rule.level}}
**Tipo:** {{rule.description}}
**Activo afectado:** {{agent.name}} ({{agent.ip}})
**Hora:** {{timestamp}}
**Cobertura MITRE:** {{rule.mitre.id}} ({{rule.mitre.tactic}})

**Detalles:**
{{rule.full_log}}

**Caso en TheHive:** {{thehive_url}}
**Estado:** {{case.status}}
**Asignado a:** {{case.assignee}}

---

Este es un correo automatizado del SOC de GreenLock. No respondas a este buzón.
Para escalar o pedir información: soc@greenlock.com / +34 ___ ___ ___
```

### Anti-spam

- Cada cliente debe **whitelistear** `soc-noreply@greenlock.com`.
- SPF, DKIM, DMARC configurados estrictos.

---

## 4. Ticketing

### Sistemas soportados

- **Jira Service Management** (anexo "ticketing-jira.md")
- **ServiceNow** (anexo "ticketing-servicenow.md")
- **Zammad** (open source, recomendado para GreenLock interno)

### Convención de cola

- Cola por cliente: `SOC-<SLUG>`.
- Tipos: `Alert`, `Incident`, `Investigation`, `Change Request`, `Service Request`.
- Severidad: mapping desde `rule.level` (ver tabla).

### Workflow Shuffle → ticketing

```
[crítico/alto detectado]
   ↓
[crear ticket en cola del cliente con severidad mapeada]
   ↓
[asociar al case TheHive vía external_id]
   ↓
[al cerrar caso TheHive → cerrar ticket]
```

---

## 5. PagerDuty / llamada automática

### PagerDuty (SOC interno)

- Service `greenlock-soc-oncall` con escalation policy:
  - Nivel 1: analista on-call (15 min)
  - Nivel 2: SOC manager (30 min)
  - Nivel 3: dirección técnica (1h)

- Workflows Shuffle disparan PD para alertas L≥14 fuera de horario laboral.

### Llamada automática (clientes Gold)

Twilio Voice / VoIP propio:

```python
# Pseudo-código en Shuffle
if customer.tier == "gold" and alert.level >= 14:
    twilio.make_call(
        to=customer.phone_oncall,
        twiml=f"<Response><Say>Alerta crítica en su entorno. "
              f"Severidad {alert.level}. Caso {case_id}. "
              f"Por favor revise su correo o canal Slack.</Say></Response>"
    )
```

---

## 6. Webhook genérico al cliente

Algunos clientes tienen sus propios sistemas (SIEM secundario, NOC interno, IDS propio). Para ellos:

- Cliente proporciona webhook + auth (bearer/HMAC).
- Shuffle envía el JSON de la alerta enriquecida.
- Configurar reintentos (3 con backoff).
- Si falla 3 veces → email al SOC L1 para investigar.

---

## 7. Tabla de configuración por cliente (en Vault)

```yaml
secret/wazuh/customers/acme/notifications:
  slack:
    enabled: true
    webhook_url: "https://hooks.slack.com/..."
    channel_id: "C123"
  email:
    enabled: true
    distribution: ["soc-acme@acme.com", "ti@acme.com"]
    template: "default-es"
  ticketing:
    enabled: true
    type: "jira"
    project_key: "SOCACME"
    api_url: "https://acme.atlassian.net"
    api_token_path: "secret/wazuh/customers/acme/jira_token"
  pagerduty:
    enabled: false
  phone_oncall:
    enabled: false   # solo gold
    number: "+34..."
  webhook:
    enabled: false
```

Cuando Shuffle ejecuta un workflow para `acme`, lee este YAML y enruta a los canales habilitados.

---

## 8. Anti-fatiga de alertas

- **Deduplicación**: misma alerta en ventana de 1h → sumar contador, no nuevo mensaje.
- **Suppression windows** programables (ej. mantenimiento del cliente).
- **Threshold rules**: solo alertar tras N ocurrencias en X minutos.
- **Calidad de la alerta**: cada alerta debe responder a "¿qué hago con esto?" — si no, eliminar/tunear.
- **Revisión mensual** de las 20 reglas más ruidosas → tuning con cliente.

---

## 9. Test de canales

Tras cada onboarding (y mensual de validación):

```bash
# Provocar una alerta de prueba sin generar caso
curl -k -u wazuh:$API_PWD -X PUT \
  "${WAZUH_API}/security/test/notification" \
  -d '{"customer":"acme","level":12,"description":"TEST de canal — ignorar"}'
```

(Este endpoint hay que implementarlo como custom integration que dispara el workflow Shuffle de prueba sin generar caso real.)

Validar:
- [ ] Llega Slack
- [ ] Llega email
- [ ] Aparece ticket
- [ ] PagerDuty (si aplica)
- [ ] Llamada (si aplica)

Documentar resultado en checklist del cliente.
