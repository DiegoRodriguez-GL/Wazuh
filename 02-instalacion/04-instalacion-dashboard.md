# Fase 4 — Instalación del Wazuh Dashboard

> Despliega 2 instancias de Dashboard tras un balanceador, con multi-tenancy habilitado.

---

## 1. Instalación de las instancias (wzd-1, wzd-2)

En cada host:

```bash
cd /root
# tarball ya distribuido
sudo bash wazuh-install.sh --wazuh-dashboard wzd-1   # idem para wzd-2
```

Verifica que arranca:

```bash
sudo systemctl status wazuh-dashboard
ss -tlnp | grep 5601
```

---

## 2. Habilitar multi-tenancy en OpenSearch Dashboards

Editar `/etc/wazuh-dashboard/opensearch_dashboards.yml` en **ambas** instancias:

```yaml
server.host: "0.0.0.0"
server.port: 5601

opensearch.hosts:
  - https://10.20.0.20:9200
  - https://10.20.0.21:9200
  - https://10.20.0.22:9200

opensearch.ssl.verificationMode: certificate
opensearch.ssl.certificateAuthorities: ["/etc/wazuh-dashboard/certs/root-ca.pem"]
opensearch.username: "kibanaserver"
opensearch.password: "${KIBANASERVER_PWD}"

opensearch.requestHeadersWhitelist: ["securitytenant","Authorization"]

# === MULTI-TENANCY ===
opensearch_security.multitenancy.enabled: true
opensearch_security.multitenancy.tenants.enable_global: false
opensearch_security.multitenancy.tenants.enable_private: false
opensearch_security.multitenancy.tenants.preferred: ["Private", "Global"]
opensearch_security.multitenancy.enable_filter: true

opensearch_security.readonly_mode.roles: ["kibana_read_only"]

# === HARDENING ===
server.ssl.enabled: true
server.ssl.certificate: "/etc/wazuh-dashboard/certs/wzd-1.pem"
server.ssl.key: "/etc/wazuh-dashboard/certs/wzd-1-key.pem"

opensearch.ssl.verificationMode: full
```

Reiniciar:

```bash
sudo systemctl restart wazuh-dashboard
```

---

## 3. Configuración Wazuh dentro del dashboard (`wazuh.yml`)

Editar `/usr/share/wazuh-dashboard/data/wazuh/config/wazuh.yml`:

```yaml
hosts:
  - default:
      url: https://10.20.0.10
      port: 55000
      username: wazuh-wui
      password: "${WAZUH_WUI_PWD}"
      run_as: true     # IMPRESCINDIBLE para que RBAC funcione por usuario
```

Reiniciar dashboard. Sin `run_as: true` los permisos RBAC del lado servidor no se aplican.

---

## 4. Balanceador frente a los dashboards

### Opción A — HAProxy (recomendado)

Instalar en `lb-1.gl.lan` (puede ser una VM pequeña con keepalived para HA):

```cfg
# /etc/haproxy/haproxy.cfg
global
  log /dev/log local0
  maxconn 4096
  ssl-default-bind-options ssl-min-ver TLSv1.2

defaults
  log global
  mode http
  option httplog
  timeout connect 5s
  timeout client  60s
  timeout server  60s

frontend dashboard_https
  bind *:443 ssl crt /etc/haproxy/certs/dashboard.pem
  http-request set-header X-Forwarded-Proto https
  default_backend dashboard_back

backend dashboard_back
  balance roundrobin
  cookie SERVERID insert indirect nocache
  option httpchk GET /api/status
  http-check expect status 200
  server wzd-1 10.20.0.30:5601 check ssl verify none cookie wzd-1
  server wzd-2 10.20.0.31:5601 check ssl verify none cookie wzd-2
```

> Sticky session por cookie — necesaria para que el login OpenSearch persista.

### Opción B — Nginx

```nginx
upstream wazuh_dashboard {
  ip_hash;
  server 10.20.0.30:5601;
  server 10.20.0.31:5601;
}

server {
  listen 443 ssl http2;
  server_name dashboard.gl.lan;
  ssl_certificate /etc/nginx/certs/dashboard.pem;
  ssl_certificate_key /etc/nginx/certs/dashboard.key;

  location / {
    proxy_pass https://wazuh_dashboard;
    proxy_ssl_verify off;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_read_timeout 90s;
  }
}
```

