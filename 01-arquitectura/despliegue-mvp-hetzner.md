# Despliegue MVP en Hetzner Cloud

> Plan de despliegue **inicial / MVP** adaptado a la infraestructura real disponible en GreenLock (Hetzner Cloud, datacenter eu-central / Nuremberg). Pensado para arrancar el servicio con 1-3 clientes piloto, con un coste mensual mínimo, y poder evolucionar al cluster completo descrito en [`arquitectura-objetivo.md`](arquitectura-objetivo.md) cuando los ingresos lo justifiquen.

---

## 1. Inventario actual

| Servidor | Tipo Hetzner | vCPU | RAM | Disco | Pública | Privada (10.0.0/24) | Rol actual |
|---|---|---|---|---|---|---|---|
| gl-app-01 | CPX22 | 3 (shared) | 8 GB | 80 GB | 46.225.31.180 | 10.0.0.4 | Greenlock Reporter — App |
| gl-gateway | CPX22 | 3 (shared) | 8 GB | 80 GB | 46.225.118.96 | 10.0.0.2 | VPN gateway corporativo |
| gl-db-01 | CCX13 | 2 (dedicated) | 8 GB | 80 + 100 GB | 46.225.137.89 | 10.0.0.3 | Greenlock Reporter — BD |

**Restricción no negociable:** los 3 servidores están en producción. Cualquier despliegue de Wazuh debe garantizar **cero impacto** sobre Reporter.

---

## 2. Decisión de despliegue

**No instalar Wazuh sobre los servidores existentes.**

Justificación:
- gl-db-01 ya hace I/O intensivo de BD; añadir el Indexer es contención garantizada.
- gl-app-01 ejecuta la app de cara a clientes; un OOM cruzado puede tirar Reporter.
- gl-gateway es el punto de entrada de red corporativa; aumentar su superficie de ataque es indeseable.
- 8 GB RAM por servidor es el mínimo absoluto y ya están comprometidos.

**Solución:** provisionar 1 servidor nuevo dedicado en el mismo proyecto Hetzner.

---

## 3. Servidor nuevo recomendado

### Opción A — Mínimo MVP (1-2 clientes <100 agentes)

| Característica | Valor |
|---|---|
| Tipo | **CCX23** |
| vCPU | 4 dedicados (AMD EPYC) |
| RAM | 16 GB |
| Disco | 160 GB NVMe SSD |
| Tráfico incluido | 20 TB |
| Datacenter | nbg1 (Nuremberg) — mismo que el resto |
| Red privada | sí, conectado a 10.0.0.0/24 |
| Coste | ~30 €/mes + IVA |

### Opción B — Recomendado (3-5 clientes <500 agentes) ⭐

| Característica | Valor |
|---|---|
| Tipo | **CCX33** |
| vCPU | 8 dedicados (AMD EPYC) |
| RAM | 32 GB |
| Disco | 240 GB NVMe SSD + Volume 200 GB |
| Tráfico incluido | 30 TB |
| Datacenter | nbg1 |
| Coste | ~60 €/mes + IVA |

**Recomendación:** ir directamente a **Opción B**. La diferencia de coste es mínima (~30 €/mes) y te da margen para crecer sin migrar.

### Volume separado para datos del Indexer

Adjuntar un **Volume** de Hetzner (red, persistente, snapshotable) montado en `/var/lib/wazuh-indexer`. Esto permite:
- Snapshots a nivel de bloque sin parar Wazuh.
- Migración del servidor sin perder datos (detach/attach).
- Crecer almacenamiento sin tocar el SO.

Tamaño inicial: **200 GB** (~ 90 días de retención hot para 200-300 agentes con eventos típicos).

---

## 4. Topología de red en Hetzner

```
                        Internet
                            │
                            ▼
          ┌─────────────────────────────────────────┐
          │       Hetzner Cloud (Nuremberg)          │
          │                                          │
          │   Private network 10.0.0.0/24            │
          │   ┌──────────────────────────────────┐  │
          │   │ gl-gateway      10.0.0.2         │  │
          │   │ (VPN GreenLock corporativa)      │  │
          │   │ + WireGuard MSSP en wg1 :51820   │  │
          │   ├──────────────────────────────────┤  │
          │   │ gl-app-01       10.0.0.4         │  │
          │   │ (Reporter App — sin tocar)       │  │
          │   ├──────────────────────────────────┤  │
          │   │ gl-db-01        10.0.0.3         │  │
          │   │ (Reporter DB — sin tocar)        │  │
          │   ├──────────────────────────────────┤  │
          │   │ gl-wazuh-01     10.0.0.10  ⭐NEW │  │
          │   │ Wazuh single-node + Dashboard    │  │
          │   │ + agent monitorizando los otros 3│  │
          │   └──────────────────────────────────┘  │
          └─────────────────────────────────────────┘
```

