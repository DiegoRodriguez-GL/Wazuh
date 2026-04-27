# Plan Maestro — Plataforma Wazuh MSSP de GreenLock

**Versión Wazuh objetivo:** 4.14.5 (23-abril-2026)
**Modelo de servicio:** MSSP / SOC-as-a-Service multi-tenant
**Owner técnico:** GreenLock — equipo de infraestructura y SOC
**Fecha del plan:** 2026-04-27

---

## 1. Objetivos del plan

1. Disponer de una **plataforma Wazuh en producción** alojada en infraestructura propia de GreenLock, lista para recibir agentes de clientes.
2. Garantizar **aislamiento multi-tenant** (datos, dashboards y permisos por cliente) desde el día 1.
3. Reducir el **time-to-onboard** de un nuevo cliente a **menos de un día laborable** mediante automatización y plantillas.
4. Cumplir requisitos básicos de **alta disponibilidad**, **backup**, **observabilidad propia** y **trazabilidad legal** (RGPD, ENS Medio cuando aplique).

---

## 2. Fases y cronograma

| Fase | Nombre | Duración estimada | Entregable principal |
|---|---|---|---|
| **F0** | Preparación y diseño | 1 semana | Arquitectura aprobada, presupuesto de hardware |
| **F1** | Aprovisionamiento de hosts | 3-5 días | VMs/servidores listos, red configurada, VPN concentrador |
| **F2** | Instalación core | 3-5 días | Cluster Indexer + cluster Manager + Dashboard funcionando |
| **F3** | Hardening y multi-tenant | 1 semana | RBAC, tenants, ISM, certificados PKI, secretos en Vault |
| **F4** | Integraciones | 1 semana | TheHive + Cortex + Shuffle, alertado a Slack/email/ticketing |
| **F5** | Observabilidad propia | 3 días | Prometheus + Grafana monitorizando el stack Wazuh |
| **F6** | Backup y DR | 3 días | Snapshots a S3/MinIO probados, runbook de restore validado |
| **F7** | Pruebas y red team interno | 1 semana | Validación de aislamiento multi-tenant, pentest interno |
| **F8** | Onboarding del primer cliente piloto | 2 semanas | 1 cliente con 50 agentes en producción |
| **F9** | Apertura comercial | — | Servicio listo para vender a clientes anuales |

**Tiempo total estimado:** ~6-8 semanas hasta apertura comercial con un equipo de 1 ingeniero de infra + 1 analista SOC dedicados.

---

## 3. Arquitectura objetivo (resumen)

Detalles completos en [`01-arquitectura/arquitectura-objetivo.md`](01-arquitectura/arquitectura-objetivo.md).

```
┌──────────────────────────────────────────────────────────────────────┐
│                    Infraestructura GreenLock                          │
│                                                                       │
│  DMZ pública                       Red interna de monitorización      │
│  ┌───────────────┐                 ┌──────────────────────────────┐  │
│  │ WireGuard VPN │ ─── túneles ──► │  Wazuh Manager Cluster (3)   │  │
│  │ Concentrador  │                 │  Wazuh Indexer Cluster (3)   │  │
│  │ (per-cliente) │                 │  Wazuh Dashboard (2 tras LB) │  │
│  │ + WAF/IDS     │                 │  TheHive + Cortex + Shuffle  │  │
│  └───────┬───────┘                 │  Prometheus + Grafana         │  │
│          │                         │  MinIO (snapshots)            │  │
│          │                         │  HashiCorp Vault              │  │
│          ▼                         └──────────────────────────────┘  │
│  Internet (clientes)                                                  │
└──────────────────────────────────────────────────────────────────────┘
```

### Componentes
- **Wazuh Manager:** cluster de 3 nodos (1 master + 2 workers). Recibe eventos por **1514/TCP** desde agentes a través de VPN.
- **Wazuh Indexer:** cluster de 3 nodos OpenSearch para tener quórum. Almacena alertas y eventos.
- **Wazuh Dashboard:** 2 instancias tras balanceador (HAProxy/Nginx) con multi-tenancy habilitado.
- **VPN:** WireGuard como concentrador principal, IPsec de respaldo para clientes con FW corporativo estricto.
- **PKI propia:** CA interna para certificar comunicaciones internas y enrollments de cliente.
- **Vault:** secretos (passwords API, claves enrollment por cliente).
- **MinIO:** S3-compatible para snapshots y retención fría.

---

