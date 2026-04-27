# GreenLock — Plataforma Wazuh MSSP

Plan completo de despliegue de un servicio gestionado de monitorización de endpoints (modelo MSSP / SOC-as-a-Service) basado en **Wazuh 4.14.5** (release 23-abril-2026), preparado para multi-tenant.

> Objetivo: dejar la plataforma **lista en producción** ANTES de que llegue el primer cliente, de forma que el alta de cada nuevo cliente sea un proceso de **<1 día** ejecutando una checklist y unos scripts.

## Dos caminos de despliegue documentados

- **MVP / piloto** (1-5 clientes): un solo servidor adicional en Hetzner Cloud, all-in-one. Documentado en [`01-arquitectura/despliegue-mvp-hetzner.md`](01-arquitectura/despliegue-mvp-hetzner.md). Coste ~75 €/mes. **Por aquí empezamos.**
- **Cluster completo** (>5 clientes / producción estable): cluster HA con 3 indexers + 3 managers + 2 dashboards. Documentado en [`01-arquitectura/arquitectura-objetivo.md`](01-arquitectura/arquitectura-objetivo.md). Migración no disruptiva desde MVP.

---

## Estructura del repositorio

| Ruta | Contenido |
|---|---|
| [`00-PLAN-MAESTRO.md`](00-PLAN-MAESTRO.md) | Plan ejecutivo, fases, hitos y entregables |
| [`01-arquitectura/`](01-arquitectura/) | Arquitectura objetivo, dimensionado, red, modelo de datos multi-tenant |
| [`02-instalacion/`](02-instalacion/) | Runbooks paso a paso de instalación y hardening |
| [`03-onboarding-cliente/`](03-onboarding-cliente/) | Plantillas, checklist y scripts para alta de un cliente |
| [`04-operacion/`](04-operacion/) | Backup, monitorización del monitor, actualizaciones, ISM |
| [`05-soar-integraciones/`](05-soar-integraciones/) | TheHive, Shuffle, alertado por canal de cliente |
| [`06-pruebas-validacion/`](06-pruebas-validacion/) | Plan de pruebas pre-producción y aislamiento multi-tenant |

---

## Versiones de referencia

- **Wazuh:** 4.14.5 (todos los componentes en la misma versión: manager, indexer, dashboard, agentes).
- **SO base de servidores:** Ubuntu Server 24.04 LTS o Rocky Linux 9 (elegir uno y mantenerlo en toda la flota).
- **Wazuh Indexer:** OpenSearch 2.x (incluido en el paquete oficial).
- **Wazuh Dashboard:** OpenSearch Dashboards 2.x (incluido).

---

## Cómo usar este repositorio

1. Lee primero [`00-PLAN-MAESTRO.md`](00-PLAN-MAESTRO.md) para ver el plan global y el orden recomendado.
2. Ejecuta las fases de instalación siguiendo [`02-instalacion/`](02-instalacion/) en orden numérico.
3. Aplica la configuración multi-tenant de [`02-instalacion/05-postinstalacion-multitenant.md`](02-instalacion/05-postinstalacion-multitenant.md).
4. Antes de abrir comercialmente, ejecuta el plan de [`06-pruebas-validacion/`](06-pruebas-validacion/).
5. A partir de ahí, cada cliente nuevo se da de alta con [`03-onboarding-cliente/checklist-cliente-nuevo.md`](03-onboarding-cliente/checklist-cliente-nuevo.md).

---

## Contacto y mantenimiento

Este plan es un documento vivo. Cualquier desviación operativa debe reflejarse aquí mediante PR. La fuente de la verdad son estos documentos + el repo Ansible/Terraform de IaC (a crear en fase 1).
