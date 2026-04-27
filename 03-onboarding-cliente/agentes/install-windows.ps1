# =====================================================================
# install-windows.ps1
# Instalador de agente Wazuh para endpoints Windows del cliente __SLUG__
#
# Uso (como administrador):
#   PowerShell -ExecutionPolicy Bypass -File install-windows.ps1
#
# Variables sustituidas en onboarding:
#   __SLUG__           -> slug del cliente
#   __MANAGER__        -> IP del Wazuh Manager accesible vía VPN
#   __CUSTOMER_ID__    -> id incremental
#   __ENROLLMENT_PWD__ -> password de enrollment (si flujo authd)
# =====================================================================

#Requires -RunAsAdministrator

$ErrorActionPreference = "Stop"

# ---------- Parámetros ----------
$WAZUH_MSI_URL  = "https://packages.wazuh.com/4.x/windows/wazuh-agent-4.14.5-1.msi"
$WAZUH_MANAGER  = "__MANAGER__"
$WAZUH_GROUP    = "customer-__SLUG__"
$ENROLLMENT_PWD = "__ENROLLMENT_PWD__"
$INSTALL_DIR    = "C:\Program Files (x86)\ossec-agent"
$LOG_FILE       = "$env:TEMP\wazuh-install.log"

function Log($msg) {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $msg"
    Add-Content -Path $LOG_FILE -Value $line
    Write-Host $line
}

Log "Inicio de instalación Wazuh Agent para tenant __SLUG__"

# ---------- 1. Comprobar conectividad VPN ----------
Log "Verificando conectividad con manager $WAZUH_MANAGER:1514..."
$test = Test-NetConnection -ComputerName $WAZUH_MANAGER -Port 1514 -WarningAction SilentlyContinue
if (-not $test.TcpTestSucceeded) {
    Log "ERROR: no hay conectividad con $WAZUH_MANAGER:1514. Verifica la VPN antes de continuar."
    exit 1
}
Log "Conectividad OK"

# ---------- 2. Descargar MSI ----------
$msiPath = "$env:TEMP\wazuh-agent.msi"
Log "Descargando $WAZUH_MSI_URL..."
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -Uri $WAZUH_MSI_URL -OutFile $msiPath -UseBasicParsing
if (-not (Test-Path $msiPath)) {
    Log "ERROR: descarga fallida"
    exit 1
}

# ---------- 3. Verificar SHA256 (cuando esté pinneado) ----------
# $expected = "PINNEAR_SHA256_AQUI"
# $actual = (Get-FileHash $msiPath -Algorithm SHA256).Hash
# if ($actual -ne $expected) {
#     Log "ERROR: SHA256 no coincide. Esperado=$expected Obtenido=$actual"
#     exit 1
# }

# ---------- 4. Detener servicio si existe ----------
$svc = Get-Service -Name "WazuhSvc" -ErrorAction SilentlyContinue
if ($svc) {
    Log "Detectado servicio existente, deteniendo..."
    Stop-Service WazuhSvc -Force
}

# ---------- 5. Instalar ----------
Log "Instalando MSI..."
$args = @(
    "/i", "`"$msiPath`"",
    "/q",
    "WAZUH_MANAGER=`"$WAZUH_MANAGER`"",
    "WAZUH_AGENT_GROUP=`"$WAZUH_GROUP`"",
    "WAZUH_REGISTRATION_PASSWORD=`"$ENROLLMENT_PWD`"",
    "/l*v", "$env:TEMP\wazuh-msi.log"
)
$proc = Start-Process -FilePath "msiexec.exe" -ArgumentList $args -Wait -PassThru
if ($proc.ExitCode -ne 0) {
    Log "ERROR: msiexec terminó con código $($proc.ExitCode). Ver $env:TEMP\wazuh-msi.log"
    exit 1
}
Log "Instalación MSI OK"

# ---------- 6. Configurar labels en ossec.conf ----------
$confPath = "$INSTALL_DIR\ossec.conf"
Log "Inyectando labels en $confPath..."
$labels = @"
  <labels>
    <label key="customer">__SLUG__</label>
    <label key="customer_id">__CUSTOMER_ID__</label>
    <label key="hostname">$env:COMPUTERNAME</label>
    <label key="domain">$env:USERDOMAIN</label>
  </labels>
"@

$conf = Get-Content $confPath -Raw
if ($conf -notmatch "<labels>") {
    $conf = $conf -replace "</ossec_config>", "$labels`n</ossec_config>"
    Set-Content -Path $confPath -Value $conf -Encoding UTF8
}

# ---------- 7. Iniciar servicio ----------
Log "Iniciando servicio Wazuh..."
Set-Service -Name WazuhSvc -StartupType Automatic
Start-Service WazuhSvc

Start-Sleep -Seconds 5
$status = (Get-Service WazuhSvc).Status
Log "Estado del servicio: $status"

if ($status -ne "Running") {
    Log "ERROR: el servicio no está en estado Running"
    exit 1
}

# ---------- 8. Validar conexión ----------
Log "Esperando 30s para validar conexión con manager..."
Start-Sleep -Seconds 30

$lastLog = Get-Content "$INSTALL_DIR\ossec.log" -Tail 50 -ErrorAction SilentlyContinue
if ($lastLog -match "Connected to the server") {
    Log "ÉXITO: agente conectado al manager"
} else {
    Log "AVISO: no se detecta 'Connected' en ossec.log. Revisar VPN/firewall."
}

# ---------- 9. Limpiar ----------
Remove-Item $msiPath -Force -ErrorAction SilentlyContinue
Log "Instalación completada. Log completo en $LOG_FILE"
