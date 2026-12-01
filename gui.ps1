# PowerShell script to launch the WPF GUI for CAxPorter Utility
# ---------------------------------------------------------------
# This script loads the XAML layout defined in gui.xaml, wires up UI events,
# handles authentication, starts background jobs for each task, and provides
# progress / cancellation support.

# Load required .NET assembly for WPF
Add-Type -AssemblyName PresentationFramework

# Resolve paths relative to this script's location
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$xmlPath   = Join-Path $scriptDir 'gui.xaml'
$logPath   = Join-Path $env:APPDATA 'CAxPorter\log.txt'
$tokenPath = Join-Path $env:APPDATA 'CAxPorter\token.json'

# ---------------------------------------------------------------------
# Load XAML and create the window object
# ---------------------------------------------------------------------
[xml]$xaml = Get-Content -Path $xmlPath -Encoding UTF8
$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

# Helper to retrieve named elements from the XAML tree
function Get-UIElement($name) {
    return $window.FindName($name)
}

# ---------------------------------------------------------------------
# Global variables used across event handlers
# ---------------------------------------------------------------------
$global:CurrentJob = $null   # Holds the running background job (if any)
$global:IsAuthenticated = $false

# ---------------------------------------------------------------------
# UI helper functions
# ---------------------------------------------------------------------
function Show-Panel($panelName) {
    # Hide all panels first
    $panels = @('ImportPanel','ExportPanel','RenamePanel','DeletePanel','DocumentPanel')
    foreach ($p in $panels) {
        $panel = Get-UIElement $p
        if ($panel) { $panel.Visibility = 'Collapsed' }
    }
    # Show the requested panel
    $target = Get-UIElement $panelName
    if ($target) { $target.Visibility = 'Visible' }
}

function Set-AuthenticatedState([bool]$state) {
    $global:IsAuthenticated = $state
    # Enable/disable navigation based on auth state
    $navButtons = @('NavImport','NavExport','NavRename','NavDelete','NavDocument')
    foreach ($n in $navButtons) {
        $btn = Get-UIElement $n
        if ($btn) { $btn.IsEnabled = $state }
    }
    # Toggle Sign‑In / Sign‑Out visibility
    $signIn  = Get-UIElement 'SignInButton'
    $signOut = Get-UIElement 'SignOutButton'
    if ($state) {
        $signIn.Visibility  = 'Collapsed'
        $signOut.Visibility = 'Visible'
    } else {
        $signIn.Visibility  = 'Visible'
        $signOut.Visibility = 'Collapsed'
    }
}

function Update-Status([string]$message, [bool]$busy=$false) {
    $status = Get-UIElement 'StatusText'
    if ($status) { $status.Text = $message }
    $pb = Get-UIElement 'ProgressBar'
    if ($pb) {
        $pb.IsIndeterminate = $busy
        if (-not $busy) { $pb.Value = 0 }
    }
    $cancel = Get-UIElement 'CancelButton'
    if ($cancel) { $cancel.IsEnabled = $busy }
}

function Show-Error([string]$msg) {
    # Show modal error dialog
    [System.Windows.MessageBox]::Show($msg, 'Error', 'OK', 'Error') | Out-Null
    # Log to file (ensure directory exists)
    $logDir = Split-Path $logPath -Parent
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
    Add-Content -Path $logPath -Value "$(Get-Date -Format o): $msg"
}

# ---------------------------------------------------------------------
# Authentication handling
# ---------------------------------------------------------------------
$signInBtn = Get-UIElement 'SignInButton'
$signOutBtn = Get-UIElement 'SignOutButton'

$signInBtn.Add_Click({
    try {
        # Attempt to acquire a token via Microsoft Graph SDK (assumes module is installed)
        Connect-MgGraph -Scopes "Policy.ReadWrite.ConditionalAccess" -ErrorAction Stop
        $token = Get-MgContext
        $json = $token | ConvertTo-Json -Depth 5
        $tokenDir = Split-Path $tokenPath -Parent
        if (-not (Test-Path $tokenDir)) { New-Item -ItemType Directory -Path $tokenDir | Out-Null }
        Set-Content -Path $tokenPath -Value $json -Encoding UTF8
        Set-AuthenticatedState $true
        Update-Status "Authenticated"
    } catch {
        Show-Error "Sign‑In failed: $_"
    }
})

$signOutBtn.Add_Click({
    try {
        if (Test-Path $tokenPath) { Remove-Item $tokenPath -Force }
        Disconnect-MgGraph -ErrorAction SilentlyContinue
        Set-AuthenticatedState $false
        Update-Status "Signed out"
    } catch {
        Show-Error "Sign‑Out error: $_"
    }
})

# ---------------------------------------------------------------------
# Navigation button wiring (calls Show-Panel)
# ---------------------------------------------------------------------
$navMap = @{
    'NavImport'   = 'ImportPanel'
    'NavExport'   = 'ExportPanel'
    'NavRename'   = 'RenamePanel'
    'NavDelete'   = 'DeletePanel'
    'NavDocument' = 'DocumentPanel'
}
foreach ($kv in $navMap.GetEnumerator()) {
    $btn = Get-UIElement $kv.Key
    if ($btn) {
        $panelName = $kv.Value
        $btn.Add_Click({ Show-Panel $panelName })
    }
}

# ---------------------------------------------------------------------
# Cancel button handling
# ---------------------------------------------------------------------
$cancelBtn = Get-UIElement 'CancelButton'
$cancelBtn.Add_Click({
    if ($global:CurrentJob -and $global:CurrentJob.State -eq 'Running') {
        Stop-Job $global:CurrentJob | Out-Null
        Remove-Job $global:CurrentJob | Out-Null
        $global:CurrentJob = $null
        Update-Status "Operation cancelled" -busy $false
    }
})

