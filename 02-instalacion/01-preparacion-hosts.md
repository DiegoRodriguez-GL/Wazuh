# Fase 1 — Preparación de hosts

> Antes de instalar Wazuh, todos los hosts deben estar **idénticamente preparados**: SO actualizado, hostname y DNS correctos, NTP sincronizado, repositorios listos, hardening base aplicado.

---

## 1. Inventario de hosts

| Hostname | Función | IP | vCPU | RAM | Disco |
|---|---|---|---|---|---|
| `wzm-master.gl.lan` | Wazuh Manager master | 10.20.0.10 | 8 | 16 GB | 200 GB |
| `wzm-worker-1.gl.lan` | Wazuh Manager worker | 10.20.0.11 | 8 | 16 GB | 200 GB |
| `wzm-worker-2.gl.lan` | Wazuh Manager worker | 10.20.0.12 | 8 | 16 GB | 200 GB |
| `wzi-1.gl.lan` | Wazuh Indexer | 10.20.0.20 | 8 | 32 GB | 1 TB NVMe |
| `wzi-2.gl.lan` | Wazuh Indexer | 10.20.0.21 | 8 | 32 GB | 1 TB NVMe |
| `wzi-3.gl.lan` | Wazuh Indexer | 10.20.0.22 | 8 | 32 GB | 1 TB NVMe |
| `wzd-1.gl.lan` | Wazuh Dashboard | 10.20.0.30 | 4 | 8 GB | 100 GB |
| `wzd-2.gl.lan` | Wazuh Dashboard | 10.20.0.31 | 4 | 8 GB | 100 GB |

---

## 2. Sistema operativo recomendado

**Ubuntu Server 24.04 LTS** (soportado oficialmente por Wazuh hasta 2029).

Alternativa: **Rocky Linux 9** o **AlmaLinux 9**. Ambas soportadas. Elegir UNA y mantenerla en toda la flota — no mezclar.

### Paquetes mínimos preinstalados

```bash
sudo apt update && sudo apt -y upgrade
sudo apt -y install \
  curl wget gnupg apt-transport-https ca-certificates lsb-release \
  software-properties-common chrony auditd jq tmux htop iotop sysstat \
  net-tools dnsutils traceroute mtr-tiny tcpdump nftables fail2ban \
  unattended-upgrades ufw
```

(Equivalente en RHEL: `dnf install -y curl wget gnupg2 ca-certificates chrony audit jq tmux htop iotop sysstat net-tools bind-utils traceroute mtr tcpdump nftables fail2ban dnf-automatic firewalld`).

---

## 3. Hostname, hosts y DNS

En cada host:

```bash
sudo hostnamectl set-hostname wzm-master.gl.lan
```

Editar `/etc/hosts` (todos los nodos deben resolverse mutuamente):

```
127.0.0.1       localhost
10.20.0.10      wzm-master.gl.lan       wzm-master
10.20.0.11      wzm-worker-1.gl.lan     wzm-worker-1
10.20.0.12      wzm-worker-2.gl.lan     wzm-worker-2
10.20.0.20      wzi-1.gl.lan            wzi-1
10.20.0.21      wzi-2.gl.lan            wzi-2
10.20.0.22      wzi-3.gl.lan            wzi-3
10.20.0.30      wzd-1.gl.lan            wzd-1
10.20.0.31      wzd-2.gl.lan            wzd-2
```

Idealmente, todos resolubles también vía DNS interno (BIND/PowerDNS o Active Directory).

---

## 4. NTP / cronicidad

Crítico para certificados y timestamps de eventos.

```bash
sudo systemctl enable --now chrony
sudo chronyc sources
```

Apuntar a servidor NTP interno (en VLAN Mgmt) o, en su defecto, `time.cloudflare.com` y `pool.ntp.org`.

---

## 5. Tuning del sistema (importante para Indexer)

### Límites de archivos abiertos y procesos

`/etc/security/limits.d/wazuh.conf`:

```
*               soft    nofile          65536
*               hard    nofile          65536
*               soft    nproc           4096
*               hard    nproc           4096
wazuh-indexer   -       memlock         unlimited
```

### Parámetros del kernel

`/etc/sysctl.d/99-wazuh.conf`:

```
vm.max_map_count = 262144
vm.swappiness = 1
fs.file-max = 100000
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 8192
```

Aplicar:

```bash
sudo sysctl --system
```

### Deshabilitar swap (Indexer no debe swapear)

```bash
sudo swapoff -a
sudo sed -i '/ swap / s/^/#/' /etc/fstab
```

### Filesystem para datos del Indexer

- Usar **XFS** o **ext4**, NUNCA ZFS para los datos de indexer.
- Montar `/var/lib/wazuh-indexer` con opciones `noatime,nodiratime`.

