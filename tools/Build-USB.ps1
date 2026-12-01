<#
.SYNOPSIS
    HEPHAISTOS - einmalige USB-Stick-Erstellung (OSDCloud) am Admin-PC.
.DESCRIPTION
    Baut den statischen HEPHAISTOS-Boot-Stick:
      1. OSD-Modul installieren, OSDCloud-Template + Workspace anlegen
      2. WinPE mit Dell-/WiFi-Treibern und der StartURL auf
         boot/Start-Hephaistos.ps1 (GitHub raw) bauen
      3. Stick erstellen (New-OSDCloudUSB)
      4. Repo-Spiegel als Offline-Fallback nach <Stick>:\_HEPHAISTOS\Fallback\
         kopieren, Stick-Root-Launcher (START-ABNAHME.cmd, SEND-REPORTS.cmd)
         aus den Templates erzeugen, Ordnerstruktur anlegen
      5. Abschluss-Checkliste ausgeben (Secrets-Blob + CCTK sind Handarbeit)
    Aufruf (PowerShell ALS ADMINISTRATOR, aus dem Repo-Checkout):
        powershell -ExecutionPolicy Bypass -File .\tools\Build-USB.ps1
    Nur Stick-Inhalte aktualisieren (ohne WinPE/USB neu zu bauen):
        ... -SkipUsbCreation
.NOTES
    HEPHAISTOS v1.3.3 - portiert/erweitert aus USB_ScriptTool Rev05 (Handoff §8).
    PowerShell 5.1. UTF-8 mit BOM.
#>
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$WorkspacePath = 'C:\OSDCloud',
    [switch]$SkipUsbCreation,
    [string]$UsbDriveLetter = ''
)

$ErrorActionPreference = 'Stop'
$Script:HephVersion = '1.3.3'

# --- Repo-Checkout + zentrale Config (RawBase kommt NUR aus deploy.json) ----
$RepoRoot   = Split-Path -Parent $PSScriptRoot
$DeployPath = Join-Path $RepoRoot 'config\deploy.json'
if (-not (Test-Path $DeployPath)) {
    Write-Host ("FEHLER: {0} nicht gefunden - Script aus dem Repo-Checkout starten." -f $DeployPath) -ForegroundColor Red
    exit 1
}
$Deploy  = Get-Content $DeployPath -Raw | ConvertFrom-Json
$RawBase = $Deploy.Repo.RawBase
$OSName  = $Deploy.OS.OSName

$bar = [string][char]0x2550 * 70
Write-Host $bar -ForegroundColor DarkCyan
Write-Host '   HEPHAISTOS - USB-Stick-Erstellung (OSDCloud)' -ForegroundColor White
Write-Host ('   Version {0}   |   Quelle: {1}' -f $Script:HephVersion, $RepoRoot) -ForegroundColor Gray
Write-Host ('   RawBase: {0}' -f $RawBase) -ForegroundColor DarkGray
Write-Host $bar -ForegroundColor DarkCyan
Write-Host ''
if ($RawBase -match 'CHANGE-ME-ORG') {
    Write-Host 'FEHLER: config\deploy.json enthaelt noch den Platzhalter CHANGE-ME-ORG.' -ForegroundColor Red
    exit 1
}

