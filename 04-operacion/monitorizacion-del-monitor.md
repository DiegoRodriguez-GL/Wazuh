# Monitorización del monitor

> "Quis custodiet ipsos custodes?" — Si no observamos nuestra propia plataforma, no podremos ofrecer SLA. Esta capa es **interna de GreenLock**, no se exporta al cliente.

---

## 1. Stack

- **Prometheus** (10.20.0.42) — TSDB, scrape
- **Grafana** (mismo host o separado) — visualización + alerting
- **Alertmanager** — routing de alertas a PagerDuty/Slack/email
- **Exporters**:
  - `node_exporter` en cada nodo (CPU/RAM/disco/red)
  - `wazuh-prometheus-exporter` (community) — métricas API Wazuh
  - `opensearch_exporter` — cluster, índices, JVM
  - `haproxy_exporter` — LB
  - `blackbox_exporter` — probes HTTP/TCP

---

## 2. Despliegue Prometheus + Grafana

```yaml
# /etc/prometheus/prometheus.yml
global:
  scrape_interval: 30s
  evaluation_interval: 30s

scrape_configs:
  - job_name: 'node'
    static_configs:
      - targets:
          - 'wzm-master:9100'
          - 'wzm-worker-1:9100'
          - 'wzm-worker-2:9100'
          - 'wzi-1:9100'
          - 'wzi-2:9100'
          - 'wzi-3:9100'
          - 'wzd-1:9100'
          - 'wzd-2:9100'

  - job_name: 'opensearch'
    metrics_path: /_prometheus/metrics
    scheme: https
    tls_config:
      ca_file: /etc/prometheus/certs/root-ca.pem
    basic_auth:
      username: prometheus
      password_file: /etc/prometheus/secrets/opensearch-pwd
    static_configs:
      - targets:
          - 'wzi-1:9200'
          - 'wzi-2:9200'
          - 'wzi-3:9200'

  - job_name: 'wazuh-api'
    metrics_path: /metrics
    static_configs:
      - targets:
          - 'wzm-master:9300'   # exporter en sidecar

  - job_name: 'haproxy'
    static_configs:
      - targets: ['lb-1:9101']

  - job_name: 'blackbox'
    metrics_path: /probe
    params:
      module: [http_2xx]
    static_configs:
      - targets:
          - https://dashboard.gl.lan
          - https://wzm-master:55000/
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: blackbox-exporter:9115

alerting:
  alertmanagers:
    - static_configs:
        - targets: ['alertmanager:9093']

rule_files:
  - /etc/prometheus/rules/*.yml
```

---

## 3. Reglas de alerta esenciales

`/etc/prometheus/rules/wazuh.yml`:

```yaml
groups:
  - name: wazuh-platform
    interval: 30s
    rules:

      # ----- INFRAESTRUCTURA -----
      - alert: NodeDown
        expr: up == 0
        for: 2m
        labels: { severity: critical }
        annotations:
          summary: "Nodo {{ $labels.instance }} caído"
          runbook: "https://docs.greenlock/runbooks/node-down"

      - alert: HighCPU
        expr: 100 - (avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])) * 100) > 85
        for: 10m
        labels: { severity: warning }

      - alert: DiskSpaceLow
        expr: (node_filesystem_avail_bytes / node_filesystem_size_bytes) * 100 < 15
        for: 5m
        labels: { severity: warning }
        annotations:
          summary: "Disco bajo en {{ $labels.instance }}:{{ $labels.mountpoint }} ({{ $value | printf \"%.0f\" }}%)"

      - alert: DiskSpaceCritical
        expr: (node_filesystem_avail_bytes / node_filesystem_size_bytes) * 100 < 5
        for: 1m
        labels: { severity: critical }

      - alert: HighLoad
        expr: node_load5 > (count by (instance) (node_cpu_seconds_total{mode="idle"}) * 1.5)
        for: 10m
        labels: { severity: warning }

      # ----- WAZUH MANAGER -----
      - alert: WazuhManagerDown
        expr: wazuh_manager_status != 1
        for: 2m
        labels: { severity: critical }

      - alert: WazuhClusterUnhealthy
        expr: wazuh_cluster_node_count != 3
        for: 5m
        labels: { severity: critical }

      - alert: AgentsDisconnected
        expr: wazuh_agents_disconnected > 50
        for: 10m
        labels: { severity: warning }
        annotations:
          summary: "{{ $value }} agentes desconectados"

      - alert: HighEventsLag
        expr: wazuh_filebeat_lag_seconds > 300
        for: 5m
        labels: { severity: warning }

      # ----- INDEXER -----
      - alert: ClusterHealthYellow
        expr: opensearch_cluster_status{cluster="wazuh-cluster"} == 1
        for: 15m
        labels: { severity: warning }

      - alert: ClusterHealthRed
        expr: opensearch_cluster_status{cluster="wazuh-cluster"} == 2
        for: 1m
        labels: { severity: critical }

      - alert: IndexerHeapHigh
        expr: opensearch_jvm_mem_heap_used_percent > 85
        for: 15m
        labels: { severity: warning }

      - alert: IndexerSlowSearches
        expr: rate(opensearch_indices_search_query_time_seconds[5m]) > 5
        for: 15m
        labels: { severity: warning }

      # ----- INTERNO -----
      - alert: OrphanAgents
        expr: increase(wazuh_indexer_docs_total{index=~"wazuh-alerts-_orphan-.*"}[15m]) > 0
        for: 1m
        labels: { severity: critical }
        annotations:
          summary: "Eventos llegando a índice _orphan — revisar config de agentes"

      - alert: BackupSLMFailure
        expr: opensearch_sm_failed_snapshots > 0
        for: 5m
        labels: { severity: critical }

      - alert: BackupNotRecent
        expr: time() - opensearch_sm_last_successful_snapshot_timestamp_seconds > 90000
        for: 1h
        labels: { severity: critical }
        annotations:
          summary: "Sin snapshot exitoso en >25h"

      # ----- SLA POR CLIENTE -----
      - alert: CustomerEPSDrop
        expr: |
          (rate(wazuh_events_received_total[15m])
            / on(customer) avg_over_time(rate(wazuh_events_received_total[15m])[7d:1h])) < 0.3
        for: 30m
        labels: { severity: warning }
        annotations:
          summary: "EPS de {{ $labels.customer }} caído >70% vs baseline 7d"
```