```bash
# Si /var/lib/wazuh-indexer está en disco separado
sudo mkfs.xfs /dev/nvme1n1
sudo mkdir -p /var/lib/wazuh-indexer
echo "/dev/nvme1n1  /var/lib/wazuh-indexer  xfs  defaults,noatime,nodiratime  0  2" | sudo tee -a /etc/fstab
sudo mount -a
```

---

## 6. Firewall local (nftables) — base

Aplicar en cada nodo (políticas específicas se añaden en cada runbook de componente).

```bash
sudo systemctl enable --now nftables
```

Plantilla `/etc/nftables.conf` base (ajustar IPs y puertos por nodo):

```nft
#!/usr/sbin/nft -f
flush ruleset

table inet filter {
  set admin_ips {
    type ipv4_addr
    elements = { 10.30.0.0/24 }   # bastión SOC
  }

  chain input {
    type filter hook input priority 0; policy drop;

    iif "lo" accept
    ct state established,related accept
    ct state invalid drop

    # ICMP básico
    ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded } accept

    # SSH solo desde bastión
    ip saddr @admin_ips tcp dport 22 accept

    # contadores y log para análisis
    log prefix "nft-drop: " level info counter drop
  }

  chain forward { type filter hook forward priority 0; policy drop; }
  chain output  { type filter hook output  priority 0; policy accept; }
}
```

---

## 7. Hardening base (CIS Linux level 1)

Minimo viable:

```bash
# Auditd activo
sudo systemctl enable --now auditd

# Unattended security upgrades (solo seguridad, no major)
sudo dpkg-reconfigure -plow unattended-upgrades   # Ubuntu

# Disable root login by SSH (solo via clave)
sudo sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
sudo sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sudo systemctl restart sshd

# fail2ban en SSH
sudo systemctl enable --now fail2ban
```

Recomendado: aplicar **CIS Benchmark Level 1** completo vía Ansible role (ver [`06-hardening.md`](06-hardening.md)).

---

## 8. Repositorios Wazuh

### Ubuntu 24.04

```bash
curl -sO https://packages.wazuh.com/key/GPG-KEY-WAZUH
sudo gpg --no-default-keyring --keyring gnupg-ring:/usr/share/keyrings/wazuh.gpg --import GPG-KEY-WAZUH
sudo chmod 644 /usr/share/keyrings/wazuh.gpg

echo "deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" | \
  sudo tee /etc/apt/sources.list.d/wazuh.list

sudo apt update
```

### Pin de versión (evitar upgrade involuntario)

`/etc/apt/preferences.d/wazuh.pref`:

```
Package: wazuh-manager wazuh-indexer wazuh-dashboard wazuh-agent filebeat
Pin: release a=*
Pin-Priority: 1001
```

> Las actualizaciones de Wazuh deben hacerse de forma controlada (ver [`../04-operacion/actualizaciones.md`](../04-operacion/actualizaciones.md)).

---

## 9. Inicialización con Ansible (recomendado)

Crear repo Ansible privado con esta estructura:

```
greenlock-wazuh-iac/
├── inventory/
│   ├── production.yml
│   └── group_vars/
│       ├── all.yml
│       ├── wazuh_indexer.yml
│       └── wazuh_manager.yml
├── playbooks/
│   ├── 00-bootstrap.yml          # este runbook
│   ├── 10-install-indexer.yml
│   ├── 20-install-manager.yml
│   ├── 30-install-dashboard.yml
│   ├── 40-multitenant-setup.yml
│   ├── 50-monitoring.yml
│   └── 60-backup.yml
├── roles/
│   ├── common/                   # tuning, firewall, hardening
│   ├── wazuh-indexer/            # del repo wazuh-ansible oficial
│   ├── wazuh-manager/
│   └── wazuh-dashboard/
└── files/
    └── certs/
```

Usar el repo oficial [wazuh-ansible](https://github.com/wazuh/wazuh-ansible) como punto de partida.

---

## 10. Verificación pre-instalación

Antes de continuar a [`02-instalacion-indexer-cluster.md`](02-instalacion-indexer-cluster.md), validar en cada host:

```bash
# Hostname correcto
hostname -f

# Resolución DNS de todos los nodos
for h in wzm-master wzm-worker-1 wzm-worker-2 wzi-1 wzi-2 wzi-3 wzd-1 wzd-2; do
  ping -c1 -W1 $h.gl.lan && echo "OK $h" || echo "FAIL $h"
done

# NTP sincronizado
chronyc tracking | grep "Leap status"   # debe ser "Normal"

# Conectividad a packages.wazuh.com
curl -sI https://packages.wazuh.com | head -1   # debe responder 200/301

# Recursos disponibles
free -h
df -h /var/lib

# vm.max_map_count
sysctl vm.max_map_count   # debe ser 262144

# Firewall activo
sudo nft list ruleset | head
```

Si todo OK → continuar a la siguiente fase.
