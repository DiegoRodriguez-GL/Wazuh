# Red y firewall

## Puertos en uso (referencia consolidada)

| Puerto | Protocolo | Origen | Destino | Uso |
|---|---|---|---|---|
| 51820 | UDP | Internet (clientes) | WireGuard concentrador | Túnel VPN del cliente |
| 1514 | TCP | Agentes (vía VPN) | Wazuh Manager (worker) | Eventos y logs |
| 1515 | TCP | Agentes (vía VPN) | Wazuh Manager (master) | Enrollment (authd) |
| 1516 | TCP | Wazuh Managers entre sí | Wazuh Managers | Cluster sync |
| 55000 | TCP | Bastión SOC | Wazuh Managers | Wazuh API (REST) |
| 9200 | TCP | Manager, Dashboard | Wazuh Indexer | API REST OpenSearch |
| 9300 | TCP | Indexers entre sí | Wazuh Indexer | Transporte interno cluster |
| 5601 | TCP | LB → Dashboard | Wazuh Dashboard | UI interna |
| 443 | TCP | LB | Internet (analistas vía bastión) | UI HTTPS pública |
| 8200 | TCP | Apps internas | Vault | API secretos |
| 9000 | TCP | Wazuh Indexer | MinIO | S3 API para snapshots |
| 9001 | TCP | Admin GreenLock | MinIO | Consola web |
| 9090 | TCP | Grafana | Prometheus | Scrape API |
| 3000 | TCP | LB | Grafana | UI Grafana |

---

## Reglas de firewall — flujos permitidos

Toda regla NO listada se DENIEGA por defecto.

### Internet → DMZ

| Origen | Destino | Puerto | Justificación |
|---|---|---|---|
| Internet (cualquiera, idealmente IP allowlist por cliente) | WireGuard concentradores | 51820/UDP | Túnel cliente |
| Internet (analistas autenticados con MFA) | Bastión SSH | 22/TCP | Acceso SOC vía bastión + JIT |
| Internet (dashboards cliente, opcional con SAML/SSO) | LB Dashboard | 443/TCP | UI cliente self-service (si se ofrece) |

**No exponer NUNCA a Internet:** 1514, 1515, 9200, 55000, 5601, 8200, 9000.

### DMZ → Core-Wazuh

| Origen | Destino | Puerto | Justificación |
|---|---|---|---|
| Túnel WireGuard (rangos cliente) | Wazuh Managers (workers) | 1514/TCP | Eventos |
| Túnel WireGuard (rangos cliente) | Wazuh Managers (master) | 1515/TCP | Enrollment |
| Bastión SOC | Wazuh API | 55000/TCP | Administración |
| Bastión SOC | Dashboard LB | 443/TCP | UI |

### Core-Wazuh → Core-Wazuh (intra-VLAN, también filtrar)

| Origen | Destino | Puerto |
|---|---|---|
| Wazuh Managers ↔ Wazuh Managers | 1516/TCP | Cluster sync |
| Wazuh Managers (Filebeat) → Wazuh Indexer | 9200/TCP | Envío alertas |
| Wazuh Indexer ↔ Wazuh Indexer | 9300/TCP | Transporte cluster |
| Wazuh Dashboard → Wazuh Indexer | 9200/TCP | Búsquedas |
| Wazuh Dashboard → Wazuh Manager | 55000/TCP | API |
| Shuffle → Wazuh Manager | 55000/TCP | Active Response |
| Cualquier servicio core → Vault | 8200/TCP | Secretos |
| Wazuh Indexer → MinIO | 9000/TCP | Snapshots |

### Core-Wazuh → Internet (egress)

| Destino | Puerto | Justificación |
|---|---|---|
| `packages.wazuh.com` | 443/TCP | Actualizaciones (vía proxy) |
| Repositorios de SO (Ubuntu/Rocky) | 443/TCP | Parches |
| `api.virustotal.com`, `api.abuseipdb.com`, etc. | 443/TCP | Threat intel |
| NTP pool | 123/UDP | Sincronización de tiempo |

Egress controlado vía **proxy HTTP/HTTPS interno** (squid o similar) con allowlist de dominios. **NUNCA egress directo desde el cluster Wazuh.**

---

## VPN — diseño WireGuard

### Modelo

- **Un peer dedicado por cliente** con su propia clave pública/privada.
- Cada cliente recibe un rango propio dentro de `10.50.0.0/16`:
  - Cliente 1 (acme): `10.50.1.0/24`
  - Cliente 2 (globex): `10.50.2.0/24`
  - ...
- Los agentes del cliente envían tráfico a `10.20.0.10` (Manager virtual IP) a través del túnel.

