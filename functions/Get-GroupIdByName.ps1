function Get-GroupIdByName {
    param (
        [string]$GroupName,
        [ValidateSet("v1.0", "beta")]
        [string]$ApiVersion = "v1.0",
        [bool]$CreateIfNotFound = $false
    )

    $filter = "displayName eq '$GroupName'"
    $escapedFilter = [uri]::EscapeDataString($filter)
    $uri = "https://graph.microsoft.com/$ApiVersion/groups?`$filter=$escapedFilter"

    try {
        $response = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType PSObject
        if ($response.value.Count -gt 0) {
            return $response.value[0].id
        }
    } catch {
        Write-Warning "Fehler beim Abfragen der Gruppe '$GroupName': $_"
    }

    if (-not $CreateIfNotFound) {
        Write-Warning "Gruppe '$GroupName' wurde nicht gefunden und wird nicht erstellt (CreateIfNotFound=$false)."
        return $null
    }

    # Gruppe erstellen
    # mailNickname darf keine Leerzeichen enthalten und max. 64 Zeichen lang sein
    $newGroupBody = @{
        displayName     = $GroupName
        mailEnabled     = $false
        securityEnabled = $true
        mailNickname    = if ($GroupName.Length -gt 64) {($GroupName -replace '\s', '').Substring(0,64)} else { $GroupName -replace '\s', '' }
        groupTypes      = @()
    }

    try {
        $newGroup = Invoke-MgGraphRequest `
            -Method POST `
            -Uri "https://graph.microsoft.com/$ApiVersion/groups" `
            -Body ($newGroupBody | ConvertTo-Json -Depth 3) `
            -ContentType "application/json" `
            -OutputType PSObject

        Write-Host "Gruppe '$GroupName' wurde erstellt mit ID: $($newGroup.id)" -ForegroundColor Green
        return $newGroup.id
    } catch {
        Write-Warning "Fehler beim Erstellen der Gruppe '$GroupName': $_"
        return $null
    }
}
