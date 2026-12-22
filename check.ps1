# Alerts when a home at Canvas Living Rotterdam Brainpark becomes available under a price limit.
# Runs on Windows PowerShell 5.1 and PowerShell 7. Keep this file plain ASCII.
param(
    [double]$MaxRent = 1300,        # listed monthly rent, excluding service costs
    [string[]]$SkipTypes = @(),     # e.g. 'Student Apartment' to ignore those homes
    [string]$StateFile = (Join-Path $PSScriptRoot 'state.json'),
    [string]$FeedFile,              # read the listings from a file (for testing)
    [switch]$DryRun,                # print alerts instead of sending them
    [switch]$SendTest               # send one test notification and stop
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$api = 'https://api.presendoo.app/public/api/projects/c74302f0-c0e2-4ce5-b145-08b42c94cb7a'
$page = 'https://canvas-living-at-rotterdam-brainpark.presendoo.app/views/brainpark'
$failuresBeforeWarning = 3
$inv = [Globalization.CultureInfo]::InvariantCulture
$euro = [string][char]0x20AC

function Send-Alert([string]$Title, [string]$Message, [int]$Priority = 5) {
    if ($DryRun) { Write-Host "ALERT [$Title]`n$Message`n"; return }
    if (-not $env:NTFY_TOPIC) { throw 'The NTFY_TOPIC secret is not set.' }
    $body = @{ topic = $env:NTFY_TOPIC.Trim(); title = $Title; message = $Message; priority = $Priority; click = $page } | ConvertTo-Json
    Invoke-RestMethod -Method Post -Uri 'https://ntfy.sh' -ContentType 'application/json; charset=utf-8' `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 30 | Out-Null
}

function ConvertTo-Amount($Value) {
    $n = 0.0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float, $inv, [ref]$n)) { return $n }
    return 0.0
}

function Get-Units {
    if ($FeedFile) { $feed = Get-Content -Raw $FeedFile | ConvertFrom-Json }
    else { $feed = Invoke-RestMethod -Uri "$api/units" -TimeoutSec 60 }
    $units = @($feed.data | Where-Object { $_ })
    if ($units.Count -eq 0) { throw 'The site returned no homes.' }
    if ($feed.meta.total -and $units.Count -lt $feed.meta.total) { throw "The site returned $($units.Count) of $($feed.meta.total) homes." }
    if (@($units | Where-Object { -not $_.uuid -or -not $_.availability }).Count) { throw 'The listing format has changed.' }
    return $units
}

# Extra details are nice to have: an alert still goes out if they cannot be read.
function Get-Details($Unit) {
    $out = @{ type = ''; service = 0.0; furnishing = 0.0 }
    try {
        $fields = (Invoke-RestMethod -Uri "$api/units/$($Unit.uuid)/fields?locale=en-GB" -TimeoutSec 30).fields
        foreach ($f in $fields) {
            switch ($f.external_identifier) {
                'apartmentType' { if ($f.value) { $out.type = [string]@($f.value.options)[0].label } }
                'serviceCosts' { if ($f.value) { $out.service = ConvertTo-Amount $f.value.raw } }
                'furnishingCosts' { if ($f.value) { $out.furnishing = ConvertTo-Amount $f.value.raw } }
            }
        }
    } catch { Write-Host "Could not read details for $($Unit.name): $($_.Exception.Message)" }
    return $out
}

function Format-Home($Unit, $Info) {
    $rent = ConvertTo-Amount $Unit.price
    if ($rent -gt 0 -and -not $Unit.hide_price) { $line = "Rent $euro$($rent.ToString('0', $inv))" } else { $line = 'Rent not listed' }
    if ($Info.service -gt 0) { $line += ", service costs $euro$($Info.service.ToString('0', $inv))" }
    if ($Info.furnishing -gt 0) { $line += ", furnishing $euro$($Info.furnishing.ToString('0', $inv))" }
    $lines = @($Unit.name, $line)
    if ($Info.type) { $lines += "Type: $($Info.type)" }
    $lines += "Floor $($Unit.floor_number)"
    return ($lines -join "`n")
}

if ($SendTest) {
    Send-Alert 'Brainpark tracker: test' 'Notifications work. You will hear from me when a home comes free.' 3
    Write-Host 'Test notification sent.'
    exit 0
}

$alerted = @(); $failures = 0; $warned = $false
if (Test-Path $StateFile) {
    $old = Get-Content -Raw $StateFile | ConvertFrom-Json
    $alerted = @($old.alerted | Where-Object { $_ })
    $failures = [int]$old.failures
    $warned = [bool]$old.warned
}
$ok = $true

$units = $null
try { $units = @(Get-Units) }
catch {
    $ok = $false
    Write-Host "Could not read the listings: $($_.Exception.Message)"
    $failures = [Math]::Min($failures + 1, $failuresBeforeWarning)
    if ($failures -ge $failuresBeforeWarning -and -not $warned) {
        try {
            Send-Alert 'Brainpark tracker cannot read the site' "It failed $failuresBeforeWarning checks in a row. Check the page yourself until it recovers." 4
            $warned = $true
        } catch { Write-Host "Could not send the warning: $($_.Exception.Message)" }
    }
}

if ($units) {
    $failures = 0
    if ($warned) {
        try { Send-Alert 'Brainpark tracker works again' 'It can read the listings again.' 3; $warned = $false }
        catch { $ok = $false; Write-Host "Could not send the recovery message: $($_.Exception.Message)" }
    }

    # A home with no usable price is included, so that it is never missed silently.
    $matching = @($units | Where-Object {
        $_.availability -eq 'available' -and -not $_.disabled -and
        ($_.hide_price -or (ConvertTo-Amount $_.price) -lt $MaxRent)
    })
    # Forget homes that are gone, so they alert again if they come back.
    $ids = @($matching | ForEach-Object { $_.uuid })
    $alerted = @($alerted | Where-Object { $ids -contains $_ })

    $fresh = @()
    foreach ($u in @($matching | Where-Object { $alerted -notcontains $_.uuid } | Sort-Object { ConvertTo-Amount $_.price })) {
        $info = Get-Details $u
        if ($info.type -and $SkipTypes -contains $info.type) { continue }
        $fresh += [pscustomobject]@{ id = $u.uuid; text = (Format-Home $u $info) }
    }
    Write-Host "$($units.Count) homes, $(@($units | Where-Object { $_.availability -eq 'available' }).Count) available, $($matching.Count) under $MaxRent, $($fresh.Count) new."

    # One message per home, or groups of 10 when many are released at once.
    if ($fresh.Count -gt 5) { $size = 10 } else { $size = 1 }
    for ($i = 0; $i -lt $fresh.Count; $i += $size) {
        $group = @($fresh[$i..([Math]::Min($i + $size, $fresh.Count) - 1)])
        if ($size -eq 1) { $title = 'Brainpark: home available' } else { $title = "Brainpark: $($group.Count) homes available" }
        try {
            Send-Alert $title (($group | ForEach-Object { $_.text }) -join "`n`n")
            $alerted += @($group | ForEach-Object { $_.id })
        } catch { $ok = $false; Write-Host "Alert not sent, will retry next check: $($_.Exception.Message)" }
    }
}

# The month makes the file change at least monthly: GitHub pauses schedules in repositories idle for 60 days.
$state = [ordered]@{ alerted = @($alerted | Sort-Object); failures = $failures; warned = $warned; month = (Get-Date).ToUniversalTime().ToString('yyyy-MM', $inv) }
$json = ($state | ConvertTo-Json) + "`n"
[IO.File]::WriteAllText([IO.Path]::GetFullPath($StateFile), $json)

# A failed run makes GitHub email the owner, as a second channel.
if (-not $ok) { exit 1 }
exit 0
