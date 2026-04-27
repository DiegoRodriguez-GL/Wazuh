# Dimensionado de hardware

Basado en la documentación oficial de Wazuh 4.14 y experiencia de despliegues MSSP.

---

## Variables que determinan el dimensionado

1. **Nº de agentes activos** (clientes × endpoints/cliente).
2. **EPS (Events Per Second)** medio y pico.
3. **Tasa de alertas/día** (típicamente 0.5–5% de eventos generan alerta).
4. **Política de retención** (días en hot, en warm/cold, en delete).
5. **Funcionalidades activas** por agente (FIM, SCA, Vuln Detection, Active Response, AWS/Azure modules).

### Estimación rápida

- Endpoint de oficina típico (Windows + FIM ligero): **~0.5 EPS** sostenido, picos de 5 EPS.
- Servidor Linux con auditd + FIM intenso: **~5–20 EPS**.
- 1 agente medio MSSP ≈ **1 EPS** sostenido, ~50 alertas/día.

Para 2.000 agentes:
- ~2.000 EPS sostenido (172 M eventos/día)
- ~100.000 alertas/día
- ~25 GB/día de datos en indexer (depende de FIM)

---

## Sizing recomendado por escala

### Escala XS — Piloto / Demo (≤200 agentes, 1-2 clientes)

| Componente | vCPU | RAM | Disco | Notas |
|---|---|---|---|---|
| All-in-one | 8 | 16 GB | 200 GB SSD | Solo para PoC, NO producción |

### Escala S — MSSP inicial (hasta 2.000 agentes, ~10 clientes) **← recomendado para arrancar**

| Componente | Nodos | vCPU/nodo | RAM/nodo | Disco/nodo | Total |
|---|---|---|---|---|---|
| Wazuh Manager | 3 (1 master + 2 worker) | 8 | 16 GB | 200 GB SSD | 24 vCPU / 48 GB |
| Wazuh Indexer | 3 | 8 | 32 GB | 1 TB NVMe | 24 vCPU / 96 GB |
| Wazuh Dashboard | 2 | 4 | 8 GB | 100 GB SSD | 8 vCPU / 16 GB |
| TheHive + Cortex | 1 | 4 | 16 GB | 500 GB SSD | |
| Shuffle | 1 | 4 | 8 GB | 100 GB SSD | |
| MinIO | 3 | 4 | 8 GB | 4 TB HDD | Para snapshots |
| Prometheus + Grafana | 1 | 4 | 8 GB | 200 GB SSD | |
| Vault | 1 (o 3 HA) | 2 | 4 GB | 50 GB SSD | |
| WireGuard concentradores | 2 | 2 | 4 GB | 50 GB | |
| Bastión SSH | 1 | 2 | 4 GB | 50 GB | |
| **TOTAL** | **18 VMs** | **~80 vCPU** | **~210 GB RAM** | **~16 TB** | |

Equivale a **3-4 hipervisores físicos** con ~32 vCPU y 128 GB RAM cada uno, o despliegue cloud equivalente.

### Escala M — MSSP en crecimiento (5.000–10.000 agentes, 30-50 clientes)

| Componente | Nodos | vCPU/nodo | RAM/nodo | Disco/nodo |
|---|---|---|---|---|
| Wazuh Manager | 5 (1 master + 4 worker) | 16 | 32 GB | 500 GB SSD |
| Wazuh Indexer | 5 (3 cluster_manager + data) | 16 | 64 GB | 4 TB NVMe |
| Wazuh Indexer (warm tier) | 3 | 8 | 32 GB | 16 TB HDD |
| Wazuh Dashboard | 2 | 8 | 16 GB | 100 GB |
| MinIO | 4-6 | 8 | 16 GB | 20 TB |

### Escala L — MSSP grande (25.000+ agentes, 100+ clientes)

A esta escala se recomienda **multi-cluster regional** (un cluster por geografía / por tier de cliente) en lugar de seguir escalando verticalmente un único cluster.

---

## Almacenamiento detallado

### Cálculo de retención

```
Tamaño_diario_indexer = Nº_agentes × EPS_medio × tamaño_evento × 86400 × ratio_compresión
```

Aproximación práctica:
- **Eventos en disco** ≈ 1 KB/evento (sin compresión)
- **Compresión OpenSearch** ≈ 5x
- **Réplicas** ×2 (1 primaria + 1 réplica)