---

## 4. Routing de alertas (Alertmanager)

`/etc/alertmanager/alertmanager.yml`:

```yaml
route:
  receiver: 'soc-default'
  group_by: ['alertname', 'instance']
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h

  routes:
    - matchers: [severity="critical"]
      receiver: 'soc-pagerduty'
      continue: true

    - matchers: [alertname="OrphanAgents"]
      receiver: 'platform-team'

    - matchers: [alertname="BackupSLMFailure"]
      receiver: 'platform-team'

receivers:
  - name: 'soc-default'
    slack_configs:
      - api_url: '<webhook-soc>'
        channel: '#soc-platform'
        send_resolved: true

  - name: 'soc-pagerduty'
    pagerduty_configs:
      - service_key: <key>

  - name: 'platform-team'
    email_configs:
      - to: 'platform@greenlock.com'
        headers: { Subject: '[Wazuh-Platform] {{ .CommonAnnotations.summary }}' }

inhibit_rules:
  - source_matchers: [severity="critical"]
    target_matchers: [severity="warning"]
    equal: ['alertname', 'instance']
```

---

## 5. Dashboards Grafana esenciales

Crear y mantener (al menos):

1. **Visión general de la plataforma** — UP/DOWN de cada componente, CPU/RAM/disco, EPS total, agentes activos.
2. **Cluster Wazuh Manager** — sync, queue depth, conexiones agentes, eventos recibidos por nodo.
3. **Cluster Indexer** — health, shards, JVM heap, search latency, índices por tamaño.
4. **Per-tenant** — agentes activos / desconectados, EPS, alertas/hora, top reglas, top hosts (parametrizable por dropdown del slug).
5. **Backups** — éxito/fallo, tamaño, edad del último snapshot exitoso.
6. **Capacity planning** — uso de disco con forecast 30/90 días, EPS con tendencia.
7. **VPN** — peers activos, bytes RX/TX por peer, latencia.

Exportar todos los dashboards como JSON al repo IaC para versionado.

---

## 6. Wazuh agents en los propios nodos de la plataforma

Cada nodo Wazuh (¡incluido el Indexer y el Dashboard!) lleva un **wazuh-agent** apuntando a un **manager separado** (instancia GreenLock-internal-SOC, NO el manager MSSP).

Esto cubre:
- Cambios en `/var/ossec/etc/`
- Cambios en `/etc/wazuh-indexer/`
- Logins SSH y sudo
- Auditd
- Detección de malware en los nodos

Sin esta capa, un atacante que comprometa el manager MSSP puede borrar sus huellas. Con ella, queda un audit log fuera de su alcance.

---

## 7. Métricas SLA reportables al cliente

Cada cliente recibe (mensual o quincenal según tier):

- Disponibilidad de la plataforma (% uptime calculado desde Prometheus).
- Nº de alertas gestionadas por severidad.
- MTTD (mean time to detect) y MTTR (mean time to respond).
- % falsos positivos.
- Cobertura MITRE ATT&CK detectada.
- Cumplimiento de la ventana de SLA acordada.

Se generan automáticamente con Grafana → render PDF + plantilla LaTeX/HTML.
