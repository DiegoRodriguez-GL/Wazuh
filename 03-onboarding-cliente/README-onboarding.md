# Onboarding de un nuevo cliente

> Este directorio contiene **todo lo necesario para dar de alta un nuevo cliente en menos de un día laborable** una vez la plataforma está estabilizada.

---

## Vista de proceso

```
┌────────────────────────────────────────────────────────────────────────┐
│   T-7 días: Comercial cierra contrato + DPA firmado                    │
│      ↓                                                                  │
│   T-5 días: Reunión técnica con cliente (kickoff)                      │
│      ↓                                                                  │
│   T-3 días: Recepción de inventario de activos del cliente             │
│      ↓                                                                  │
│   T-1 día: GreenLock ejecuta crear-tenant-cliente.sh <slug>            │
│            (genera tenant, RBAC, índices, VPN peer, claves enrollment) │
│      ↓                                                                  │
│   Día 0: Despliegue de agentes en endpoints del cliente                │
│      ↓                                                                  │
│   Días 1-14: Período de baseline + tuning de reglas                    │
│      ↓                                                                  │
│   Día 15: Go-live, alta en SLA, primer informe                         │
└────────────────────────────────────────────────────────────────────────┘
```

---

## Archivos de este directorio

| Archivo | Propósito |
|---|---|
| [`checklist-cliente-nuevo.md`](checklist-cliente-nuevo.md) | Lista exhaustiva de verificaciones |
| [`crear-tenant-cliente.sh`](crear-tenant-cliente.sh) | Script maestro de aprovisionamiento |
| [`borrar-tenant-cliente.sh`](borrar-tenant-cliente.sh) | Offboarding (con purge de datos) |
| [`plantilla-agent-conf.xml.j2`](plantilla-agent-conf.xml.j2) | Plantilla Jinja2 de `agent.conf` |
| [`plantilla-rol-rbac.json.j2`](plantilla-rol-rbac.json.j2) | Plantilla rol OpenSearch |
| [`plantilla-wireguard-peer.conf.j2`](plantilla-wireguard-peer.conf.j2) | Plantilla peer WG |
| [`agentes/`](agentes/) | Scripts de instalación para Windows / Linux / macOS |

---

## Datos requeridos del cliente para el alta

Solicitar antes de iniciar:

1. **Datos administrativos**:
   - Razón social, CIF, contacto técnico, contacto comercial.
   - DPA y contrato firmados.
   - Tier contratado (Bronze/Silver/Gold).

2. **Datos técnicos**:
   - Inventario de activos a monitorizar (CSV con: hostname, IP, SO, función, criticidad).
   - Modelo de despliegue VPN: appliance GreenLock o WG en cada agente.
   - Si appliance: dirección a la que se envía, contacto en sitio.
   - Ventanas de despliegue acordadas.
   - Excepciones acordadas (rutas a excluir de FIM, scripts internos legítimos, etc.).

3. **Integraciones del cliente**:
   - ¿Tienen IdP propio para SAML? URL de metadata, certificado.
   - ¿Quieren acceso al dashboard? Lista de usuarios y roles.
   - ¿Canal de notificación preferido? Slack, Teams, email, ticketing.
   - ¿Webhooks de su lado para recibir alertas? URL.

Plantilla de cuestionario en `cuestionario-tecnico-cliente.md` (a crear según tus necesidades).

---

## Datos generados por GreenLock al alta

El script `crear-tenant-cliente.sh` genera y guarda automáticamente en Vault:

- `slug` único (ej. `acme`, validado contra slugs existentes)
- `customer_id` (incremental: 1001, 1002, ...)
- Rango de agent IDs (1000-1999, 2000-2999, ...)
- Subred VPN cliente (10.50.X.0/24)
- Par de claves WireGuard (peer cliente + pubkey servidor)
- Password de enrollment (no se usa con flujo API, solo backup)
- Token API de servicio para Shuffle (Active Response del cliente)

---

## Tiers de servicio (referencia)

| Característica | Bronze | Silver | Gold |
|---|---|---|---|
| EPS / agente | hasta 0.5 | hasta 1 | sin límite |
| Retención hot | 30 d | 90 d | 180 d |
| Retención cold | 90 d | 365 d | 365 d |
| FIM realtime | No | Sí | Sí |
| Vuln Detection | Sí | Sí | Sí |
| SCA / compliance | Básico | Completo | Completo + custom |
| MITRE Coverage Report | No | Mensual | Semanal |
| SOC L1 | 8x5 | 24x7 | 24x7 |
| SOC L2 | 8x5 | 24x7 | 24x7 |
| MTTR objetivo (high) | 4h | 1h | 30min |
| Active Response | Manual | Manual o auto | Auto |
| Dashboard cliente self-service | No | Sí | Sí + custom |
| Informe ejecutivo | Trimestral | Mensual | Quincenal |
| Pentest anual de su entorno | No | No | Incluido |
| Manager dedicado (stack premium) | No | No | Opcional |

Estos parámetros se inyectan en el `agent.conf` y la ISM policy del cliente al hacer el onboarding.

---

## Time to onboard objetivo

| Tier | Tiempo total | Trabajo GreenLock | Trabajo cliente |
|---|---|---|---|
| Bronze | 2 días | 4h | despliegue masivo agentes |
| Silver | 3 días | 6h | despliegue + integraciones |
| Gold | 5 días | 12h | personalización + SAML + custom rules |

Si el primer cliente toma más, identificar dónde y refactorizar las plantillas/scripts. **El segundo cliente debe ser más rápido que el primero.**