Ejemplo escala S (2.000 agentes):
- Eventos/día = 2.000 × 1 EPS × 86.400 ≈ 172 M eventos
- Datos brutos = 172 GB/día
- Tras compresión = ~35 GB/día
- Con réplica = **~70 GB/día**
- Retención 90 días caliente = **6.3 TB**
- Retención 1 año fría (S3/MinIO) = **25 TB** comprimida

Por eso los Indexer de la escala S llevan 1 TB cada uno (3 TB cluster) → suficiente para ~30-45 días caliente. Lo demás se mueve a snapshots fríos vía ISM.

### Política de retención recomendada

| Fase | Edad | Ubicación | Replicas | Acceso |
|---|---|---|---|---|
| Hot | 0-30 días | Indexer NVMe | 1 réplica | Búsqueda inmediata |
| Warm | 30-90 días | Indexer HDD (si hay tier) | 0 réplicas, read-only | Búsqueda lenta |
| Cold | 90-365 días | Snapshot en MinIO/S3 | — | Restore bajo demanda |
| Delete | >365 días | — | — | Borrado automático |

Política completa en [`../04-operacion/ism-policies.json`](../04-operacion/ism-policies.json).

---

## Red

### Ancho de banda estimado

- **Por agente**: ~5–20 KB/min sostenido = ~1–3 Kbps por agente.
- **2.000 agentes** ≈ **6 Mbps** sostenido, picos de 20-50 Mbps.
- **WAN del cliente al concentrador VPN** debe soportar al menos el doble del pico (12-100 Mbps según cliente).
- **WAN de GreenLock**: dimensionar para **suma de todos los clientes**. Para escala S → 1 Gbps simétrico mínimo.

### Latencia

- Latencia agente↔manager hasta ~200 ms es tolerable.
- Más de 500 ms → empieza a haber retransmisiones y backlog en agente.

---

## Cloud vs On-prem (comparativa orientativa, no precios reales)

| Aspecto | On-prem | Cloud (AWS/Azure/GCP) | Cloud privada (OVH/Stackit/Aruba) |
|---|---|---|---|
| CAPEX inicial | Alto | Bajo | Medio |
| OPEX | Bajo | Alto (egress, storage) | Medio |
| Control / soberanía | Total | Limitado (CLOUD Act) | Alto si UE |
| Time-to-deploy | Lento | Rápido | Medio |
| Compliance ENS / RGPD estricto | Más fácil | Más difícil | Razonable |
| Escalabilidad puntual | Limitada | Excelente | Buena |

**Recomendación GreenLock:** comenzar en **cloud privada UE** (Stackit, OVHcloud, Aruba, Ionos) para acelerar time-to-market. Migrar a on-prem propio si la escala lo justifica (>50 clientes).

---

## Cálculo de coste mensual orientativo (escala S)

> **Estos son rangos de mercado de referencia abril 2026, NO presupuestos reales. Solicitar ofertas concretas.**

| Concepto | Coste mensual aproximado |
|---|---|
| 18 VMs en cloud privada UE (~80 vCPU, 210 GB RAM, 16 TB) | 1.500 – 3.500 € |
| Tráfico WAN (~5-10 TB/mes egress) | 100 – 500 € |
| Backups y snapshots (S3 / cold) | 50 – 200 € |
| Soporte profesional Wazuh Inc. (recomendado) | bajo demanda |
| Licencias SO (si RHEL en lugar de Rocky/Ubuntu) | 200 – 800 € |
| Certificados públicos (subdominios cliente) | 0 – 100 € (LE gratis, comercial 100/año) |
| **Total CAPEX/OPEX cloud** | **~2.000-4.500 € / mes** |

Coste personal (1 infra + 2 SOC + 1 AM compartido): bloque dominante del OPEX, no incluido aquí.

---

## Hoja de cálculo de capacity (referencia)

Mantener en [`../04-operacion/capacity-planning.xlsx`](../04-operacion/capacity-planning.xlsx) (a crear) con:
- Nº agentes activos por cliente y total
- EPS medio por cliente (medido en producción tras 2 semanas)
- GB/día generados (alertas + archives)
- Espacio libre en cada nodo Indexer
- Forecast a 3, 6, 12 meses
- Alertas Prometheus si el uso supera el 70% (umbral de planificación de ampliación)
