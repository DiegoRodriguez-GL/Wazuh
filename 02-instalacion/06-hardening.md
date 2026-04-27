# Fase 6 — Hardening de la plataforma

> La plataforma Wazuh es la que ve los logs de los clientes. Un compromiso aquí = compromiso de N clientes. Hardening obsesivo es obligatorio.

---

## 1. Modelo de amenazas (resumen)

| Vector | Ejemplo | Mitigación principal |
|---|---|---|
| Exposición de servicios sensibles | 9200, 5601, 55000 a Internet | Firewall + VPN + bastión |
| Compromiso de credenciales admin | Phishing a un sysadmin | MFA + Vault + rotación |
| Compromiso de un agente cliente | Atacante en oficina cliente | VPN, rate limiting, validación de eventos |
| Escalada por bug en Wazuh | CVE en authd o indexer | Patching mensual + soporte Wazuh Inc. |
| Insider GreenLock | Analista deshonesto | Audit log, JIT, segregación de funciones |
| Ataque a la cadena de suministro | Update Wazuh malicioso | GPG verify + repo mirror interno |

---

## 2. SO — CIS Linux Benchmark Level 1 (mínimo)

Aplicar vía Ansible role `dev-sec.os-hardening` o equivalente:

- Servicios innecesarios deshabilitados (avahi, cups, telnet...)
- Particionado correcto: `/tmp` y `/var/tmp` en partición separada con `nodev,nosuid,noexec`
- Permisos correctos en `/etc/passwd`, `/etc/shadow`, `/boot`
- AIDE o tripwire para FIM del propio host (irónico pero necesario)
- Auditd con reglas STIG/CIS

```bash
sudo ansible-galaxy collection install dev-sec.os-hardening
```

`hardening.yml`:

```yaml
- hosts: wazuh_all
  become: true
  roles:
    - dev-sec.os_hardening
    - dev-sec.ssh_hardening
```

Repetir cada vez que se aprovisione un nodo nuevo.

---

## 3. SSH

`/etc/ssh/sshd_config`:

```
Port 22
Protocol 2
PermitRootLogin no
PasswordAuthentication no
ChallengeResponseAuthentication no
KbdInteractiveAuthentication no
GSSAPIAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
ClientAliveInterval 300
ClientAliveCountMax 2
MaxAuthTries 3
MaxSessions 4
LoginGraceTime 30
AllowUsers ansible greenlock-admin
AllowGroups soc-admins
PermitEmptyPasswords no
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
PermitTunnel no

# Crypto moderno
KexAlgorithms curve25519-sha256@libssh.org,curve25519-sha256,diffie-hellman-group16-sha512
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com
```

Acceso SSH **solo desde bastión**, nunca desde Internet directamente.

---

## 4. Bastión y JIT (just-in-time access)

- VM dedicada `bastion.gl.lan` en VLAN 300.
- Acceso desde Internet solo vía WireGuard SOC.
- WireGuard SOC requiere MFA (TOTP o WebAuthn) — usar `oathkeeper` o `pomerium`.
- SSH del bastión a los nodos vía clave + agent forwarding controlado.
- **JIT**: el acceso de un analista a un nodo se aprueba puntualmente vía pull request o ticket — implementación con `teleport.sh` o `boundary` (HashiCorp).
- Todas las sesiones SSH se graban (asciinema o `auditd` + `pam_tty_audit`).

---

## 5. MFA en el dashboard

OpenSearch Dashboards no incluye MFA. Opciones:

- **Authelia/Authentik delante** del LB del dashboard como reverse proxy con MFA TOTP.
- **Keycloak** con MFA, federando con OpenSearch via SAML o OIDC.

Recomendado: **Keycloak** porque:
- Federa también con SAML hacia los IdP de los clientes.
- Soporta WebAuthn (FIDO2 / Yubikey).
- Centraliza políticas de password.

---

## 6. PKI propia

### 6.1 Desplegar step-ca

```bash
# Sobre VM dedicada step-ca.gl.lan
sudo apt install -y step-ca step-cli
sudo step ca init \
  --name "GreenLock Internal CA" \
  --dns step-ca.gl.lan \
  --address :443 \
  --provisioner admin@greenlock.com
sudo systemctl enable --now step-ca
```

### 6.2 Renovación automática de certs

En cada nodo Wazuh:

```bash
sudo step ca certificate "$(hostname -f)" /etc/wazuh-cluster/cert.pem /etc/wazuh-cluster/key.pem \
  --provisioner admin@greenlock.com --not-after 720h
```

Cron diario:

```cron
0 3 * * * /usr/bin/step ca renew /etc/wazuh-cluster/cert.pem /etc/wazuh-cluster/key.pem --expires-in 168h && systemctl reload wazuh-manager
```

> Importante: los certs de Wazuh Indexer son sensibles; renovaciones requieren `securityadmin.sh` para refrescar.

---

## 7. Vault — endurecimiento

- Vault sealed por defecto, con **5 keys / 3 threshold** (Shamir).
- Auto-unseal vía KMS de cloud provider (Stackit/AWS KMS).
- Audit device habilitado a archivo + syslog.
- Sin UI accesible desde Internet.
- Tokens de servicio con TTL corto (1h) y renovación automática.

```bash
vault audit enable file file_path=/var/log/vault_audit.log
```

---

## 8. Wazuh Indexer — endurecimiento

### 8.1 Cambiar todas las passwords por defecto

```bash
cd /usr/share/wazuh-indexer/plugins/opensearch-security/tools
for user in admin kibanaserver kibanaro logstash readall snapshotrestore; do
  NEW=$(openssl rand -base64 32)
  sudo OPENSEARCH_JAVA_HOME=/usr/share/wazuh-indexer/jdk \
    ./wazuh-passwords-tool.sh -u $user -p "$NEW"
  vault kv put secret/wazuh/indexer/$user password="$NEW"
done
```