### Puertos del nuevo servidor

| Puerto | Origen permitido | Uso |
|---|---|---|
| 443/tcp | bastión / IPs allowlist GreenLock | Wazuh Dashboard (HTTPS) |
| 1514/tcp | red privada 10.0.0.0/24 + VPN cliente | Eventos agentes (sólo dentro de túneles) |
| 1515/tcp | red privada 10.0.0.0/24 + VPN cliente | Enrollment (authd) |
| 55000/tcp | bastión / red privada | Wazuh API |
| 22/tcp | bastión + IP admin | SSH |
| 9200/tcp | localhost solo | Indexer (interno) |

**Firewall en Hetzner Cloud Console**: crear "Firewall" aplicado a `gl-wazuh-01` con estas reglas. Bloquear todo lo demás.

### Tráfico de agentes de cliente

Los agentes Wazuh de los clientes envían a `10.0.0.10:1514` **a través del túnel WireGuard que termina en gl-gateway**. gl-gateway ya hace de concentrador VPN corporativo: añadimos una segunda interfaz WG (`wg1`) dedicada a clientes MSSP, separada del túnel corporativo.

```
Cliente ACME (oficina)
   │ WireGuard wg-acme  →  gl-gateway:51820 (interfaz wg1)
   │
   ▼
gl-gateway: forward a 10.0.0.10:1514 (gl-wazuh-01)
   │
   ▼
gl-wazuh-01: wazuh-manager recibe evento
```

De este modo:
- Un solo concentrador WG (gl-gateway) gestiona ambas VPNs (corporativa y MSSP) en interfaces distintas.
- Cero exposición pública de los puertos 1514/1515.
- Si en el futuro montamos cluster, los workers se añaden detrás sin cambiar el flujo del cliente.

---

## 5. Componentes desplegados en gl-wazuh-01

Single-node con **todos los componentes en el mismo host**:

| Componente | Recursos asignados (heap/limits) |
|---|---|
| Wazuh Manager | 1 GB RAM, sin heap (proceso C) |
| Wazuh Indexer (single-node) | 8 GB heap (50% RAM total) |
| Wazuh Dashboard | 2 GB RAM máx |
| Filebeat | 256 MB |
| Wazuh Agent (auto-monitor) | 100 MB |
| **Reservado SO + buffers** | ~5 GB |
| **Total RAM** | 32 GB CCX33 |

Disco:
- `/` (160 GB) → SO + binarios + logs OSSEC + backups locales temporales.
- `/var/lib/wazuh-indexer` (Volume 200 GB) → datos del Indexer.

### Configuración del Indexer single-node

`/etc/wazuh-indexer/opensearch.yml`:

```yaml
cluster.name: greenlock-wazuh
node.name: gl-wazuh-01
network.host: 0.0.0.0
http.port: 9200
discovery.type: single-node    # ← CRÍTICO en single-node
node.max_local_storage_nodes: 1

# Sólo accesible localmente
network.publish_host: 127.0.0.1
```

`/etc/wazuh-indexer/jvm.options.d/heap.options`:
```
-Xms8g
-Xmx8g
```

### ISM con replicas = 0 (single-node)

En single-node no hay réplicas posibles. Modificar la política ISM:

```json
"actions": [
  { "replica_count": { "number_of_replicas": 0 } }
]
```

> Esto significa que la pérdida del disco = pérdida de datos no respaldados. Por eso los snapshots a Hetzner Object Storage son OBLIGATORIOS y diarios.

---

## 6. Backups con Hetzner Object Storage

Hetzner ofrece S3-compatible Object Storage en Nuremberg desde 2024. Coste: ~€5/TB/mes.

```bash
# Crear bucket
aws --endpoint-url=https://nbg1.your-objectstorage.com \
    s3 mb s3://greenlock-wazuh-snapshots

# Registrar repositorio en Indexer
curl -k -u admin:$ADMIN_PWD -X PUT \
  "https://localhost:9200/_snapshot/greenlock-snapshots" \
  -d '{
    "type": "s3",
    "settings": {
      "bucket": "greenlock-wazuh-snapshots",
      "endpoint": "https://nbg1.your-objectstorage.com",
      "protocol": "https",
      "path_style_access": "true"
    }
  }'
```

Snapshots diarios + retención 30 días configurada vía SLM (igual que el plan principal).

**Adicionalmente**: snapshots semanales del Volume Hetzner desde la consola (1 click, a otro datacenter idealmente).

---

## 7. Procedimiento de despliegue resumido

