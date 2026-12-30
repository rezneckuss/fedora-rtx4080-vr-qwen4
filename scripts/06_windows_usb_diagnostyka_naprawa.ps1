# ==============================================================================
# Windows 11 (gość VM): diagnostyka USB/HID oraz ostrożny restart kontrolerów.
#
# Po skopiowaniu pliku do C:\Temp diagnostyka (tylko odczyt):
#   powershell -NoProfile -ExecutionPolicy Bypass -File C:\Temp\06_windows_usb_diagnostyka_naprawa.ps1
#
# restart TYLKO kontrolerów z błędem, po potwierdzeniu:
#   ... -File C:\Temp\06_windows_usb_diagnostyka_naprawa.ps1 -Apply
#
# restart WSZYSTKICH kontrolerów (może na chwilę zniknąć klawiatura/mysz):
#   ... -File C:\Temp\06_windows_usb_diagnostyka_naprawa.ps1 -Apply -RestartAll
#
# Nie usuwa sterowników, nie czyści rejestru i nie restartuje komputera.
# ==============================================================================

[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$RestartAll
)

$ErrorActionPreference = 'Continue'

function Write-Section {
    param([string]$Title)
    Write-Host ''
    Write-Host ('=' * 72) -ForegroundColor Cyan
    Write-Host $Title -ForegroundColor Cyan
    Write-Host ('=' * 72)
}

function Get-UsbRows {
    $classes = @('USBController', 'USB', 'HID', 'Keyboard', 'Mouse')
    $rows = @()
    foreach ($class in $classes) {
        $devices = @(Get-PnpDevice -Class $class -ErrorAction SilentlyContinue)
        foreach ($device in $devices) {
            $rows += [pscustomobject]@{
                Class       = $class
                Status      = [string]$device.Status
                ProblemCode = [string]$device.ProblemCode
                FriendlyName = [string]$device.FriendlyName
                InstanceId  = [string]$device.InstanceId
            }
        }
    }
    return $rows
}

Write-Section 'Windows 11 VM — diagnostyka USB / HID / klawiatury / myszy'
Write-Host "Data: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "PowerShell: $($PSVersionTable.PSVersion)"
Write-Host "Tryb: $(if ($Apply) { 'APPLY — wymaga potwierdzenia' } else { 'ODCZYT' })"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $isAdmin) {
    Write-Warning 'Nie masz uprawnień administratora. Odczyt może być niepełny; naprawę uruchom jako Administrator.'
}

$rows = @(Get-UsbRows)
if ($rows.Count -eq 0) {
    Write-Warning 'Nie udało się odczytać urządzeń PnP. Sprawdź, czy uruchamiasz skrypt w Windows 11 w VM, nie w Fedorze.'
} else {
    $rows | Format-Table -AutoSize Class, Status, ProblemCode, FriendlyName
}

Write-Section 'Kontrolery USB i urządzenia z błędem'
$controllers = @($rows | Where-Object { $_.Class -eq 'USBController' })
if ($controllers.Count -eq 0) {
    Write-Warning 'Brak wykrytych kontrolerów USBController.'
} else {
    $controllers | Format-Table -AutoSize Status, ProblemCode, FriendlyName, InstanceId
}
$problems = @($rows | Where-Object { $_.Status -ne 'OK' })
if ($problems.Count -eq 0) {
    Write-Host '[OK] Wszystkie odczytane urządzenia USB/HID/klawiatura/mysz mają status OK.' -ForegroundColor Green
} else {
    Write-Warning "Znaleziono $($problems.Count) urządzeń z statusem innym niż OK:"
    $problems | Format-List Class, Status, ProblemCode, FriendlyName, InstanceId
}
if (Get-Command pnputil -ErrorAction SilentlyContinue) {
    Write-Host ''
    Write-Host 'PnPUtil /enum-devices /problem (może zawierać również nieobecne, stare wpisy):'
    & pnputil /enum-devices /problem 2>$null
}

Write-Section 'Ostatnie zdarzenia systemowe związane z USB'
$since = (Get-Date).AddHours(-3)
$events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since } -ErrorAction SilentlyContinue |
    Where-Object {
        $_.ProviderName -match 'usb|xhci|HID|hidusb|usbhub|kbdclass|mouclass' -or
        $_.Message -match 'USB|XHCI|HID|device.*(fail|error|reset)|disconnect'
    } |
    Select-Object -First 80)