### 8.2 Eliminar usuarios demo no usados

```bash
curl -k -u "admin:${ADMIN_PWD}" -X DELETE \
  "https://10.20.0.20:9200/_plugins/_security/api/internalusers/logstash"
curl -k -u "admin:${ADMIN_PWD}" -X DELETE \
  "https://10.20.0.20:9200/_plugins/_security/api/internalusers/readall"
```

### 8.3 Habilitar audit log y exportarlo a un índice protegido

Ya hecho en fase 2. Asegurar que el rol que accede a `.opendistro_security_audit_log-*` es solo del DPO/responsable.

### 8.4 Deshabilitar APIs peligrosas

`/etc/wazuh-indexer/opensearch.yml`:

```yaml
plugins.security.restapi.roles_enabled: ["all_access","security_rest_api_access"]
plugins.security.allow_unsafe_democertificates: false
plugins.security.allow_default_init_securityindex: false
```

---

## 9. Wazuh Manager — endurecimiento

### 9.1 Cambiar passwords API

Ya hecho en fase 3. Rotación cada 90 días.

### 9.2 Restringir IPs que pueden hablar con la API

En `/var/ossec/api/configuration/api.yaml`:

```yaml
host: 10.20.0.10
port: 55000
behind_proxy_server: false
https:
  enabled: true
  key: "server.key"
  cert: "server.crt"
  use_ca: false
logs:
  level: "info"
cors:
  enabled: false
cache:
  enabled: true
  time: 0.750
access:
  max_login_attempts: 5
  block_time: 300
  max_request_per_minute: 300
```

Adicional: bloquear 55000 a todo lo que no sea bastión + Shuffle vía nftables.

### 9.3 Deshabilitar Active Response automático para clientes nuevos

Por defecto toda nueva instalación tiene AR comentado. Solo se habilita por agent group cuando el cliente lo firma.

---

## 10. Wazuh Dashboard — endurecimiento

### 10.1 CSP (Content Security Policy) y headers de seguridad

Si se usa Nginx/HAProxy delante:

```
add_header X-Frame-Options "DENY" always;
add_header X-Content-Type-Options "nosniff" always;
add_header X-XSS-Protection "1; mode=block" always;
add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
add_header Referrer-Policy "no-referrer" always;
add_header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data:;" always;
```

### 10.2 Deshabilitar telemetría externa

`/etc/wazuh-dashboard/opensearch_dashboards.yml`:

```yaml
telemetry.enabled: false
telemetry.optIn: false
newsfeed.enabled: false
```

---

## 11. Logging propio de la plataforma

**TODO log de la plataforma se duplica al SIEM interno (otra instancia Wazuh, separada del MSSP):**

- Logs SSH de bastión y nodos.
- Logs de Vault.
- Audit log del Indexer.
- Logs API Wazuh.
- Logs HAProxy/Nginx.
- Logs WireGuard.
- Cambios en `/var/ossec/etc/`, `/etc/wazuh-indexer/` (FIM).

Esto se hace con un Wazuh agent extra en cada nodo de la plataforma, apuntando a un manager **separado** dedicado a auto-monitorización (lo monta el equipo de seguridad interna, no el SOC del MSSP).

> Esto evita el "ciego del oculista" — el SOC vigila a clientes pero alguien tiene que vigilar al SOC.

---

## 12. Patching y CVEs

- Suscripción al mailing list `wazuh-announcements` para enterarse de releases.
- Suscripción a CVE feeds (NVD, OSV) filtrados por `wazuh`, `opensearch`, `elastic`, kernel.
- Ventana de patching mensual (3er martes), validada en pre-prod antes de prod.
- **Pre-producción**: clon reducido (1 nodo de cada componente) que recibe el upgrade primero.

---

## 13. Backup verificado

Detalles en [`../04-operacion/backup-restore.md`](../04-operacion/backup-restore.md). Aquí solo el principio: **un backup que no se ha probado restaurando NO es un backup**. Probar restore mensual sobre entorno aislado.

---

## 14. Plan de rotación de secretos

Tabla de rotación obligatoria:

| Secreto | Frecuencia | Procedimiento |
|---|---|---|
| Passwords admin Indexer | 90 días | `wazuh-passwords-tool.sh` |
| Password API Wazuh | 90 días | API `PUT /security/users` |
| Cluster key Wazuh | 365 días | requiere downtime, planificar |
| Claves enrollment cliente | 365 días o tras incidente | regenerar y redistribuir |
| Claves WireGuard cliente | 365 días | nueva generación + envío seguro |
| Certificados internos PKI | Auto (step-ca) | Cron diario |

Calendario en `/opt/greenlock/security/rotation-schedule.md` con responsables.

---

## 15. Checklist final de hardening

- [ ] CIS Level 1 aplicado en todos los nodos
- [ ] SSH solo desde bastión, MFA en bastión
- [ ] Passwords default cambiadas y guardadas en Vault
- [ ] Usuarios demo (logstash, readall) eliminados del Indexer
- [ ] Audit log Indexer habilitado y separado
- [ ] Wazuh API restringida a IPs específicas
- [ ] Active Response desactivado por defecto
- [ ] Dashboards con headers CSP/HSTS
- [ ] Telemetría externa deshabilitada
- [ ] Wazuh agents auto-monitorizando la plataforma → manager separado
- [ ] Patching schedule definido y comunicado al equipo
- [ ] Plan de rotación de secretos documentado
- [ ] Restore probado al menos una vez

✅ Plataforma lista para integraciones SOAR ([`../05-soar-integraciones/`](../05-soar-integraciones/)).