# ---------------------------------------------------------------------
# Helper to run a script in the background and wire UI updates
# ---------------------------------------------------------------------
function Start-TaskJob([string]$scriptPath, [hashtable]$args) {
    if (-not (Test-Path $scriptPath)) {
        Show-Error "Script not found: $scriptPath"
        return
    }
    # Build argument list for the script block
    $argList = @()
    foreach ($k in $args.Keys) {
        $argList += "-$k"; $argList += $args[$k]
    }
    # Start the job
    $global:CurrentJob = Start-Job -ScriptBlock {
        param($path, $params)
        & $path @params
    } -ArgumentList $scriptPath, $argList
    Update-Status "Running $([System.IO.Path]::GetFileNameWithoutExtension($scriptPath))..." -busy $true
    # Register a completion handler
    Register-ObjectEvent -InputObject $global:CurrentJob -EventName StateChanged -Action {
        if ($Event.SourceEventArgs.NewState -eq 'Completed') {
            $result = Receive-Job $global:CurrentJob -ErrorAction SilentlyContinue
            if ($global:CurrentJob.ChildJobs[0].JobStateInfo.State -eq 'Failed') {
                $err = $global:CurrentJob.ChildJobs[0].Error | Out-String
                Show-Error "Task failed: $err"
                Update-Status "Failed" -busy $false
            } else {
                Update-Status "Completed" -busy $false
            }
            Remove-Job $global:CurrentJob -Force
            $global:CurrentJob = $null
        }
    } | Out-Null
}

# ---------------------------------------------------------------------
# Import panel logic
# ---------------------------------------------------------------------
$importBrowse = Get-UIElement 'ImportBrowseButton'
$importFile   = Get-UIElement 'ImportFilePath'
$importExec   = Get-UIElement 'ImportExecuteButton'
$importOverwrite = Get-UIElement 'ImportOverwrite'

$importBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'JSON Files (*.json)|*.json|All Files (*.*)|*.*'
    if ($dlg.ShowDialog() -eq 'OK') { $importFile.Text = $dlg.FileName }
})

$importExec.Add_Click({
    $path = $importFile.Text.Trim()
    if (-not (Test-Path $path)) { Show-Error 'Please select a valid JSON file.'; return }
    $overwrite = $importOverwrite.IsChecked
    $script = Join-Path $scriptDir 'scripts\import\Import-CAPolicies.ps1'
    $params = @{ 'FilePath' = $path; 'Overwrite' = $overwrite }
    Start-TaskJob $script $params
})

# ---------------------------------------------------------------------
# Export panel logic
# ---------------------------------------------------------------------
$exportBrowse = Get-UIElement 'ExportBrowseButton'
$exportFolder = Get-UIElement 'ExportFolderPath'
$exportExec   = Get-UIElement 'ExportExecuteButton'

$exportBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    if ($dlg.ShowDialog() -eq 'OK') { $exportFolder.Text = $dlg.SelectedPath }
})

$exportExec.Add_Click({
    $folder = $exportFolder.Text.Trim()
    if (-not (Test-Path $folder)) { Show-Error 'Please select a valid folder.'; return }
    $script = Join-Path $scriptDir 'scripts\export\Export-CAPolicies.ps1'
    $params = @{ 'FolderPath' = $folder }
    Start-TaskJob $script $params
})

# ---------------------------------------------------------------------
# Rename panel logic
# ---------------------------------------------------------------------
$renameExec = Get-UIElement 'RenameExecuteButton'
$renameId   = Get-UIElement 'RenamePolicyId'
$renameNew  = Get-UIElement 'RenameNewName'

$renameExec.Add_Click({
    $id   = $renameId.Text.Trim()
    $name = $renameNew.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($id) -or [string]::IsNullOrWhiteSpace($name)) {
        Show-Error 'Both Policy ID and New Name are required.'; return
    }
    $script = Join-Path $scriptDir 'scripts\rename\Rename-CAPolicies.ps1'
    $params = @{ 'PolicyId' = $id; 'NewName' = $name }
    Start-TaskJob $script $params
})

# ---------------------------------------------------------------------
# Delete panel logic
# ---------------------------------------------------------------------
$deleteExec = Get-UIElement 'DeleteExecuteButton'
$deleteIds  = Get-UIElement 'DeletePolicyIds'

$deleteExec.Add_Click({
    $ids = $deleteIds.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($ids)) { Show-Error 'Enter at least one Policy ID.'; return }
    $script = Join-Path $scriptDir 'scripts\delete\Delete-CAPolicies.ps1'
    $params = @{ 'PolicyIds' = $ids }
    Start-TaskJob $script $params
})

# ---------------------------------------------------------------------
# Document panel logic (OpenAI integration)
# ---------------------------------------------------------------------
$docExec = Get-UIElement 'DocumentExecuteButton'
$docIds  = Get-UIElement 'DocumentPolicyIds'

$docExec.Add_Click({
    $ids = $docIds.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($ids)) { Show-Error 'Enter at least one Policy ID.'; return }
    $script = Join-Path $scriptDir 'scripts\document\Document-CAPolicies.ps1'
    # Pass the OpenAI API key via environment variable (already expected by script)
    $params = @{ 'PolicyIds' = $ids }
    Start-TaskJob $script $params
})

# ---------------------------------------------------------------------
# Initial UI state (disable panels until authenticated)
# ---------------------------------------------------------------------
Set-AuthenticatedState $false

# Show the window and start the dispatcher loop
$null = $window.Show()
