# Arquitectura objetivo

## Diagrama lógico

```
                           INTERNET
                              │
                              ▼
                  ┌───────────────────────┐
                  │  Edge / Anti-DDoS     │   (Cloudflare, AWS Shield,
                  │  + IP allowlist       │    o appliance propio)
                  └──────────┬────────────┘
                             │
                  ╔══════════▼══════════════════════════════════════════╗
                  ║                  GREENLOCK DC                       ║
                  ║                                                     ║
                  ║   ┌─────────────────────────────────────────────┐   ║
                  ║   │  DMZ — VLAN 100                              │   ║
                  ║   │   ┌──────────────┐   ┌──────────────┐       │   ║
                  ║   │   │ WireGuard #1 │   │ WireGuard #2 │ (HA)  │   ║
                  ║   │   │ vpn1.gl.lan  │   │ vpn2.gl.lan  │       │   ║
                  ║   │   └──────┬───────┘   └──────┬───────┘       │   ║
                  ║   │          │                  │                │   ║
                  ║   │   ┌──────▼──────────────────▼──────┐         │   ║
                  ║   │   │      Firewall interno          │         │   ║
                  ║   │   │  (pfSense / OPNsense / FW HW)  │         │   ║
                  ║   │   └──────────────┬─────────────────┘         │   ║
                  ║   └──────────────────┼───────────────────────────┘   ║
                  ║                      │                               ║
                  ║   ┌──────────────────▼───────────────────────────┐   ║
                  ║   │  Núcleo de monitorización — VLAN 200          │   ║
                  ║   │                                              │   ║
                  ║   │  ┌─────────────────────────────────────┐    │   ║
                  ║   │  │  Wazuh Manager Cluster              │    │   ║
                  ║   │  │  ─────────────────────              │    │   ║
                  ║   │  │  wzm-master (10.20.0.10)            │    │   ║
                  ║   │  │  wzm-worker-1 (10.20.0.11)          │    │   ║
                  ║   │  │  wzm-worker-2 (10.20.0.12)          │    │   ║
                  ║   │  │  Puertos: 1514/tcp, 1515/tcp,       │    │   ║
                  ║   │  │           1516/tcp (cluster), 55000 │    │   ║
                  ║   │  └─────────────────────────────────────┘    │   ║
                  ║   │                                              │   ║
                  ║   │  ┌─────────────────────────────────────┐    │   ║
                  ║   │  │  Wazuh Indexer Cluster (OpenSearch) │    │   ║
                  ║   │  │  ─────────────────────              │    │   ║
                  ║   │  │  wzi-1 (10.20.0.20)                 │    │   ║
                  ║   │  │  wzi-2 (10.20.0.21)                 │    │   ║
                  ║   │  │  wzi-3 (10.20.0.22)                 │    │   ║
                  ║   │  │  Puertos: 9200/tcp, 9300/tcp        │    │   ║
                  ║   │  └─────────────────────────────────────┘    │   ║
                  ║   │                                              │   ║
                  ║   │  ┌─────────────────────────────────────┐    │   ║
                  ║   │  │  Wazuh Dashboard (HA tras LB)       │    │   ║
                  ║   │  │  wzd-1 (10.20.0.30)                 │    │   ║
                  ║   │  │  wzd-2 (10.20.0.31)                 │    │   ║
                  ║   │  │  HAProxy/Nginx LB → 443/tcp         │    │   ║
                  ║   │  └─────────────────────────────────────┘    │   ║
                  ║   │                                              │   ║
                  ║   │  ┌─────────────────────────────────────┐    │   ║
                  ║   │  │  Servicios de soporte                │    │   ║
                  ║   │  │  ─────────────────────              │    │   ║
                  ║   │  │  TheHive + Cortex (10.20.0.40)      │    │   ║
                  ║   │  │  Shuffle SOAR (10.20.0.41)          │    │   ║
                  ║   │  │  Prometheus + Grafana (10.20.0.42)  │    │   ║
                  ║   │  │  HashiCorp Vault (10.20.0.43)       │    │   ║
                  ║   │  │  MinIO (snapshots) (10.20.0.44-46)  │    │   ║
                  ║   │  └─────────────────────────────────────┘    │   ║
                  ║   └──────────────────────────────────────────────┘   ║
                  ║                                                     ║
                  ║   ┌──────────────────────────────────────────────┐  ║
                  ║   │  Bastión SOC — VLAN 300 (analistas)          │  ║
                  ║   │   wireguard-soc + JumpHost SSH + MFA         │  ║
                  ║   └──────────────────────────────────────────────┘  ║
                  ╚═════════════════════════════════════════════════════╝
```

