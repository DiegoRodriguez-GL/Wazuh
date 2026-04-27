# Fase 2 — Instalación del Wazuh Indexer Cluster

> Instalación de un cluster OpenSearch (3 nodos) usando el **installation assistant** de Wazuh 4.14.5. Este componente es la base de almacenamiento; debe instalarse **antes** que manager y dashboard.

---

## 1. Generación de configuración y certificados (en wzi-1)

### 1.1 Descargar el installation assistant

```bash
cd /root
curl -sO https://packages.wazuh.com/4.14/wazuh-install.sh
curl -sO https://packages.wazuh.com/4.14/config.yml
```

### 1.2 Editar `config.yml` con los datos del cluster

```yaml
nodes:
  indexer:
    - name: wzi-1
      ip: 10.20.0.20
    - name: wzi-2
      ip: 10.20.0.21
    - name: wzi-3
      ip: 10.20.0.22

  server:
    - name: wzm-master
      ip: 10.20.0.10
      node_type: master
    - name: wzm-worker-1
      ip: 10.20.0.11
      node_type: worker
    - name: wzm-worker-2
      ip: 10.20.0.12
      node_type: worker

  dashboard:
    - name: wzd-1
      ip: 10.20.0.30
    - name: wzd-2
      ip: 10.20.0.31
```

### 1.3 Generar certificados de toda la flota

```bash
sudo bash wazuh-install.sh --generate-config-files
```

Esto genera `wazuh-install-files.tar` con:
- Certificados para cada nodo (cert + key + CA).
- Contraseñas iniciales en `wazuh-passwords.txt`.

### 1.4 Distribuir el tarball a todos los nodos

```bash
for h in wzi-1 wzi-2 wzi-3 wzm-master wzm-worker-1 wzm-worker-2 wzd-1 wzd-2; do
  scp wazuh-install-files.tar root@${h}.gl.lan:/root/
done
```

> ⚠️ **Custodia del tarball**: contiene claves privadas y passwords. Tras instalación, guardar copia en Vault y borrar de los hosts.

---

## 2. Instalación del primer nodo Indexer (wzi-1)

```bash
# en wzi-1
cd /root
curl -sO https://packages.wazuh.com/4.14/wazuh-install.sh
sudo bash wazuh-install.sh --wazuh-indexer wzi-1
```

Verifica que el servicio arranca:

```bash
sudo systemctl status wazuh-indexer
ss -tlnp | grep -E '9200|9300'
```

---

## 3. Instalación de los nodos restantes (wzi-2, wzi-3)

En cada uno:

```bash
cd /root
curl -sO https://packages.wazuh.com/4.14/wazuh-install.sh
# El tarball wazuh-install-files.tar ya está copiado
sudo bash wazuh-install.sh --wazuh-indexer wzi-2   # cambia por wzi-3 en el otro
```

---

## 4. Arrancar el cluster (desde cualquier nodo Indexer)

```bash
sudo bash wazuh-install.sh --start-cluster
```

Esto carga la configuración de seguridad inicial. **Hacer SOLO UNA VEZ.**

---

## 5. Verificación del cluster

Recuperar el password de admin:

```bash
sudo tar -xOf wazuh-install-files.tar wazuh-install-files/wazuh-passwords.txt | grep -A1 'username: admin'
```

Probar:

```bash
ADMIN_PWD='<el password>'
curl -k -u "admin:${ADMIN_PWD}" https://10.20.0.20:9200/_cluster/health?pretty
```

Salida esperada:

```json
{
  "cluster_name" : "wazuh-cluster",
  "status" : "green",
  "number_of_nodes" : 3,
  "number_of_data_nodes" : 3,
  ...
}
```

Lista de nodos:

```bash
curl -k -u "admin:${ADMIN_PWD}" https://10.20.0.20:9200/_cat/nodes?v
```

Debe mostrar 3 nodos con sus roles.

---

## 6. Cambiar password de admin

El password generado por el assistant es seguro pero único. Tras validar el cluster, cambiar:

