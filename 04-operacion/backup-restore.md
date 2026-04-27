# Backup y restore

> **Principio rector**: un backup que no se ha probado restaurando NO es un backup. Probar restore mensual sobre entorno aislado.

---

## 1. Qué hay que respaldar

| Componente | Contenido | Frecuencia | Ubicación |
|---|---|---|---|
| **Wazuh Indexer** | Índices `wazuh-*` + estado del cluster + config seguridad | Diaria (snapshot SLM) | MinIO bucket `wazuh-snapshots` |
| **Wazuh Manager** | `/var/ossec/etc/` (config, reglas, decoders, listas, autorizaciones) | Cada cambio (commit Git) + diaria (rsync) | Repo IaC + MinIO |
| **Wazuh Manager** | `/var/ossec/queue/` (estado interno) | Diaria | MinIO |
| **Configs nodos** | `/etc/wazuh-indexer/`, `/etc/wazuh-dashboard/` | Tras cada cambio | Repo IaC |
| **Vault** | Backup completo encriptado | Diaria | Almacén separado (S3 distinto, encriptado por GPG team key) |
| **PKI (step-ca)** | CA root + intermediate keys, base de datos | Tras cada emisión | Almacén bajo HSM/Vault |
| **HAProxy / Nginx LB** | Config | Cada cambio | Repo IaC |
| **Ansible IaC** | Repo Git | Continuo (push) | GitHub/GitLab privado + mirror |
| **Auditoría** | Audit log Indexer, syslog bastión | 365 días, integridad protegida | Almacén WORM (Wormkit / S3 Object Lock) |

---

## 2. Política de retención de snapshots

| Tipo | Frecuencia | Retención |
|---|---|---|
| **Hourly** (incremental) | cada 6h, 4 al día | 7 días |
| **Daily** (snapshot completo) | 02:00 cada día | 30 días |
| **Weekly** | domingo 03:00 | 12 semanas |
| **Monthly** | día 1 a las 04:00 | 12 meses |
| **Yearly** | 1 enero 05:00 | 7 años (compliance) |

Configuración en SLM (Snapshot Lifecycle Management) del Indexer.

---

## 3. Configurar repositorio MinIO + snapshots

### 3.1 Desplegar MinIO en cluster (ya en arquitectura)

3 nodos MinIO en modo distributed con erasure coding:

```bash
# En cada nodo MinIO
sudo mkdir -p /data/minio/{1,2,3,4}
docker run -d --name minio \
  -p 9000:9000 -p 9001:9001 \
  -e MINIO_ROOT_USER=greenlock-admin \
  -e MINIO_ROOT_PASSWORD=$(vault kv get -field=password secret/minio/root) \
  -v /data/minio:/data \
  --restart unless-stopped \
  quay.io/minio/minio server \
  http://10.20.0.4{4,5,6}/data/{1...4} \
  --console-address ":9001"
```

Crear bucket vía `mc`:

```bash
mc alias set greenlock http://10.20.0.44:9000 greenlock-admin <pwd>
mc mb greenlock/wazuh-snapshots
mc anonymous set download greenlock/wazuh-snapshots   # NO, mejor read autenticado
mc admin user add greenlock wazuh-snap-rw <pwd-snap>
mc admin policy attach greenlock readwrite --user wazuh-snap-rw
```

### 3.2 Registrar el repositorio en el Indexer

Ya hecho en [`02-instalacion-indexer-cluster.md`](../02-instalacion/02-instalacion-indexer-cluster.md), sección 8.

### 3.3 SLM policies por frecuencia

```bash
ADMIN_PWD=$(vault kv get -field=password secret/wazuh/indexer/admin)

# Daily
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://wzi-1:9200/_plugins/_sm/policies/wazuh-daily" \
  -H 'Content-Type: application/json' -d @- <<'JSON'
{
  "description": "Daily snapshot",
  "creation": {
    "schedule": { "cron": { "expression": "0 2 * * *", "timezone": "Europe/Madrid" } },
    "time_limit": "2h"
  },
  "deletion": {
    "schedule": { "cron": { "expression": "0 4 * * *", "timezone": "Europe/Madrid" } },
    "condition": { "max_age": "30d", "min_count": 30 }
  },
  "snapshot_config": {
    "indices": "wazuh-*",
    "repository": "greenlock-snapshots",
    "ignore_unavailable": "true",
    "include_global_state": "true"
  }
}
JSON

# Weekly
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://wzi-1:9200/_plugins/_sm/policies/wazuh-weekly" \
  -H 'Content-Type: application/json' -d @- <<'JSON'
{
  "creation": { "schedule": { "cron": { "expression": "0 3 * * 0", "timezone": "Europe/Madrid" } } },
  "deletion": { "schedule": { "cron": { "expression": "0 5 * * 0", "timezone": "Europe/Madrid" } },
    "condition": { "max_age": "84d" } },
  "snapshot_config": {
    "indices": "wazuh-*",
    "repository": "greenlock-snapshots",
    "include_global_state": "true"
  }
}
JSON

# Monthly y Yearly: mismo patrón con cron "0 4 1 * *" y "0 5 1 1 *"
```