if ($events.Count -eq 0) {
    Write-Host 'Brak pasujących zdarzeń w ostatnich 3 godzinach (lub brak uprawnień do odczytu dziennika).'
} else {
    $events | Format-Table -AutoSize TimeCreated, ProviderName, Id
    $events | Select-Object -First 12 | ForEach-Object {
        Write-Host ''
        Write-Host "$($_.TimeCreated)  $($_.ProviderName)  ID=$($_.Id)"
        Write-Host ($_.Message -replace '\r?\n', ' ')
    }
}

Write-Section 'Uśpienie USB / zasilanie (tylko odczyt)'
powercfg /getactivescheme 2>$null
powercfg /devicequery wake_armed 2>$null

if (-not $Apply) {
    Write-Section 'Koniec diagnostyki — nic nie zmieniono'
    Write-Host 'Jeśli urządzenie znika, a logi pokazują reset/disconnect, sprawdź fizyczny hub, port i zasilanie.'
    Write-Host 'Naprawa kontrolerów: uruchom ten sam skrypt z -Apply.'
    return
}

# ------------------------------------------------------------------------------
# Apply: tylko kontrolery USB, nigdy nie usuwa sterowników ani urządzeń HID.
# ------------------------------------------------------------------------------
if (-not $isAdmin) {
    throw 'Naprawę uruchom w PowerShell jako Administrator.'
}
Write-Warning 'Restart kontrolerów USB może na kilka sekund odłączyć klawiaturę, mysz i inne urządzenia USB w VM.'
Write-Warning 'Nie wykonuj tego zdalnie bez alternatywnego wejścia. Skrypt nie restartuje komputera.'
$confirmation = Read-Host 'Wpisz NAPRAW, aby kontynuować (Enter anuluje)'
if ($confirmation -cne 'NAPRAW') {
    Write-Host 'Anulowano — nic nie zmieniono.'
    return
}

$allControllers = @($controllers | Where-Object { -not [string]::IsNullOrWhiteSpace($_.InstanceId) })
if ($allControllers.Count -eq 0) {
    throw 'Brak InstanceId kontrolerów USB; nie można bezpiecznie wybrać celów.'
}

if ($RestartAll) {
    $targets = $allControllers
    Write-Host 'Wybrano WSZYSTKIE kontrolery USB (-RestartAll).' -ForegroundColor Yellow
} else {
    $targets = @($allControllers | Where-Object { $_.Status -ne 'OK' })
    if ($targets.Count -eq 0) {
        Write-Host 'Kontrolery mają status OK. Nie restartuję wszystkich bez -RestartAll.' -ForegroundColor Yellow
        Write-Host 'Jeśli nadal brakuje urządzenia, uruchom -Apply -RestartAll albo najpierw sprawdź hub/port sprzętowo.'
        return
    }
    Write-Host "Wybrano $($targets.Count) kontrolerów z błędem." -ForegroundColor Yellow
}

if (-not (Get-Command pnputil -ErrorAction SilentlyContinue)) {
    throw 'Nie znaleziono pnputil.exe; nie wykonuję restartu kontrolerów.'
}

foreach ($target in $targets) {
    Write-Host ''
    Write-Host "Restart: $($target.FriendlyName)" -ForegroundColor Cyan
    Write-Host "InstanceId: $($target.InstanceId)"
    try {
        # Restart jednego konkretnego urządzenia, bez usuwania sterownika
        # i bez ręcznego pozostawiania go w stanie wyłączonym.
        $restartOutput = & pnputil /restart-device $target.InstanceId 2>&1
        $restartCode = $LASTEXITCODE
        if ($restartCode -eq 0) {
            Write-Host '[OK] Kontroler zrestartowany.' -ForegroundColor Green
        } else {
            Write-Warning "pnputil zwrócił kod $restartCode dla $($target.FriendlyName)."
            $restartOutput | ForEach-Object { Write-Host $_ }
        }
    } catch {
        Write-Warning "Nie udało się zrestartować $($target.FriendlyName): $($_.Exception.Message)"
    }
}

Write-Section 'Stan po naprawie'
$after = @(Get-UsbRows)
$after | Format-Table -AutoSize Class, Status, ProblemCode, FriendlyName
Write-Host ''
Write-Host 'Jeśli problem nadal występuje, nie zgaduję uszkodzenia sprzętu.' -ForegroundColor Yellow
Write-Host 'Sprawdź na Fedorze lsusb -t oraz raport 04_diagnostyka_usb_win11.sh.'
Write-Host 'Po pełnym starcie Windows na hoście: win11-vr pad (tylko dla pada Xbox).'