1. **Provisionar gl-wazuh-01 (CCX33)** desde la consola Hetzner.
   - Imagen: Ubuntu 24.04 LTS.
   - Red privada: añadir a la misma 10.0.0.0/24.
   - Volume: 200 GB, mount /var/lib/wazuh-indexer.
   - Firewall Hetzner: aplicar reglas de la sección 4.

2. **Preparación del host**: seguir [`../02-instalacion/01-preparacion-hosts.md`](../02-instalacion/01-preparacion-hosts.md) (tuning kernel, NTP, repos, etc.).

3. **Instalación all-in-one**:
   ```bash
   curl -sO https://packages.wazuh.com/4.14/wazuh-install.sh
   sudo bash wazuh-install.sh -a
   ```
   El flag `-a` instala manager + indexer + dashboard en un solo nodo.

4. **Hardening básico**: aplicar [`../02-instalacion/06-hardening.md`](../02-instalacion/06-hardening.md) — passwords cambiadas, SSH solo desde bastión, telemetría off, audit log on.

5. **Configurar wg1 en gl-gateway** para clientes MSSP (sin tocar wg0 corporativo):
   ```bash
   # En gl-gateway
   sudo tee /etc/wireguard/wg1.conf <<'EOF'
   [Interface]
   PrivateKey = <generar>
   ListenPort = 51820
   Address = 10.50.0.1/16
   PostUp = iptables -A FORWARD -i wg1 -d 10.0.0.10 -p tcp --dport 1514 -j ACCEPT
   PostUp = iptables -A FORWARD -i wg1 -d 10.0.0.10 -p tcp --dport 1515 -j ACCEPT
   PostUp = iptables -t nat -A POSTROUTING -o eth1 -j MASQUERADE
   EOF
   sudo systemctl enable --now wg-quick@wg1
   ```

6. **Instalar wazuh-agent en gl-app-01, gl-db-01, gl-gateway** apuntando a `10.0.0.10:1514` (auto-monitorización de tu propia infra). Esto es importante: tu propia infra debe estar monitorizada por Wazuh.

7. **Aplicar scaffolding multi-tenant** ([`../02-instalacion/05-postinstalacion-multitenant.md`](../02-instalacion/05-postinstalacion-multitenant.md)) adaptado a single-node (replica_count = 0).

8. **Test de aislamiento** ([`../06-pruebas-validacion/plan-pruebas.md`](../06-pruebas-validacion/plan-pruebas.md)) con 2 tenants ficticios antes de abrir comercialmente.

9. **Onboarding del primer cliente piloto** con [`../03-onboarding-cliente/checklist-cliente-nuevo.md`](../03-onboarding-cliente/checklist-cliente-nuevo.md).

---

## 8. Camino de evolución a cluster

Cuando uno o más de estos disparadores se cumpla, migrar al diseño cluster del plan principal:

| Disparador | Acción |
|---|---|
| 5+ clientes en producción | Provisionar 2 servidores adicionales y formar cluster Indexer 3 nodos |
| EPS sostenido > 500 | Separar Manager del Indexer en host distinto |
| Heap del Indexer > 75% sostenido | Añadir 2º nodo Indexer y rebalancear |
| Cliente con compliance ENS Alta | Stack dedicado para ese cliente (modelo C del plan) |
| Caída del nodo único > 30 min | Inaceptable comercialmente — migrar a cluster YA |

La migración de single-node a cluster es **no disruptiva** si se hace correctamente: añadir nodos uno a uno, esperar rebalanceo, retirar el `discovery.type: single-node` y configurar `discovery.seed_hosts`.

---

## 9. Riesgos asumidos en este MVP

Documentar y comunicar internamente:

- **Single point of failure** del nodo Wazuh: caída = caída del SOC para todos los clientes piloto.
- **Sin réplica de datos en tiempo real**: dependemos al 100% de los snapshots diarios. RPO = 24h.
- **Capacidad limitada**: no aceptar clientes Gold ni con >300 endpoints hasta migrar a cluster.
- **Sin HA del Dashboard**: si cae, los analistas no pueden trabajar hasta restaurar.

Estos riesgos son **aceptables para fase MVP/piloto** con clientes informados, **inaceptables** para servicio comercial estable. Migración a cluster antes de superar los 5 clientes.

---

## 10. Coste mensual estimado MVP

| Concepto | €/mes aprox |
|---|---|
| gl-wazuh-01 CCX33 | 60 |
| Volume 200 GB | 8 |
| Object Storage 1 TB (snapshots) | 5 |
| Tráfico extra (estimado <10 TB) | 0 (incluido) |
| **Total infra Wazuh** | **~75 €/mes** |

Comparado con un cliente que paga ~500-2000 €/mes por servicio MSSP, el margen es muy holgado incluso con un solo cliente.