```bash
cd /usr/share/wazuh-indexer/plugins/opensearch-security/tools
sudo OPENSEARCH_JAVA_HOME=/usr/share/wazuh-indexer/jdk \
  ./wazuh-passwords-tool.sh -u admin -p <NUEVO_PWD_LARGO_ALEATORIO>
```

Guardar el nuevo password en Vault:

```bash
vault kv put secret/wazuh/indexer/admin password=<NUEVO_PWD>
```

---

## 7. Tuning post-instalación del Indexer

### 7.1 Heap size (50% de RAM, máximo 32 GB)

`/etc/wazuh-indexer/jvm.options.d/heap.options`:

```
-Xms16g
-Xmx16g
```

(En nodos con 32 GB RAM. Si tienes más RAM, NO subir heap por encima de 32 GB — es contraproducente, mejor dejar más caché de SO.)

Reiniciar:

```bash
sudo systemctl restart wazuh-indexer
```

### 7.2 Roles de nodo separados (en escala M/L)

En escala S los 3 nodos son `cluster_manager` + `data` + `ingest`. A partir de escala M, separar:

`/etc/wazuh-indexer/opensearch.yml`:

```yaml
node.roles: ["cluster_manager"]   # solo en algunos nodos
# o
node.roles: ["data", "ingest"]    # en otros
```

### 7.3 Habilitar audit log

```yaml
plugins.security.audit.type: internal_opensearch
plugins.security.audit.config.disabled_rest_categories: NONE
```

---

## 8. Configurar repositorio de snapshots (MinIO/S3)

Pre-requisito: MinIO desplegado en cluster aparte (3 nodos), bucket `wazuh-snapshots` creado.

### 8.1 Configurar credenciales S3 en cada nodo Indexer

```bash
cd /usr/share/wazuh-indexer
sudo bin/opensearch-keystore add s3.client.default.access_key   # introducir access key
sudo bin/opensearch-keystore add s3.client.default.secret_key   # introducir secret
sudo systemctl restart wazuh-indexer
```

### 8.2 Registrar repositorio

```bash
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://10.20.0.20:9200/_snapshot/greenlock-snapshots" \
  -H 'Content-Type: application/json' -d '{
    "type": "s3",
    "settings": {
      "bucket": "wazuh-snapshots",
      "endpoint": "http://10.20.0.44:9000",
      "protocol": "http",
      "path_style_access": "true",
      "compress": true,
      "max_restore_bytes_per_sec": "200mb"
    }
}'
```

### 8.3 Programar snapshots automáticos (SLM)

```bash
curl -k -u "admin:${ADMIN_PWD}" -X PUT \
  "https://10.20.0.20:9200/_plugins/_sm/policies/wazuh-daily" \
  -H 'Content-Type: application/json' -d '{
    "description": "Daily Wazuh snapshot",
    "creation": {
      "schedule": { "cron": { "expression": "0 2 * * *", "timezone": "Europe/Madrid" } },
      "time_limit": "1h"
    },
    "deletion": {
      "schedule": { "cron": { "expression": "0 4 * * *", "timezone": "Europe/Madrid" } },
      "condition": { "max_age": "30d", "min_count": 14 },
      "time_limit": "1h"
    },
    "snapshot_config": {
      "indices": "wazuh-*",
      "repository": "greenlock-snapshots",
      "ignore_unavailable": "true",
      "include_global_state": "true"
    }
}'
```

Detalles completos en [`../04-operacion/backup-restore.md`](../04-operacion/backup-restore.md).

---

## 9. Aplicar plantillas e ISM

Cargar la política ISM base (recomendada) y los templates de índice — ver [`../04-operacion/ism-policies.json`](../04-operacion/ism-policies.json).

---

## Validación final

- [ ] `_cluster/health` → status `green`
- [ ] 3 nodos visibles en `_cat/nodes`
- [ ] Password admin cambiado y guardado en Vault
- [ ] Heap configurado a ~50% RAM
- [ ] Repositorio de snapshots probado (`POST _snapshot/greenlock-snapshots/_verify`)
- [ ] SLM activo (`GET _plugins/_sm/policies`)
- [ ] Audit log habilitado

✅ Una vez validado → continuar a [`03-instalacion-server-cluster.md`](03-instalacion-server-cluster.md).