## 4. Modelo multi-tenant

Detalles en [`01-arquitectura/modelo-datos-multitenant.md`](01-arquitectura/modelo-datos-multitenant.md).

Cada cliente recibe:
1. **Un agent group** dedicado (`customer-<slug>`) con `agent.conf` propio.
2. **Un rango de IDs de agente** reservado (1000-1999, 2000-2999...).
3. **Un tenant de OpenSearch** propio (`tenant_<slug>`).
4. **Un set de roles RBAC** (`role_<slug>_admin`, `role_<slug>_readonly`).
5. **Un patrón de índices propio** (`wazuh-alerts-<slug>-*`) gestionado por ISM policy.
6. **Una clave de enrollment única** (rotada anualmente) almacenada en Vault.
7. **Un dashboard pre-construido** (clonado de plantilla y filtrado por su grupo).
8. **Un canal de alertado dedicado** (Slack channel + email + ticket queue).

---

## 5. Onboarding de un nuevo cliente

Detalles en [`03-onboarding-cliente/`](03-onboarding-cliente/).

Pasos automatizados (objetivo: <4 horas de trabajo):

1. **Reunión técnica** con cliente: inventario de activos, segmentación de red, ventana de despliegue.
2. **Crear tenant** en GreenLock ejecutando `crear-tenant-cliente.sh <slug>` → genera grupo, RBAC, tenant OpenSearch, índices, dashboards, claves.
3. **Establecer VPN** con la red del cliente (WireGuard preferido).
4. **Distribuir agentes** con scripts pre-configurados (`install-windows.ps1`, `install-linux.sh`, `install-macos.sh`).
5. **Período de baseline** de 14 días para tuning de reglas.
6. **Go-live**: alta en sistema de ticketing, asignación de analistas, primer informe ejecutivo.

---

## 6. Roles y responsabilidades internas

| Rol | Responsabilidad |
|---|---|
| **Plataforma (Infra)** | Mantener clusters Wazuh, indexer, dashboard, VPN, backups. Aplicar parches. |
| **SOC L1** | Triage de alertas, escalado, comunicación con cliente. |
| **SOC L2** | Investigación, respuesta a incidentes, threat hunting. |
| **Ingeniería de detección** | Reglas custom, tuning, integraciones nuevas. |
| **Account Manager** | Relación con cliente, informes ejecutivos, gestión SLA. |

Mínimo viable: 1 persona de infra + 2 analistas (uno cubriendo turno) + 1 AM compartido. Ideal a 5 clientes: doblar plantilla SOC.

---

## 7. KPIs del servicio

Definir y reportar mensualmente por cliente:

- **MTTD** (Mean Time To Detect)
- **MTTR** (Mean Time To Respond)
- **Nº de alertas / criticidad** generadas vs gestionadas
- **% de agentes activos** vs inventariados
- **Disponibilidad de la plataforma** (objetivo 99.5% mínimo)
- **% de falsos positivos** (target <20%)
- **Cumplimiento de SLA** por tier contratado

---

## 8. Riesgos clave y mitigaciones

| Riesgo | Mitigación |
|---|---|
| Fuga de datos entre tenants por mala config RBAC | Pentest interno antes de cada tenant nuevo en producción ([`06-pruebas-validacion/`](06-pruebas-validacion/)) |
| Caída del cluster afecta a todos los clientes | HA real (3 nodos), DR site, snapshots cada 6h |
| Ransomware / compromiso del propio Wazuh | Bastión, MFA, JIT, hardening (CIS Linux), red separada, EDR propio |
| Saturación por cliente "noisy neighbor" | Workers dedicados a clientes top, quotas por índice |
| Rotación de personal sin transferencia | Documentación viva (este repo), runbooks ejecutables |
| Cumplimiento RGPD/ENS | DPA contractual, cifrado at-rest, logs de acceso, residencia ES/UE |

---

## 9. Aprobaciones y siguientes pasos

- [ ] Aprobación de arquitectura por dirección técnica
- [ ] Aprobación de presupuesto de hardware/cloud
- [ ] Selección de proveedor de hosting (on-prem vs cloud privada vs hyperscaler en UE)
- [ ] Contratación (o no) de soporte profesional Wazuh Inc.
- [ ] Designación de Owner técnico de la plataforma
- [ ] Kick-off F0

---

**Tras aprobación, ejecutar fases F1→F9 secuencialmente. Mantener este documento actualizado tras cada hito.**