---

## 5. DNS y certificados públicos

Para acceso interno (analistas SOC):

- DNS: `dashboard.gl.lan` → IP del LB (resoluble desde bastión).
- Certificado: emitido por **CA interna GreenLock** (step-ca).

Para acceso de cliente (opcional, si se ofrece self-service):

- DNS: `acme.soc.greenlock.com` → IP pública del LB.
- Certificado: Let's Encrypt o comercial (wildcard `*.soc.greenlock.com`).
- Acceso restringido por ACL en LB + autenticación SAML.

---

## 6. SAML / SSO (opcional pero muy recomendable para clientes)

Configurar en `/etc/wazuh-indexer/opensearch-security/config.yml`:

```yaml
authc:
  saml_auth_domain:
    http_enabled: true
    transport_enabled: false
    order: 1
    http_authenticator:
      type: saml
      challenge: true
      config:
        idp:
          metadata_url: https://idp.acme.com/sso/metadata
          entity_id: https://idp.acme.com
        sp:
          entity_id: https://acme.soc.greenlock.com
        kibana_url: https://acme.soc.greenlock.com
        roles_key: Role
        exchange_key: '<RANDOM_KEY>'
    authentication_backend:
      type: noop
```

Aplicar:

```bash
cd /usr/share/wazuh-indexer/plugins/opensearch-security/tools
sudo ./securityadmin.sh \
  -cd /etc/wazuh-indexer/opensearch-security/ \
  -icl -nhnv \
  -cacert /etc/wazuh-indexer/certs/root-ca.pem \
  -cert /etc/wazuh-indexer/certs/admin.pem \
  -key /etc/wazuh-indexer/certs/admin-key.pem
```

> SAML requiere coordinación con cada cliente (intercambio de metadata). Solo aplicable a clientes que tengan IdP propio (Azure AD, Okta, ADFS).

---

## 7. Crear el primer usuario administrativo (no-admin)

NO se debe usar el usuario `admin` para el día a día. Crear usuarios individuales para cada miembro del equipo SOC.

### Vía dashboard:
1. Login con `admin`.
2. **Indexer management → Security → Internal users → Create user**.
3. Crear `alice@greenlock`, `bob@greenlock`, etc.

### Asignar al rol global SOC:

Crear rol `role_soc_global_admin` con acceso a `wazuh-*` y al tenant `Global`. Mapear los usuarios.

### MFA

OpenSearch no incluye MFA nativa. Para MFA:

- Pasar autenticación a un proxy con SSO + MFA (Authelia, Authentik, Keycloak).
- O exigir MFA en el bastión que da acceso a la red.

**Recomendado:** **Keycloak** delante del Dashboard, mapeando grupos LDAP/AD → roles OpenSearch.

---

## 8. Personalización (opcional)

### Logo white-label

Ya con `mssp` enfoque — sustituir logo Wazuh por GreenLock:

```bash
sudo cp greenlock-logo.svg /usr/share/wazuh-dashboard/plugins/wazuh/public/assets/icons/
# editar wazuh.yml para apuntar al nuevo logo
```

### Plantillas de dashboard pre-construidas

Crear y exportar un dashboard maestro con visualizaciones comunes (eventos por severidad, top hosts, top reglas, mapa MITRE) → guardar como `.ndjson` y importar en cada tenant nuevo.

---

## Validación final

- [ ] `https://dashboard.gl.lan` responde con cert válido
- [ ] Login con usuario admin → ve cluster verde, agentes (de momento 0)
- [ ] Tenants visibles en menú de usuario (multi-tenancy activa)
- [ ] Cambio de tenant funciona (Global → tenant_test → Global)
- [ ] Wazuh app visible y conectada al manager
- [ ] LB con sticky session funcionando (acceso desde 2 navegadores → 2 backends distintos pero login persistente)
- [ ] Audit log del Indexer registrando los logins

✅ Continuar a [`05-postinstalacion-multitenant.md`](05-postinstalacion-multitenant.md).