if (-not $SkipUsbCreation) {
    # --- Schritt 0: Windows ADK + WinPE-Add-on pruefen ------------------------
    # New-OSDCloudTemplate braucht BEIDE Installer (haeufige Stolperfalle:
    # nur das ADK installiert, das WinPE-Add-on vergessen -> "Could not get
    # ADK going"). Download-Seite:
    #   https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install
    Write-Host '==> Voraussetzung pruefen: Windows ADK + WinPE-Add-on' -ForegroundColor Cyan
    $kitsRoot = $null
    try {
        $kitsRoot = (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots' -ErrorAction Stop).KitsRoot10
    } catch { }
    $adkOk   = $false
    $winpeOk = $false
    if ($kitsRoot) {
        $adkOk   = Test-Path (Join-Path $kitsRoot 'Assessment and Deployment Kit\Deployment Tools')
        $winpeOk = Test-Path (Join-Path $kitsRoot 'Assessment and Deployment Kit\Windows Preinstallation Environment')
    }
    if (-not ($adkOk -and $winpeOk)) {
        Write-Host 'FEHLER: Windows ADK ist nicht (vollstaendig) installiert.' -ForegroundColor Red
        Write-Host ('  Deployment Tools gefunden: {0}   WinPE-Add-on gefunden: {1}' -f $adkOk, $winpeOk) -ForegroundColor Yellow
        Write-Host '  Es werden ZWEI Installer benoetigt (in dieser Reihenfolge):' -ForegroundColor Yellow
        Write-Host '    1) Windows ADK (adksetup.exe) - Feature "Deployment Tools" reicht' -ForegroundColor Yellow
        Write-Host '    2) Windows PE add-on (adkwinpesetup.exe) - eigener, separater Download!' -ForegroundColor Yellow
        Write-Host '  Download-Seite: https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install' -ForegroundColor Yellow
        Write-Host '  Danach eine NEUE Admin-PowerShell oeffnen und dieses Script erneut starten.' -ForegroundColor Yellow
        exit 1
    }
    Write-Host ('ADK gefunden: {0} (Deployment Tools + WinPE-Add-on vorhanden)' -f $kitsRoot) -ForegroundColor Green
    Write-Host ''

    # --- Schritt 1: OSD-Modul -------------------------------------------------
    Write-Host '==> OSD-Modul pruefen/installieren' -ForegroundColor Cyan
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if (-not (Get-Module -ListAvailable -Name OSD)) {
        Install-Module OSD -Force
    }
    Import-Module OSD -Force
    Write-Host ('OSD-Modul: Version {0}' -f (Get-Module OSD).Version) -ForegroundColor Green
    Write-Host ''

    # --- Schritt 2: OSName gegen die OSD-Modulversion verifizieren (§4.2) -----
    # v1.3.3: Bei gepinntem Build (deploy.json -> OS.Pin) kommt das Image aus den
    # dort hinterlegten ESD-URLs, nicht aus dem OSD-Katalog -> Pruefung entfaellt.
    if ($Deploy.OS.Pin -and $Deploy.OS.Pin.OSBuild) {
        Write-Host ('==> OS-Build fest gepinnt: {0} - OSD-Katalog-Pruefung entfaellt.' -f $Deploy.OS.Pin.OSBuild) -ForegroundColor Green
    } else {
    Write-Host ('==> Verifikation: "{0}" gegen Get-OSDCloudOperatingSystems' -f $OSName) -ForegroundColor Cyan
    try {
        $osList = @(Get-OSDCloudOperatingSystems)
        $names  = @($osList | ForEach-Object { $_.Name })
        # Neuere OSD-Kataloge listen VOLLNAMEN ("<OSName> <Sprache> <Aktivierung> <Build>",
        # z.B. "Windows 11 25H2 x64 de-de Retail 26200.8653"). Sprache/Aktivierung sind
        # separate Start-OSDCloud-Parameter -> Praefix-Matching: OK, wenn fuer JEDE
        # konfigurierte Sprache ein Eintrag mit OSName-Praefix + Sprache + Aktivierung existiert.
        $osdOk = ($names -contains $OSName)
        if (-not $osdOk) {
            $cfgLangs = @($Deploy.Languages.PSObject.Properties | ForEach-Object { [string]$_.Value.OSLanguage } | Where-Object { $_ })
            $act      = [string]$Deploy.OS.OSActivation
            if ($cfgLangs.Count -gt 0) {
                $osdOk = $true
                foreach ($lg in $cfgLangs) {
                    $hit = @($names | Where-Object { $_ -like ($OSName + '*') -and $_ -like ('*' + $lg + '*') -and $_ -like ('*' + $act + '*') })
                    if ($hit.Count -eq 0) { $osdOk = $false; break }
                }
            }
        }
        if ($osdOk) {
            Write-Host ('OK: "{0}" ist im OSD-Katalog abgedeckt (alle Sprachen + {1}).' -f $OSName, $Deploy.OS.OSActivation) -ForegroundColor Green
        } else {
            Write-Host ('WARNUNG: "{0}" ist NICHT in der OSD-Liste!' -f $OSName) -ForegroundColor Yellow
            $candidates = @($names | Where-Object { $_ -match '25H2' })
            if ($candidates.Count -gt 0) {
                Write-Host 'Gelistete 25H2-Kandidaten:' -ForegroundColor Yellow
                $candidates | ForEach-Object { Write-Host ('  - {0}' -f $_) -ForegroundColor Yellow }
            } else {
                Write-Host 'Keine 25H2-Eintraege gefunden - OSD-Modul aktualisieren oder OSName pruefen.' -ForegroundColor Yellow
            }
            Write-Host 'Bei Abweichung: exakten String in config\deploy.json eintragen und im CHANGELOG notieren.' -ForegroundColor Yellow
            if ((Read-Host 'Trotzdem fortfahren? [j/n]') -notmatch '^[jJyY]') { exit 1 }
        }
    } catch {
        Write-Host ('Verifikation nicht moeglich ({0}) - offener Punkt, auf Hardware pruefen.' -f $_.Exception.Message) -ForegroundColor Yellow
    }
    }
    Write-Host ''

    # --- Schritt 3: Template + Workspace + WinPE + USB (Handoff §8) -----------
    Write-Host '==> OSDCloud-Template (einmalig, dauert einige Minuten)' -ForegroundColor Cyan
    # v1.3.0: -SetInputLocale de-de baut die DEUTSCHE Tastatur direkt ins WinPE
    # (Y/Z-Falle bei Passphrase/LOESCHEN). Der Parameter existiert nur am
    # Template, nicht an Edit-OSDCloudWinPE. Bestehende Sticks brauchen keinen
    # Neubau: boot/Start-Hephaistos.ps1 stellt das Layout zur Laufzeit per
    # wpeutil um (wirkt auf alle Sticks sofort); dieser Parameter macht es
    # für neu gebaute Sticks nativ.
    New-OSDCloudTemplate -SetInputLocale de-de
    Write-Host '==> OSDCloud-Workspace' -ForegroundColor Cyan
    New-OSDCloudWorkspace -WorkspacePath $WorkspacePath
    Write-Host '==> WinPE bauen (Dell- + WiFi-Treiber, StartURL -> boot/Start-Hephaistos.ps1)' -ForegroundColor Cyan
    Edit-OSDCloudWinPE -CloudDriver Dell,WiFi `
        -StartURL ("{0}/boot/Start-Hephaistos.ps1" -f $RawBase)
    Write-Host '==> USB-Stick erstellen (New-OSDCloudUSB) - Stick anstecken!' -ForegroundColor Cyan
    New-OSDCloudUSB
    Write-Host 'WinPE/USB-Erstellung abgeschlossen.' -ForegroundColor Green
    Write-Host ''
}

# --- Schritt 4: Stick-Inhalte synchronisieren --------------------------------
Write-Host '==> Stick-Inhalte synchronisieren (Offline-Fallback + Launcher)' -ForegroundColor Cyan
# Datenvolume von New-OSDCloudUSB heisst "OSDCloudUSB"; sonst Buchstabe abfragen.
$usbRoot = $null
if ($UsbDriveLetter) {
    $usbRoot = ('{0}:\' -f $UsbDriveLetter.TrimEnd(':','\'))
} else {
    try {
        $vol = Get-Volume -FileSystemLabel 'OSDCloudUSB' -ErrorAction Stop | Select-Object -First 1
        if ($vol -and $vol.DriveLetter) { $usbRoot = ('{0}:\' -f $vol.DriveLetter) }
    } catch { }
    if (-not $usbRoot) {
        $dl = (Read-Host 'Laufwerksbuchstabe des Stick-DATENVOLUMES (Label OSDCloudUSB), z.B. E').Trim()
        if (-not $dl) { Write-Host 'Abgebrochen - kein Laufwerk angegeben.' -ForegroundColor Red; exit 1 }
        $usbRoot = ('{0}:\' -f $dl.TrimEnd(':','\'))
    }
}
if (-not (Test-Path $usbRoot)) {
    Write-Host ("FEHLER: {0} nicht erreichbar." -f $usbRoot) -ForegroundColor Red
    exit 1
}
Write-Host ('Stick: {0}' -f $usbRoot) -ForegroundColor Gray

# Repo-Spiegel als Offline-Fallback (Pfad-Kontrakt: <Stick>:\_HEPHAISTOS\Fallback\)
$fallback = Join-Path $usbRoot '_HEPHAISTOS\Fallback'
foreach ($dir in @('boot','lib','oobe','abnahme','send','config','docs')) {
    $src = Join-Path $RepoRoot $dir
    if (-not (Test-Path $src)) { continue }
    $dst = Join-Path $fallback $dir
    if (Test-Path $dst) { Remove-Item -Path $dst -Recurse -Force }
    Copy-Item -Path $src -Destination $dst -Recurse -Force
    Write-Host ('  gespiegelt: {0} -> {1}' -f $dir, $dst) -ForegroundColor DarkGray
}

# Stick-Root-Launcher aus den Templates erzeugen ({{RAWBASE}} ersetzen)
$launchers = @(
    @{ Template = 'abnahme\START-ABNAHME.cmd'; Target = 'START-ABNAHME.cmd' },
    @{ Template = 'send\SEND-REPORTS.cmd';     Target = 'SEND-REPORTS.cmd' }
)
foreach ($l in $launchers) {
    $tpl = Join-Path $RepoRoot $l.Template
    if (-not (Test-Path $tpl)) {
        Write-Host ('WARNUNG: Template fehlt: {0}' -f $tpl) -ForegroundColor Yellow
        continue
    }
    $content = (Get-Content $tpl -Raw) -replace '\{\{RAWBASE\}\}', $RawBase
    $target  = Join-Path $usbRoot $l.Target
    # CMD-Dateien sind reines ASCII -> Encoding ASCII reicht und ist CP850-sicher.
    Set-Content -Path $target -Value $content -Encoding ASCII
    Write-Host ('  Launcher erzeugt: {0}' -f $target) -ForegroundColor DarkGray
}

# Ordnerstruktur (Secrets/Logs/HWID/Tools) anlegen
foreach ($dir in @('HEPHAISTOS-Secrets','Logs','HWID','_HEPHAISTOS\Tools')) {
    $p = Join-Path $usbRoot $dir
    if (-not (Test-Path $p)) { New-Item -Path $p -ItemType Directory -Force | Out-Null }
}
Write-Host 'Stick-Synchronisation abgeschlossen.' -ForegroundColor Green
Write-Host ''

# --- Schritt 5: Abschluss-Checkliste (Handoff §8) ----------------------------
Write-Host $bar -ForegroundColor DarkCyan
Write-Host ' NOCH VON HAND ZU ERLEDIGEN (pro Stick):' -ForegroundColor Cyan
Write-Host ('  [ ] Secrets-Blob erzeugen und kopieren nach {0}HEPHAISTOS-Secrets\' -f $usbRoot) -ForegroundColor Cyan
Write-Host '      -> tools\New-HephaistosSecrets.ps1 (Datei: hephaistos.secrets.enc.json)' -ForegroundColor DarkGray
Write-Host ('  [ ] CCTK-Paket kopieren nach {0}_HEPHAISTOS\Tools\' -f $usbRoot) -ForegroundColor Cyan
Write-Host '      -> vorentpacktes CCTK nach Tools\CCTK\ (applyconfig.bat) UND/ODER' -ForegroundColor DarkGray
Write-Host '         Pro16Plus_CCTK_x64.exe + vc_redist.x64.exe' -ForegroundColor DarkGray
Write-Host '         (zu gross/lizenzpflichtig fuers Repo)' -ForegroundColor DarkGray
if ($Deploy.Bios -and $Deploy.Bios.Packages) {
    Write-Host '      Modell-spezifische CCTK-Pakete (deploy.json Bios.Packages):' -ForegroundColor DarkGray
    foreach ($p in $Deploy.Bios.Packages.PSObject.Properties) {
        Write-Host ('        {0} ->  _HEPHAISTOS\Tools\{1}\' -f ([string]$p.Name).PadRight(16), $p.Value) -ForegroundColor DarkGray
    }
    Write-Host '        (fehlender Modell-Ordner faellt automatisch auf das Standard-Paket zurueck)' -ForegroundColor DarkGray
}
Write-Host '  [ ] Repo public schalten - die StartURL muss unauthentifiziert abrufbar sein' -ForegroundColor Cyan
Write-Host $bar -ForegroundColor DarkCyan