---

## 4. Backup del Indexer Security State (CRÍTICO)

El estado del plugin de seguridad (usuarios, roles, mappings, tenants) NO se incluye en los snapshots normales si no se exporta explícitamente.

Cron diario en `wzi-1`:

```bash
#!/bin/bash
# /usr/local/bin/backup-indexer-security.sh
set -euo pipefail

DATE=$(date +%Y%m%d-%H%M)
BACKUP_DIR="/var/backups/indexer-security"
mkdir -p "$BACKUP_DIR"

cd /usr/share/wazuh-indexer/plugins/opensearch-security/tools

OPENSEARCH_JAVA_HOME=/usr/share/wazuh-indexer/jdk \
./securityadmin.sh \
    -backup "$BACKUP_DIR/$DATE" \
    -icl -nhnv \
    -cacert /etc/wazuh-indexer/certs/root-ca.pem \
    -cert /etc/wazuh-indexer/certs/admin.pem \
    -key /etc/wazuh-indexer/certs/admin-key.pem

# Cifrar y enviar a MinIO
tar czf - -C "$BACKUP_DIR" "$DATE" | \
    gpg --encrypt --recipient backups@greenlock.com | \
    mc pipe greenlock/wazuh-snapshots/security-state/${DATE}.tar.gz.gpg

# Mantener 30 días localmente
find "$BACKUP_DIR" -mtime +30 -delete
```

Crontab:

```
0 1 * * * /usr/local/bin/backup-indexer-security.sh >> /var/log/backup-security.log 2>&1
```

---

## 5. Backup de Wazuh Managers

```bash
#!/bin/bash
# /usr/local/bin/backup-wazuh-manager.sh
set -euo pipefail

DATE=$(date +%Y%m%d-%H%M)
HOSTNAME=$(hostname -s)

# Detener servicios para snapshot consistente (en cluster, parar uno a la vez)
systemctl stop wazuh-manager filebeat

tar czf "/tmp/wazuh-manager-${HOSTNAME}-${DATE}.tar.gz" \
    /var/ossec/etc \
    /var/ossec/queue/agents-timestamp \
    /var/ossec/queue/agentinfo \
    /var/ossec/queue/rids

systemctl start wazuh-manager filebeat

# Cifrar y subir
gpg --encrypt --recipient backups@greenlock.com "/tmp/wazuh-manager-${HOSTNAME}-${DATE}.tar.gz"
mc cp "/tmp/wazuh-manager-${HOSTNAME}-${DATE}.tar.gz.gpg" \
    "greenlock/wazuh-snapshots/manager/${HOSTNAME}/"

rm -f "/tmp/wazuh-manager-${HOSTNAME}-${DATE}.tar.gz"*
```

Cron escalonado para no parar todo el cluster a la vez:

```
0 1 * * * root /usr/local/bin/backup-wazuh-manager.sh   # en wzm-master
30 1 * * * root /usr/local/bin/backup-wazuh-manager.sh  # en wzm-worker-1
0 2 * * * root /usr/local/bin/backup-wazuh-manager.sh   # en wzm-worker-2
```

---

## 6. Backup de Vault

```bash
# /usr/local/bin/backup-vault.sh
vault operator raft snapshot save /tmp/vault-$(date +%F).snap
gpg --encrypt --recipient backups@greenlock.com /tmp/vault-$(date +%F).snap
mc cp /tmp/vault-$(date +%F).snap.gpg greenlock-offsite/vault-backups/
shred -u /tmp/vault-*.snap*
```

> Vault backups van a un **bucket distinto** (idealmente otro proveedor) para evitar que un compromiso del entorno principal acceda también a Vault.

---

## 7. Restore — procedimientos

### 7.1 Restore de un índice perdido (caso común)

