# Fase 3 — Instalación del Wazuh Manager Cluster

> Instala el cluster de Wazuh Managers (1 master + 2 workers). Asume que el [Indexer cluster](02-instalacion-indexer-cluster.md) ya está funcionando.

---

## 1. Instalación del nodo master (wzm-master)

```bash
# en wzm-master
cd /root
# El tarball wazuh-install-files.tar ya está distribuido (Fase 2)
sudo bash wazuh-install.sh --wazuh-server wzm-master
```

El assistant configura automáticamente:
- `/var/ossec/etc/ossec.conf` con la dirección del Indexer cluster.
- Filebeat para enviar alertas y archives al Indexer.
- Certificados TLS.

---

## 2. Instalación de los workers (wzm-worker-1, wzm-worker-2)

En cada worker:

```bash
cd /root
sudo bash wazuh-install.sh --wazuh-server wzm-worker-1   # idem para wzm-worker-2
```

---

## 3. Configurar el cluster Wazuh Manager

En **todos los nodos manager** editar `/var/ossec/etc/ossec.conf`, sección `<cluster>`:

```xml
<cluster>
  <name>greenlock-wazuh</name>
  <node_name>wzm-master</node_name>     <!-- en wzm-master -->
  <!-- <node_name>wzm-worker-1</node_name>   en wzm-worker-1 -->
  <!-- <node_name>wzm-worker-2</node_name>   en wzm-worker-2 -->
  <key>CLAVE_AES_256_HEX_64_CARS</key>  <!-- misma en TODOS los nodos -->
  <node_type>master</node_type>          <!-- worker en los demás -->
  <port>1516</port>
  <bind_addr>0.0.0.0</bind_addr>
  <nodes>
    <node>10.20.0.10</node>              <!-- IP del master -->
  </nodes>
  <hidden>no</hidden>
  <disabled>no</disabled>
</cluster>
```

Generar la clave del cluster (32 bytes hex):

```bash
openssl rand -hex 32
```

Guardar en Vault:

```bash
vault kv put secret/wazuh/manager/cluster_key key=<la_clave>
```

Reiniciar managers en orden: master → workers.

```bash
sudo systemctl restart wazuh-manager
```

Verificar:

```bash
sudo /var/ossec/bin/cluster_control -l
```

Debe listar los 3 nodos con estado `connected`.

---

## 4. Configurar wazuh-authd con password de enrollment

Por defecto authd permite registro **sin password**. Para MSSP es **inaceptable** — cada cliente tendrá su propio password.

### 4.1 Habilitar password de enrollment

En `/var/ossec/etc/ossec.conf` de cada manager:

```xml
<auth>
  <disabled>no</disabled>
  <port>1515</port>
  <use_source_ip>no</use_source_ip>
  <purge>yes</purge>
  <use_password>yes</use_password>
  <ciphers>HIGH:!ADH:!EXP:!MD5:!RC4:!3DES:!CAMELLIA:@STRENGTH</ciphers>
  <ssl_verify_host>no</ssl_verify_host>
  <ssl_manager_cert>etc/sslmanager.cert</ssl_manager_cert>
  <ssl_manager_key>etc/sslmanager.key</ssl_manager_key>
  <ssl_auto_negotiate>no</ssl_auto_negotiate>
</auth>
```

> ⚠️ Esto activa **un solo password global** para todo el manager. Para MSSP queremos password **por cliente**. Hay dos opciones:
>
> **Opción A — passwords por cliente vía API.** Más limpio: usamos la Wazuh API para crear agentes con `agent name` específico y devolvemos las claves al cliente. No hay shared password en absoluto. Es lo recomendado para MSSP.
>
> **Opción B — un manager por cliente con password único** (modelo "stack dedicado"). Solo para clientes premium.

A continuación documentamos la **Opción A** (recomendada).

---

## 5. Modelo de enrollment recomendado para MSSP — Opción A

### Flujo

1. Operador GreenLock ejecuta `crear-agente.sh <slug> <hostname>` (script en [`../03-onboarding-cliente/`](../03-onboarding-cliente/)).
2. El script llama a la Wazuh API:

```bash
curl -k -u $API_USER:$API_PWD -X POST \
  "https://wzm-master:55000/agents" \
  -H 'Content-Type: application/json' -d '{
    "name": "ACME-LAPTOP-042",
    "ip": "any"
  }'
```

3. La API devuelve el `agent_id` y `key`.
4. El script asigna el agente al grupo del cliente:

```bash
curl -k -u $API_USER:$API_PWD -X PUT \
  "https://wzm-master:55000/agents/$AGENT_ID/group/customer-acme"
```

5. La key se entrega al cliente vía canal seguro (link Vault con TTL, GPG, etc.). El instalador del cliente la inyecta en `/var/ossec/etc/client.keys`.