## Componentes y responsabilidad

### Wazuh Manager Cluster

- **Rol:** recibir eventos de los agentes (1514/tcp), aplicar reglas/decoders, generar alertas, gestionar agentes (registro, configuración compartida, heartbeats).
- **Topología:** 1 nodo `master` + N nodos `worker`. El master sincroniza configuración; los workers atienden agentes.
- **Asignación de clientes a workers:** mediante `agent group` se enruta a un worker concreto (vía DNS round-robin o reglas del FW). Cliente con alta carga = worker dedicado.
- **HA:** si cae un worker, los agentes reconectan al siguiente vía `<server>` con múltiples entradas. Si cae el master, el cluster sigue procesando alertas pero pierde sincronización de config hasta recuperar.

### Wazuh Indexer Cluster (OpenSearch)

- **Rol:** almacén de búsqueda. Recibe alertas vía Filebeat desde managers. Indexa `wazuh-alerts-<cliente>-*`, `wazuh-archives-*`, `wazuh-states-*` (vulnerabilidades), `wazuh-monitoring-*`.
- **Topología:** 3 nodos para tener **quórum** (RAFT-like). Cada nodo cumple roles `cluster_manager` + `data` + `ingest`. En despliegues grandes, separar roles.
- **Réplicas:** 1 réplica por shard (3 nodos × shards primarios + 1 réplica = redundancia).
- **HA:** caída de 1 nodo → cluster en `yellow` pero operativo. Caída de 2 → `red`, parcialmente disponible.

### Wazuh Dashboard

- **Rol:** UI única para todos los analistas internos y para los clientes (multi-tenant).
- **Topología:** 2 instancias tras balanceador L7 (HAProxy o Nginx) con sticky-session por cookie.
- **Acceso interno (analistas SOC):** mediante VPN bastión + MFA.
- **Acceso cliente (opcional):** subdominio dedicado por cliente (`acme.soc.greenlock.com`) con SSO/SAML que mapea a su tenant.

### Servicios de soporte

| Servicio | Función | Notas |
|---|---|---|
| **TheHive 5** | Case management de incidentes | Recibe alertas críticas vía API |
| **Cortex** | Analyzers/responders sobre IOCs | VirusTotal, AbuseIPDB, MISP, etc. |
| **Shuffle** | SOAR — playbooks automatizados | Webhook desde Wazuh, integraciones a TheHive/Slack/email |
| **Prometheus + Grafana** | Observabilidad de la propia plataforma | Exporters en cada nodo Wazuh |
| **HashiCorp Vault** | Gestión de secretos | API tokens, claves enrollment, certs |
| **MinIO** | S3-compatible para snapshots | 3 nodos en modo distributed |
| **PKI propia** | Emisión de certificados internos | step-ca o EJBCA |

---

## Flujos de datos

### Flujo 1 — Evento desde agente hasta dashboard

```
Endpoint cliente
  │ ossec-agentd genera evento
  ▼
Wazuh agent (cliente)
  │ AES-256 sobre 1514/tcp
  │ ──► dentro de túnel WireGuard
  ▼
WireGuard concentrador (DMZ GreenLock)
  │ desencapsula, enruta a manager
  ▼
Wazuh Manager (worker N)
  │ ossec-analysisd: decoder + rule
  │ si match → /var/ossec/logs/alerts/alerts.json
  ▼
Filebeat (en cada manager)
  │ HTTPS/TLS al indexer
  ▼
Wazuh Indexer
  │ ingest pipeline (enriquece con label customer)
  │ shard a índice wazuh-alerts-<cliente>-YYYY.MM.DD
  ▼
Wazuh Dashboard / API
  │ analista o cliente consulta
  ▼
Si severidad ≥ 12 → integrator → Shuffle webhook → TheHive case + Slack alert
```

