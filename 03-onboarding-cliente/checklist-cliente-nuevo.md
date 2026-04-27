# Checklist de alta de un nuevo cliente

> Imprime, fecha, marca cada paso. Adjunta a la documentación del cliente al cerrar.

**Cliente:** _______________________________________________
**Slug:** ______________________
**Tier:** Bronze / Silver / Gold
**Fecha kickoff:** ___ / ___ / ______
**Fecha go-live target:** ___ / ___ / ______
**Owner técnico GreenLock:** _______________________________
**Contacto técnico cliente:** _______________________________

---

## Fase A — Pre-requisitos comerciales

- [ ] Contrato firmado por ambas partes
- [ ] DPA (acuerdo de tratamiento de datos) firmado
- [ ] Anexo técnico con tier y SLA firmado
- [ ] Cuestionario técnico recibido y revisado
- [ ] Inventario de activos a monitorizar recibido (CSV/Excel)
- [ ] Tier validado: ___________
- [ ] Modelo VPN acordado: appliance / WG en agente
- [ ] Canal de alertado acordado: ___________________
- [ ] Cuenta dada de alta en CRM con datos completos

---

## Fase B — Pre-aprovisionamiento (T-1 día)

- [ ] `slug` validado y único
- [ ] `customer_id` asignado: ___________
- [ ] Rango de agent IDs reservado: __________ - __________
- [ ] Subred VPN asignada: 10.50.____ .0/24
- [ ] Branch en repo IaC creado: `feature/onboard-<slug>`

---

## Fase C — Aprovisionamiento (script automatizado)

Ejecutar desde el host de aprovisionamiento (con acceso a Vault y a la API):

```bash
cd /opt/greenlock/scripts
sudo ./crear-tenant-cliente.sh \
  --slug acme \
  --name "ACME Corp" \
  --tier silver \
  --primary-contact "alice@acme.com" \
  --slack-channel "#soc-acme" \
  --vpn-mode appliance
```

Verificar que el script ha:

- [ ] Creado agent group `customer-<slug>` en el manager (master)
- [ ] Generado `agent.conf` específico del cliente desde plantilla
- [ ] Creado tenant `<slug>` en OpenSearch
- [ ] Creado roles `role_<slug>_admin` y `role_<slug>_readonly`
- [ ] Creado index template `wazuh-alerts-<slug>-template`
- [ ] Asignado ISM policy a los índices del cliente
- [ ] Creado peer WireGuard con par de claves
- [ ] Almacenado claves WG y enrollment en Vault path `secret/wazuh/wireguard/peers/<slug>/`
- [ ] Importado dashboard plantilla al tenant del cliente
- [ ] Creado canal Slack `#soc-<slug>` (si Slack)
- [ ] Creado proyecto/cola en sistema de ticketing
- [ ] Generado paquete `<slug>-onboarding-package.tar.gz` con scripts e instrucciones para el cliente

---

## Fase D — Establecimiento de VPN

### Opción 1 — Appliance GreenLock en el cliente

- [ ] Appliance preparado (Raspberry Pi 4 / mini-PC) con WG configurado
- [ ] Appliance enviado físicamente al cliente
- [ ] Confirmación del cliente: appliance encendido y conectado
- [ ] Túnel WG levantado (verificar `wg show` en concentrador)
- [ ] Ping bidireccional cliente ↔ 10.20.0.10 funcionando

### Opción 2 — WG embebido en cada agente

- [ ] Pack de configuración WG generado por agente
- [ ] Documentación de instalación entregada al cliente
- [ ] Plan de despliegue masivo acordado (Ansible/Intune/script)

---

## Fase E — Despliegue de agentes

### Para Windows

- [ ] Script `agentes/install-windows.ps1` personalizado para el cliente
- [ ] Probado en 1 endpoint piloto del cliente
- [ ] Agente aparece en dashboard como `customer-<slug>` activo
- [ ] Eventos llegando al índice `wazuh-alerts-<slug>-*`
- [ ] Despliegue masivo coordinado (GPO / Intune / SCCM)
- [ ] Confirmación: ___% de endpoints reportando

### Para Linux

- [ ] Script `agentes/install-linux.sh` personalizado
- [ ] Probado en 1 servidor piloto
- [ ] Despliegue masivo (Ansible)
- [ ] Confirmación: ___% reportando

### Para macOS

- [ ] Script `agentes/install-macos.sh` personalizado
- [ ] Probado en 1 endpoint piloto
- [ ] Despliegue (JAMF/Kandji o manual)
- [ ] Confirmación: ___% reportando

---

## Fase F — Verificación de aislamiento

- [ ] Crear usuario de prueba `<slug>.testuser` mapeado al rol del cliente
- [ ] Login como ese usuario en dashboard
- [ ] Verificar que solo ve su tenant
- [ ] Verificar que solo ve `wazuh-alerts-<slug>-*`
- [ ] Intentar acceso explícito a `wazuh-alerts-otro_cliente-*` → DEBE FALLAR
- [ ] Borrar usuario de prueba

(Si falla la prueba: PARAR onboarding, escalar a equipo de plataforma.)

---

## Fase G — Tuning inicial (días 1-14)

- [ ] Línea base de eventos por hora establecida
- [ ] Top 20 reglas más ruidosas identificadas
- [ ] Excepciones acordadas con cliente añadidas a `customers/<slug>/`
- [ ] Reglas custom específicas de aplicaciones del cliente añadidas
- [ ] Falsos positivos por debajo del 30% (objetivo)
- [ ] Cliente notificado del progreso semanalmente

---

## Fase H — Integraciones

- [ ] Integración Shuffle: workflow `notify-<slug>` activo
- [ ] Notificaciones de prueba enviadas al canal cliente y validadas
- [ ] TheHive: organización `<slug>` creada y conectada
- [ ] Si aplica: SAML configurado entre IdP cliente y dashboard
- [ ] Si aplica: webhook a sistema del cliente probado
- [ ] Activación Active Response: SOLO si firmado en contrato

---

## Fase I — Documentación de cliente

Generar y entregar al cliente:

- [ ] Manual de uso del dashboard (PDF white-label)
- [ ] Catálogo de detecciones activas
- [ ] Procedimiento de escalado y SLA
- [ ] Datos de contacto del SOC GreenLock
- [ ] Procedimiento para solicitar excepciones / tuning
- [ ] Política de retención y acceso a histórico

---

## Fase J — Go-live

- [ ] Reunión de aceptación con cliente
- [ ] Cambio de estado en CRM: ACTIVO
- [ ] Alta en sistema de SLA / monitorización contractual
- [ ] Asignación de analistas SOC al cliente (turnos)
- [ ] Primer informe ejecutivo programado
- [ ] Próxima revisión técnica programada (a 30 días)

---

## Fase K — Cierre administrativo

- [ ] Branch IaC mergeada a main con todos los cambios
- [ ] Carpeta `customers/<slug>/` documentada y commiteada
- [ ] Tabla maestra de clientes actualizada
- [ ] Vault con todos los secretos correctos
- [ ] Acceso del cliente probado por última vez
- [ ] Contraseñas iniciales de usuarios cliente entregadas vía canal seguro (link Vault con TTL o cifrado GPG)
- [ ] Carpeta `<slug>-onboarding-package` purgada de cualquier copia local

---

**Onboarding completado por:** ____________________________ Fecha: ___ / ___ / ______
**Validado por (responsable plataforma):** ____________________________ Fecha: ___ / ___ / ______