```bash
# Listar snapshots disponibles
curl -k -u "admin:${ADMIN_PWD}" \
  "https://wzi-1:9200/_snapshot/greenlock-snapshots/_all?pretty"

# Cerrar el índice si existe parcialmente
curl -k -u "admin:${ADMIN_PWD}" -X POST \
  "https://wzi-1:9200/wazuh-alerts-acme-2026.04.01/_close"

# Restaurar
curl -k -u "admin:${ADMIN_PWD}" -X POST \
  "https://wzi-1:9200/_snapshot/greenlock-snapshots/wazuh-daily-2026.04.02-abcd/_restore" \
  -H 'Content-Type: application/json' \
  -d '{
    "indices": "wazuh-alerts-acme-2026.04.01",
    "ignore_unavailable": true,
    "include_global_state": false,
    "rename_pattern": "(.+)",
    "rename_replacement": "restored-$1"
  }'
```

### 7.2 Restore completo del cluster Indexer (DR)

> Asume nodos nuevos instalados con la misma versión Wazuh.

1. **Reinstalar Indexer** en los 3 nuevos nodos (Fase 2).
2. **Restaurar el security state**:

```bash
gpg --decrypt < security-state-2026.04.27.tar.gz.gpg | tar xzf - -C /tmp/restore/

cd /usr/share/wazuh-indexer/plugins/opensearch-security/tools
sudo ./securityadmin.sh \
    -cd /tmp/restore/2026.04.27/ \
    -icl -nhnv \
    -cacert /etc/wazuh-indexer/certs/root-ca.pem \
    -cert /etc/wazuh-indexer/certs/admin.pem \
    -key /etc/wazuh-indexer/certs/admin-key.pem
```

3. **Registrar el repositorio** de snapshots de nuevo.
4. **Restaurar todos los snapshots** uno a uno (más reciente primero).

### 7.3 Restore de un Wazuh Manager

```bash
# Detener el manager
systemctl stop wazuh-manager filebeat

# Recuperar el backup
mc cp greenlock/wazuh-snapshots/manager/wzm-master/wazuh-manager-wzm-master-20260427-0100.tar.gz.gpg /tmp/
gpg --decrypt /tmp/wazuh-manager-wzm-master-20260427-0100.tar.gz.gpg > /tmp/restore.tar.gz

# Extraer
tar xzf /tmp/restore.tar.gz -C /

# Permisos
chown -R root:wazuh /var/ossec/etc
chmod -R 750 /var/ossec/etc

# Reiniciar
systemctl start wazuh-manager filebeat

# Validar
/var/ossec/bin/cluster_control -l
```

### 7.4 Restore de Vault

```bash
vault operator raft snapshot restore vault-2026.04.27.snap
```

Esto requiere que el cluster Vault esté inicializado pero vacío.

---

## 8. Pruebas de restore (mensual obligatorio)

**3er sábado de cada mes**, en entorno aislado:

1. Levantar VMs frescas (Terraform/Ansible).
2. Restaurar último snapshot del Indexer.
3. Validar:
   - Cluster verde
   - Índices de los 5 mayores clientes presentes
   - Búsquedas devuelven datos
   - Audit log accesible
4. Restaurar 1 manager.
5. Validar reglas y agent groups.
6. Documentar tiempo total y problemas en `04-operacion/restore-tests/YYYY-MM.md`.
7. Tear down.

> Si en la prueba mensual el restore tarda >2h o falla algún paso, **es un incidente operativo** y bloquea el siguiente alta de cliente hasta arreglarlo.

---

## 9. Plan de DR (Disaster Recovery)

| Escenario | RTO objetivo | RPO objetivo | Procedimiento |
|---|---|---|---|
| Caída de un nodo Indexer | <5 min | 0 | Auto (cluster sigue funcionando) |
| Caída de un manager (worker) | <5 min | 0 | Auto (agentes reconectan a otros) |
| Pérdida de un manager (master) | <30 min | <1h | Promoción de worker, restore config |
| Pérdida total del Indexer cluster | <4h | <24h | Reinstall + restore SLM |
| Pérdida total del DC primario | <12h | <24h | DR site (si existe), reinstall + restore |
| Compromiso de Vault | <24h | depende | Re-key todo, rotación masiva |

Definir DR site: VM mínimo en otro DC con snapshots replicados, capaz de levantar versión reducida con managers + 1 indexer.

---

## 10. Inmutabilidad y protección anti-ransomware

- **MinIO con Object Lock** (WORM mode) → snapshots no se pueden borrar antes de retención.
- **Cuenta dedicada** para snapshots, sin permisos de delete (solo write).
- **Bucket separado off-site** (otro proveedor) con replicación.
- **Llaves de cifrado** en HSM/Vault, no en disco de los hosts respaldados.
- **Tabletop exercise anual** simulando ransomware.