### Flujo 2 — Enrollment de un agente nuevo

```
Endpoint cliente (recién instalado)
  │ ejecuta install-<os>.sh con CUSTOMER_SLUG y ENROLLMENT_PASSWORD
  ▼
agent-auth -m <manager> -P <password> -G customer-acme -L "labels..."
  │ TLS sobre 1515/tcp dentro del túnel WireGuard
  ▼
wazuh-authd (manager)
  │ valida password compartida (única por cliente, en Vault)
  │ asigna agent ID en rango reservado del cliente (acme: 1000-1999)
  │ asigna a agent group "customer-acme"
  │ inserta labels {customer=acme, env=prod, ...}
  │ genera client.keys
  ▼
agent recibe key
  │ guarda en /var/ossec/etc/client.keys
  ▼
agent inicia comunicación normal (1514/tcp)
```

### Flujo 3 — Alerta de severidad alta

```
Wazuh Manager genera alerta (level >= 12)
  │
  ├─► /var/ossec/logs/alerts/alerts.json (Filebeat → Indexer)
  │
  ├─► <integration name="custom-shuffle"> en ossec.conf
  │       webhook a Shuffle
  │       Shuffle: enriquece con VirusTotal/AbuseIPDB
  │       Shuffle: crea case en TheHive (organización del cliente)
  │       Shuffle: notifica al canal Slack del cliente
  │       Shuffle: opcional → Active Response (bloqueo IP, kill proceso)
  │
  └─► Email al cliente si severidad >= 14 y horario fuera de SOC
```

---

## Topología de red (referencia)

| VLAN | Nombre | CIDR | Hosts |
|---|---|---|---|
| 100 | DMZ-VPN | 10.10.0.0/24 | WireGuard concentradores, WAF |
| 200 | Core-Wazuh | 10.20.0.0/24 | Managers, Indexer, Dashboard, soporte |
| 201 | Storage | 10.21.0.0/24 | MinIO, backups, NAS |
| 300 | Bastión-SOC | 10.30.0.0/24 | Jumphost analistas, Vault frontend |
| 999 | Mgmt | 10.99.0.0/24 | iLO/iDRAC/IPMI, switches, monitoring |

Cada VPN de cliente usa un rango aislado dentro de `10.50.X.0/24` (se asigna automáticamente al onboarding).

Detalles de firewall en [`red-y-firewall.md`](red-y-firewall.md).

---

## Decisiones arquitectónicas clave

1. **Stack único multi-tenant en lugar de stack-por-cliente** → trade-off elegido por economía. Para clientes con compliance estricto se ofrece "Tenant Premium" sobre stack dedicado (escalable cuando llegue ese cliente).

2. **VPN obligatoria** para todos los agentes → simplifica firewalling, evita exponer 1514, da troubleshooting de red. Se descarta exponer Wazuh directamente a Internet salvo casos excepcionales.

3. **3 nodos Indexer mínimo** desde día 1 → un nodo único es trampa: cuando crece el volumen migrar es doloroso. Mejor pagar el coste mínimo de 3 nodos desde el inicio.

4. **OpenSearch nativo (Wazuh Indexer)** en vez de Elasticsearch → es la recomendación oficial del fabricante; mejor soporte y compatibilidad RBAC con tenants.

5. **TheHive + Shuffle** en vez de SIEM comercial → coherente con filosofía open source. Si en el futuro un cliente exige Splunk/Sentinel, se hace integración bidireccional, pero el corazón sigue siendo Wazuh.

6. **PKI interna propia** (step-ca) en vez de Let's Encrypt para certificados internos → necesitamos certificados de servidor y de cliente (mTLS); LE no cubre mTLS bien.
