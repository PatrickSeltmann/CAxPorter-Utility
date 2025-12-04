function Prepare-CAPolicyImport {
    param (
        [Parameter(Mandatory)]
        [object]$Policy,

        [Parameter(Mandatory)]
        [string]$JsonFilePath,

        [Parameter(Mandatory)]
        [string]$PolicyState,

        [string]$CAPolicyPrefix
    )

    # =========================================================================
    # 1. GATEKEEPER: LICENSE CHECK
    # =========================================================================
    
    # We check the license ONLY ONCE and cache the result in a script-scope variable.
    if ($null -eq $script:HasWorkloadIdentityLicense) {
        if (-not $GUI) { Write-Verbose -Verbose "Checking Tenant Licenses..." }
        
        # Check for 'WORKLOAD_IDENTITY_PREMIUM'
        $WorkloadSku = Get-MgSubscribedSku -All -ErrorAction SilentlyContinue | 
                       Where-Object { $_.SkuPartNumber -eq "WORKLOAD_IDENTITY_PREMIUM" -and $_.PrepaidUnits.Enabled -gt 0 }
        
        $script:HasWorkloadIdentityLicense = [bool]$WorkloadSku
        
        if ($script:HasWorkloadIdentityLicense) {
            if (-not $GUI) { Write-Host " [LICENSE] Workload Identity Premium detected. Service Principal policies allowed." -ForegroundColor Cyan }
        } else {
            if (-not $GUI) { Write-Warning " [LICENSE] Workload Identity Premium NOT detected. Service Principal policies will be skipped." }
        }
    }

    # =========================================================================
    # 2. GATEKEEPER: PRE-VALIDATION
    # =========================================================================

    # Check if this specific policy targets Service Principals
    $IsWorkloadPolicy = ($Policy.conditions.clientApplications -and 
                         $Policy.conditions.clientApplications.includeServicePrincipals -and 
                         $Policy.conditions.clientApplications.includeServicePrincipals.Count -gt 0)

    # If it is a Workload Policy AND we don't have the license -> STOP IMMEDIATELY
    if ($IsWorkloadPolicy -and -not $script:HasWorkloadIdentityLicense) {
        Write-Warning "SKIPPING '$($Policy.displayName)': Requires Workload Identity Premium license which is missing."
        return 
    }

    # =========================================================================
    # 3. STANDARD PROCESSING
    # =========================================================================

    if (-not $GUI) {
        Write-Verbose -Verbose -Message "Deploying Conditional Access policy: $($Policy.displayName)"
    }
    
    $Policy.state = $PolicyState
    
    # Remove unneeded properties
    $Policy.PSObject.Properties.Remove('createdDateTime')
    $Policy.PSObject.Properties.Remove('modifiedDateTime')
    $Policy.PSObject.Properties.Remove('id')
    
    if ($CAPolicyPrefix) {
        $Policy.DisplayName = "$CAPolicyPrefix$($Policy.DisplayName)"
    }
    
    # --- CRITICAL FIX: USER RESOLUTION LOGIC ---
    # Your previous version fails here because it tries to find a user named "None"
    if ($Policy.Conditions.Users.IncludeUsers) {
        $Policy.Conditions.Users.IncludeUsers = @(
            $Policy.Conditions.Users.IncludeUsers | ForEach-Object { 
                # Bypass lookup for 'None' and 'All' to prevent data corruption
                if ($_ -eq 'None' -or $_ -eq 'All') {
                    $_ 
                }
                else {
                    Get-UserIdByDisplayName -DisplayName $_ -ApiVersion "v1.0" 
                }
            }
        )
    }
    
    if ($Policy.Conditions.Users.ExcludeUsers) {
        $Policy.Conditions.Users.ExcludeUsers = @(
            $Policy.Conditions.Users.ExcludeUsers | ForEach-Object { 
                if ($_ -eq 'None' -or $_ -eq 'All' -or $_ -eq 'GuestsOrExternalUsers') {
                    $_ 
                }
                else {
                    Get-UserIdByDisplayName -DisplayName $_ -ApiVersion "v1.0"
                }
            }
        )
    }

    if ($Policy.Conditions.Users.IncludeGroups) {
        $Policy.Conditions.Users.IncludeGroups = @(
            $Policy.Conditions.Users.IncludeGroups |
            ForEach-Object {
                $id = Get-GroupIdByName -GroupName $_ -ApiVersion "v1.0" -CreateIfNotFound:$true
                if ($id) { $id }
                else { Write-Warning "Überspringe ungültige oder nicht gefundene Include-Gruppe: '$_'" }
            }
        )
    }

    if ($Policy.Conditions.Users.ExcludeGroups) {
        $Policy.Conditions.Users.ExcludeGroups = @(
            $Policy.Conditions.Users.ExcludeGroups |
            ForEach-Object {
                $id = Get-GroupIdByName -GroupName $_ -ApiVersion "v1.0" -CreateIfNotFound:$true
                if ($id) { $id }
                else { Write-Warning "Überspringe ungültige oder nicht gefundene Exclude-Gruppe: '$_'" }
            }
        )
    }

    if ($Policy.Conditions.Users.IncludeRoles) {
        $Policy.Conditions.Users.IncludeRoles = @($Policy.Conditions.Users.IncludeRoles | ForEach-Object {
                $roleId = Get-RoleIdByName -RoleName $_ -ApiVersion "v1.0"
                if ($roleId) { $roleId }
            })
    }
    if ($Policy.Conditions.Users.ExcludeRoles) {
        $Policy.Conditions.Users.ExcludeRoles = @($Policy.Conditions.Users.ExcludeRoles | ForEach-Object {
                $roleId = Get-RoleIdByName -RoleName $_ -ApiVersion "v1.0"
                if ($roleId) { $roleId }
            })
    }
    
    if ($Policy.GrantControls.authenticationStrength -and $Policy.GrantControls.authenticationStrength.displayName) {
        $authStrengthName = $Policy.GrantControls.authenticationStrength.displayName
        $allowedCombinations = $Policy.GrantControls.authenticationStrength.allowedCombinations
        $authStrengthId = GetOrCreate-AuthenticationStrengthIdByName -AuthStrengthName $authStrengthName -AllowedCombinations $allowedCombinations
        if ($authStrengthId) {
            $Policy.GrantControls.authenticationStrength = @{ id = $authStrengthId }
        }
    }
    
    if ($Policy.Conditions.Applications.includeApplications) {
        $Policy.Conditions.Applications.includeApplications = @(
            $Policy.Conditions.Applications.includeApplications | ForEach-Object {
                $appId = Get-ApplicationIdByName -AppName $_
                if ($appId) { $appId }
            }
        )
    }
    
    if ($Policy.Conditions.Applications.excludeApplications) {
        $Policy.Conditions.Applications.excludeApplications = @(
            $Policy.Conditions.Applications.excludeApplications | ForEach-Object {
                $appId = Get-ApplicationIdByName -AppName $_
                if ($appId) { $appId }
            }
        )
    }
    
    if ($Policy.GrantControls.termsOfUse) {
        $Policy.GrantControls.termsOfUse = @(
            $Policy.GrantControls.termsOfUse | ForEach-Object {
                $touDisplayName = $_.displayName
                $PdfPath = Join-Path -Path (Split-Path -Path $JsonFilePath -Parent) -ChildPath ("$($touDisplayName).pdf")
                $ToUId = GetOrCreate-TermsOfUse -ToUConfig $_ -PdfFilePath $PdfPath
                if ($ToUId) {
                    Start-Sleep -Seconds 15
                    $ToUId
                }
                else {
                    throw "Error when creating or retrieving the Terms of Use '$touDisplayName'. Import canceled."
                }
            }
        )
    }
    
    if ($Policy.Conditions.Locations.IncludeLocations) {
        $Policy.Conditions.Locations.IncludeLocations = @(
            $Policy.Conditions.Locations.IncludeLocations | ForEach-Object {
                GetOrCreate-NamedLocation -LocationConfig $_
            }
        )
    }
    
    if ($Policy.Conditions.Locations.ExcludeLocations) {
        $Policy.Conditions.Locations.ExcludeLocations = @(
            $Policy.Conditions.Locations.ExcludeLocations | ForEach-Object {
                GetOrCreate-NamedLocation -LocationConfig $_
            }
        )
    }
    
    if (-not $Policy.Conditions.Applications) {
        $Policy.Conditions.Applications = [PSCustomObject]@{}
    }

    # This block only runs if the License Gatekeeper passed.
    if ($IsWorkloadPolicy) {
        
        $SourceDirSyncId = "d4195a64-ee95-475c-92c3-abcdaed6c90f" 
        $DirSyncPrefix   = "ConnectSyncProvisioning_"
        
        # Flatten array to strings for safe comparison
        $SPList = @($Policy.Conditions.clientApplications.includeServicePrincipals | ForEach-Object { $_.ToString() })

        if ($SPList -contains $SourceDirSyncId) {
             
             if (-not $GUI) { Write-Host "Resolving DirSync Service Principal..." -ForegroundColor Cyan }

             $LocalDirSyncSP = Get-MgServicePrincipal -Filter "startswith(displayName, '$DirSyncPrefix')" -ConsistencyLevel eventual -CountVariable c -ErrorAction SilentlyContinue | Select-Object -First 1

             if ($LocalDirSyncSP) {
                if (-not $GUI) { Write-Host "Found local DirSync SP: $($LocalDirSyncSP.DisplayName)" -ForegroundColor Green }

                # Swap ID
                $NewList = $SPList | Where-Object { $_ -ne $SourceDirSyncId }
                $NewList += $LocalDirSyncSP.Id
                $Policy.Conditions.clientApplications.includeServicePrincipals = @($NewList)

                # IMPORTANT: Force Users to None to satisfy API requirements (Error 1072)
                $Policy.Conditions.Users = @{ 
                    includeUsers = @("None")
                    excludeUsers = @()
                    includeGroups = @()
                    excludeGroups = @()
                    includeRoles = @()
                    excludeRoles = @()
                }
             }
             else {
                 Write-Warning "License OK, but local DirSync Account (starts with '$DirSyncPrefix') not found. Skipping import to prevent errors."
                 return
             }
        }
    }

    # Authentication Contexts
    if ($Policy.Conditions.Applications.includeAuthenticationContextClassReferences) {
        $acRefs = $Policy.Conditions.Applications.includeAuthenticationContextClassReferences

        if ($acRefs -is [System.Collections.IEnumerable] -and $acRefs[0] -is [psobject] -and $acRefs[0].id) {
            $ids = @()

            foreach ($ac in $acRefs) {
                $id = $ac.id
                $displayName = if ($ac.displayName) { $ac.displayName } else { "Imported Context $id" }
                $description = if ($ac.description) { $ac.description } else { "Imported via CAxPorter" }
                $isAvailable = if ($null -eq $ac.isAvailable -or $ac.isAvailable -eq "") { $true } else { [bool]$ac.isAvailable }

                GetOrCreate-AuthenticationContext -Id $id -DisplayName $displayName -Description $description -IsAvailable $isAvailable

                $ids += $id
            }
            $Policy.Conditions.Applications.includeAuthenticationContextClassReferences = $ids
        }
        $Policy.Conditions.Applications.includeApplications = @()
        $Policy.Conditions.Applications.excludeApplications = @()
    }

    
    try {
        if (-not $GUI) { Write-Host "Final Payload: " ($Policy | ConvertTo-Json -Depth 5) }
        
        $global:test = $Policy
        $response = Invoke-MgGraphRequest `
            -Method POST `
            -Uri 'https://graph.microsoft.com/beta/identity/conditionalAccess/policies' `
            -Body ($Policy | ConvertTo-Json -Depth 10 -Compress) `
            -ContentType "application/json"
    
        if (-not $GUI) {
            Write-Host "Successfully created: $($Policy.DisplayName)" -ForegroundColor Green
        }
    }
    catch {
        Write-Error -Message "Error while creating the policy '$($Policy.DisplayName)': $_"
    }
}