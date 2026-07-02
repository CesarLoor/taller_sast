<#
.SYNOPSIS
    Script de analisis SAST completo con SonarQube Community.
    Cubre: auth-service, products, frontend.

.DESCRIPTION
    1. Verifica que Docker este corriendo.
    2. Levanta SonarQube + PostgreSQL si no estan activos.
    3. Espera a que SonarQube este listo (healthcheck).
    4. Genera cobertura de tests en cada proyecto backend (npm run test:cov).
    5. Ejecuta sonar-scanner para cada proyecto.

.PARAMETER Token
    Token de autenticacion de SonarQube.
    Si no se pasa, se busca en la variable de entorno $env:SONAR_TOKEN.

.PARAMETER SkipCoverage
    Si se incluye, omite la generacion de cobertura de tests.

.PARAMETER ProjectFilter
    Filtra que proyectos escanear: auth-service, products, frontend.
    Si no se especifica, escanea los tres.

.EXAMPLE
    # Escanear todo con token
    .\sonar-scan.ps1 -Token "sqa_xxxxxxxxxxxx"

.EXAMPLE
    # Solo escanear auth-service sin generar cobertura
    .\sonar-scan.ps1 -Token "sqa_xxxx" -SkipCoverage -ProjectFilter auth-service

.EXAMPLE
    # Usar variable de entorno
    $env:SONAR_TOKEN = "sqa_xxxx"
    .\sonar-scan.ps1
#>

[CmdletBinding()]
param(
    [string]$Token = $env:SONAR_TOKEN,
    [switch]$SkipCoverage,
    [ValidateSet("auth-service", "products", "frontend", "all")]
    [string]$ProjectFilter = "all"
)

# ─── Colores ───────────────────────────────────────────────────────────────────
function Write-Step  { param($msg) Write-Host "`n>>> $msg" -ForegroundColor Cyan }
function Write-OK    { param($msg) Write-Host "    [OK] $msg" -ForegroundColor Green }
function Write-Warn  { param($msg) Write-Host "    [!]  $msg" -ForegroundColor Yellow }
function Write-Fail  { param($msg) Write-Host "    [X]  $msg" -ForegroundColor Red }
function Write-Info  { param($msg) Write-Host "         $msg" -ForegroundColor Gray }

$COMPOSE_FILE  = "$PSScriptRoot\docker-compose.sonarqube.yml"
$SONAR_URL     = "http://localhost:9000"
$MAX_WAIT_SECS = 180   # tiempo maximo esperando que SonarQube arranque

# ─── 0. Validaciones previas ──────────────────────────────────────────────────
Write-Step "Validando prerequisitos..."

if (-not $Token) {
    Write-Fail "SONAR_TOKEN no esta definido. Usalo como parametro o variable de entorno."
    Write-Info  "Ejemplo: .\sonar-scan.ps1 -Token 'sqa_xxxxxxxxxxxx'"
    exit 1
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Fail "Docker no encontrado en el PATH."
    exit 1
}

$dockerInfo = docker info 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Fail "Docker daemon no esta corriendo. Inicia Docker Desktop."
    exit 1
}

Write-OK "Docker disponible"
$env:SONAR_TOKEN = $Token

# ─── 1. Levantar SonarQube ────────────────────────────────────────────────────
Write-Step "Levantando SonarQube Community + PostgreSQL..."

docker compose -f $COMPOSE_FILE up -d sonarqube-db sonarqube
if ($LASTEXITCODE -ne 0) {
    Write-Fail "Error levantando contenedores. Revisa docker-compose.sonarqube.yml"
    exit 1
}

# ─── 2. Esperar que SonarQube este listo ─────────────────────────────────────
Write-Step "Esperando que SonarQube este listo (max ${MAX_WAIT_SECS}s)..."

$elapsed = 0
$ready   = $false

while ($elapsed -lt $MAX_WAIT_SECS) {
    try {
        $response = Invoke-RestMethod -Uri "$SONAR_URL/api/system/status" -TimeoutSec 5 -ErrorAction Stop
        if ($response.status -eq "UP") {
            $ready = $true
            break
        }
        Write-Info "Estado: $($response.status) — esperando..."
    } catch {
        Write-Info "SonarQube todavia no responde ($elapsed s)..."
    }
    Start-Sleep -Seconds 10
    $elapsed += 10
}

if (-not $ready) {
    Write-Fail "SonarQube no estuvo listo en ${MAX_WAIT_SECS}s. Revisa los logs:"
    Write-Info  "  docker compose -f docker-compose.sonarqube.yml logs sonarqube"
    exit 1
}

Write-OK "SonarQube disponible en $SONAR_URL"

# ─── 3. Generar cobertura de tests ────────────────────────────────────────────
if (-not $SkipCoverage) {
    Write-Step "Generando cobertura de tests..."

    $backendProjects = @(
        @{ name = "auth-service"; path = "$PSScriptRoot\auth-service" },
        @{ name = "products";     path = "$PSScriptRoot\products"     }
    )

    foreach ($proj in $backendProjects) {
        if ($ProjectFilter -ne "all" -and $ProjectFilter -ne $proj.name) { continue }

        Write-Info "Ejecutando tests en $($proj.name)..."
        Push-Location $proj.path

        # Instalar dependencias si no existen
        if (-not (Test-Path "node_modules")) {
            Write-Info "Instalando dependencias de $($proj.name)..."
            npm ci --silent
        }

        npm run test:cov -- --passWithNoTests 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-OK "Cobertura generada para $($proj.name)"
        } else {
            Write-Warn "Tests fallaron en $($proj.name) — el analisis continuara sin cobertura"
        }

        Pop-Location
    }
}

# ─── 4. Ejecutar scanners ─────────────────────────────────────────────────────
Write-Step "Ejecutando analisis SonarQube..."

$scanners = @(
    @{ service = "sonar-auth-service"; label = "auth-service" },
    @{ service = "sonar-products";     label = "products"     },
    @{ service = "sonar-frontend";     label = "frontend"     }
)

$failedScans = @()

foreach ($sc in $scanners) {
    if ($ProjectFilter -ne "all" -and $ProjectFilter -ne $sc.label) { continue }

    Write-Info "Escaneando $($sc.label)..."

    docker compose -f $COMPOSE_FILE run --rm `
        -e SONAR_TOKEN=$Token `
        $sc.service

    if ($LASTEXITCODE -eq 0) {
        Write-OK "$($sc.label) analizado exitosamente"
    } else {
        Write-Fail "Error escaneando $($sc.label)"
        $failedScans += $sc.label
    }
}

# ─── 5. Resumen ───────────────────────────────────────────────────────────────
Write-Step "=== RESUMEN ==="

if ($failedScans.Count -eq 0) {
    Write-OK "Todos los proyectos analizados correctamente."
} else {
    Write-Warn "Proyectos con error: $($failedScans -join ', ')"
}

Write-Host ""
Write-Host "  Resultados disponibles en: " -NoNewline
Write-Host $SONAR_URL -ForegroundColor Magenta
Write-Host "  Proyectos analizados:" -ForegroundColor Gray
Write-Host "    - $SONAR_URL/dashboard?id=auth-service" -ForegroundColor Gray
Write-Host "    - $SONAR_URL/dashboard?id=products"     -ForegroundColor Gray
Write-Host "    - $SONAR_URL/dashboard?id=frontend"     -ForegroundColor Gray
Write-Host ""