### Ventajas de WireGuard sobre IPsec/OpenVPN

- Configuración mínima (~10 líneas por peer).
- Cifrado moderno (Curve25519, ChaCha20).
- Rendimiento muy alto en kernel.
- Sin re-keying complejo, robusto ante NAT y conexiones intermitentes.

### Plantilla `/etc/wireguard/wg0.conf` en concentrador GreenLock

```ini
[Interface]
PrivateKey = <PRIVATE_KEY_GREENLOCK>
ListenPort = 51820
Address = 10.50.0.1/16
PostUp   = nft add rule inet filter forward iif %i ip daddr 10.20.0.10 tcp dport 1514 accept
PostUp   = nft add rule inet filter forward iif %i ip daddr 10.20.0.10 tcp dport 1515 accept
PostDown = nft flush ruleset

# === CLIENTE: ACME ===
[Peer]
# customer = acme
PublicKey = <PUBLIC_KEY_ACME>
AllowedIPs = 10.50.1.0/24
PersistentKeepalive = 25

# === CLIENTE: GLOBEX ===
[Peer]
# customer = globex
PublicKey = <PUBLIC_KEY_GLOBEX>
AllowedIPs = 10.50.2.0/24
PersistentKeepalive = 25
```

### En el lado del cliente

Se entrega un appliance ligero (Raspberry Pi 4, mini-PC fanless o VM) con WireGuard instalado y la siguiente config:

```ini
[Interface]
PrivateKey = <PRIVATE_KEY_CLIENTE>
Address = 10.50.1.10/24

[Peer]
PublicKey = <PUBLIC_KEY_GREENLOCK>
Endpoint = vpn.greenlock.com:51820
AllowedIPs = 10.20.0.0/24
PersistentKeepalive = 25
```

Los agentes del cliente apuntan a `10.20.0.10` como `<server>` en `ossec.conf`. El tráfico atraviesa el túnel.

### Alternativa: agente con WG embebido

Para clientes pequeños (sin posibilidad de appliance), se puede instalar WG directamente en cada endpoint. Requiere automatización (Ansible, Intune, JAMF) y aumenta la superficie. Solo recomendado en oficinas pequeñas.

---

## DNS

- **Zona interna**: `gl.lan` (TLD privado).
  - `wzm-master.gl.lan`, `wzm-worker-1.gl.lan`, ...
  - `wzi-1.gl.lan`, `wzi-2.gl.lan`, `wzi-3.gl.lan`
  - `dashboard.gl.lan`
- **Zona pública**: `soc.greenlock.com` (registrar y AWS Route 53 / Cloudflare).
  - `vpn.greenlock.com` → IP pública concentrador
  - `acme.soc.greenlock.com` → CNAME a dashboard LB con SAML mapped a tenant ACME
  - `globex.soc.greenlock.com` → idem

---

## Tiempo (NTP)

- Todos los nodos deben sincronizar a NTP **interno** (servidor en la VLAN Mgmt) que a su vez sincroniza a `pool.ntp.org` o tiempo.gob.es.
- Crítico para que los timestamps de eventos y la firma de certificados sean coherentes.

---

## Resiliencia / HA de red

- **2 concentradores WireGuard** activos en simultáneo. Cliente recibe ambos endpoints; si uno cae, el otro asume.
- **2 firewalls internos** en HA (CARP/VRRP) si se usa pfSense/OPNsense.
- **2 LB para Dashboard** (Keepalived + HAProxy).
- **Múltiples uplinks** del DC (mínimo 2 ISP distintos).

---

## Logging y telemetría de red

- NetFlow/sFlow desde firewalls a un colector interno (nfsen, Akvorado, o similar) → permite detectar exfiltraciones internas y problemas de capacidad.
- Logs del propio WireGuard a un syslog dedicado (no al mismo Wazuh, para evitar bucle de auto-monitorización ciega).

---

## Ejemplo: cómo se ve el tráfico de un agente ACME en producción

```
PC-ACME-042 (10.10.20.55, oficina ACME)
    │
    ├─ ossec-agentd → 10.50.1.10:1514  (gateway WG en oficina)
    │
    └─► WG túnel (cifrado ChaCha20) ─►  vpn.greenlock.com:51820
                                              │
                                              ▼
                                     wg0 en GL: 10.50.1.0/24
                                              │
                                              ▼
                                     FW interno → 10.20.0.11:1514
                                              │
                                              ▼
                                     wzm-worker-1 (asignado a customer-acme)
                                              │
                                              ▼
                                     ossec-analysisd → alerta
                                              │
                                              ▼
                                     Filebeat → wzi-1:9200
                                              │
                                              ▼
                                     índice wazuh-alerts-acme-2026.04.27
```