### Ventajas
- Sin password compartida nunca expuesta al endpoint.
- Trazabilidad total (quién creó cada agente).
- Permite asignar grupo y labels en el momento del registro.
- Podemos forzar el agent ID al rango del cliente.

### Implementación: scripts en [`../03-onboarding-cliente/scripts/`](../03-onboarding-cliente/) (creados en fase de onboarding).

---

## 6. Configurar reenvío al Indexer (Filebeat)

Ya configurado por el assistant, pero verificar `/etc/filebeat/filebeat.yml`:

```yaml
output.elasticsearch:
  hosts: ["https://10.20.0.20:9200", "https://10.20.0.21:9200", "https://10.20.0.22:9200"]
  protocol: https
  username: admin
  password: ${ADMIN_PWD}
  ssl.certificate_authorities: ["/etc/filebeat/certs/root-ca.pem"]
  ssl.certificate: "/etc/filebeat/certs/wzm-master.pem"
  ssl.key: "/etc/filebeat/certs/wzm-master-key.pem"
```

Cambiar el password de filebeat → `internal_user filebeat`:

```bash
echo '<NUEVO_PWD>' | sudo filebeat keystore add ELASTICSEARCH_PASSWORD --stdin --force
```

Y actualizar el password de `internal_user kibanaserver` y `filebeat` en el Indexer también.

Probar:

```bash
sudo filebeat test output
sudo systemctl restart filebeat
```

---

## 7. Habilitar reenvío de archives (todos los eventos, no solo alertas)

En `/var/ossec/etc/ossec.conf` (todos los managers):

```xml
<global>
  <jsonout_output>yes</jsonout_output>
  <alerts_log>yes</alerts_log>
  <logall>yes</logall>            <!-- habilita archives en /var/ossec/logs/archives/ -->
  <logall_json>yes</logall_json>
</global>
```

Y en `/etc/filebeat/filebeat.yml`, descomentar el módulo `archives`:

```yaml
filebeat.modules:
  - module: wazuh
    alerts:
      enabled: true
    archives:
      enabled: true   # <-- IMPORTANTE
```

Reiniciar Filebeat. Esto incrementa significativamente el volumen de datos al Indexer — solo activarlo si la retención lo justifica.

---

## 8. Wazuh API — usuario administrativo y RBAC

### 8.1 Cambiar password del usuario `wazuh` (API)

```bash
curl -k -X PUT -u wazuh:wazuh \
  "https://wzm-master:55000/security/users/wazuh" \
  -H 'Content-Type: application/json' -d '{"password":"<NUEVO_PWD>"}'
```

Guardar en Vault: `vault kv put secret/wazuh/api/wazuh password=<...>`.

Repetir para `wazuh-wui`.

### 8.2 Crear usuario de servicio para automatización

```bash
curl -k -u wazuh:<NUEVO_PWD> -X POST \
  "https://wzm-master:55000/security/users" \
  -d '{"username":"automation","password":"<PWD_LARGO>"}'

# Asignar rol administrator (o crear uno custom con permisos mínimos)
curl -k -u wazuh:<NUEVO_PWD> -X POST \
  "https://wzm-master:55000/security/users/<USER_ID>/roles?role_ids=1"
```

Este usuario es el que usarán los scripts de onboarding y los playbooks Ansible.

---

## 9. Crear los grupos base

```bash
# Grupo "all-customers" (sólo para reglas comunes)
sudo /var/ossec/bin/agent_groups -a -g all-customers

# Grupos por tier
for tier in bronze silver gold; do
  sudo /var/ossec/bin/agent_groups -a -g "tier-$tier"
done
```

Los grupos `customer-<slug>` se crean en el onboarding de cada cliente.

---

## 10. Active Response — política inicial

En [`../05-soar-integraciones/`](../05-soar-integraciones/) se detalla SOAR. Aquí solo definimos la postura:

- **NO activar Active Response automático** en clientes hasta que esté explícitamente firmado por contrato.
- Tener AR disponibles pero condicionados a ejecución manual desde dashboard SOC.
- AR comunes a habilitar: `firewall-drop`, `host-deny`, `disable-account`.

---

## Validación final del cluster Manager

- [ ] `cluster_control -l` muestra 3 nodos `connected`
- [ ] Filebeat enviando a Indexer (`filebeat test output`)
- [ ] Logs en `/var/ossec/logs/ossec.log` sin errores recurrentes
- [ ] API responde: `curl -k -u wazuh:<pwd> https://wzm-master:55000/manager/info`
- [ ] Index `wazuh-alerts-4.x-*` poblándose en el Indexer
- [ ] Passwords cambiados y guardados en Vault
- [ ] Cluster key (32 hex) único y en Vault

✅ Continuar a [`04-instalacion-dashboard.md`](04-instalacion-dashboard.md).
