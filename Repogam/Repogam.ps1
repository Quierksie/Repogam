#Requires -Version 5.1
<#
    Repogam - your own Windows setup tool.

    Tabs:  Tweaks (debloat)  |  Startup (boot)  |  Install (apps)  |  Customize (looks)

    Everything the tool can do lives in the data\*.json files, so you can add
    your own tweaks, apps and looks without touching this script.
    Every change it makes is written to the log (and repogam.log) so you can
    see exactly what happened.
#>

# ---------------------------------------------------------------------------
# 1. Make sure we're running as admin (re-launch ourselves if not)
# ---------------------------------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -STA -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    exit
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$Version     = '1.2.0'      # keep in sync with version.txt
$Root        = $PSScriptRoot
$DataDir     = Join-Path $Root 'data'      # comes with Repogam, replaced on update
$MyDir       = Join-Path $Root 'my'        # YOUR additions, never touched by updates
$ProfilesDir = Join-Path $Root 'profiles'
$LogFile     = Join-Path $Root 'repogam.log'
New-Item -ItemType Directory -Path $ProfilesDir, $MyDir -Force | Out-Null
$script:StartupNotes = @()

function Read-Json([string]$name) {
    Get-Content -LiteralPath (Join-Path $DataDir $name) -Raw -Encoding UTF8 | ConvertFrom-Json
}
$TweakData = Read-Json 'tweaks.json'
$AppData   = Read-Json 'apps.json'
$LookData  = Read-Json 'customize.json'

# --- Your own additions in my\*.json get merged on top (same id = yours wins) ---
$MyTemplates = @{
    'tweaks.json'    = '{ "tweaks": [] }'
    'apps.json'      = '{ "categories": [] }'
    'customize.json' = '{ "looks": [], "configLinks": [] }'
}
foreach ($k in $MyTemplates.Keys) {
    $p = Join-Path $MyDir $k
    if (-not (Test-Path -LiteralPath $p)) { Set-Content -LiteralPath $p -Value $MyTemplates[$k] -Encoding UTF8 }
}
function Read-MyJson([string]$name) {
    try { Get-Content -LiteralPath (Join-Path $MyDir $name) -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { $script:StartupNotes += "Couldn't read my\$name (typo in the file?): $($_.Exception.Message)"; $null }
}
function Merge-ById($shipped, $mine) {
    $mine = @($mine | Where-Object { $_ })
    $mineIds = @($mine | ForEach-Object { $_.id })
    @(@($shipped | Where-Object { $_ -and ($mineIds -notcontains $_.id) }) + $mine)
}
# Extra tweak files shipped with Repogam (data\tweaks-*.json) are merged in too
foreach ($f in @(Get-ChildItem -LiteralPath $DataDir -Filter 'tweaks-*.json' -ErrorAction SilentlyContinue)) {
    try { $extra = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json; $TweakData.tweaks = Merge-ById $TweakData.tweaks $extra.tweaks }
    catch { $script:StartupNotes += "Couldn't read data\$($f.Name): $($_.Exception.Message)" }
}

# --- Your Repogam settings (Settings tab), kept across updates ---
$SettingsPath = Join-Path $Root 'settings.json'
$script:Settings = [pscustomobject]@{ warnConflicts = $true; groupApps = $true; showAdvanced = $true; showBreaks = $true }
if (Test-Path -LiteralPath $SettingsPath) {
    try {
        $saved = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($prop in $saved.PSObject.Properties) { if ($script:Settings.PSObject.Properties[$prop.Name]) { $script:Settings.($prop.Name) = [bool]$prop.Value } }
    } catch { $script:StartupNotes += "Couldn't read settings.json, using defaults." }
}
function Save-Settings { $script:Settings | ConvertTo-Json | Set-Content -LiteralPath $SettingsPath -Encoding UTF8 }
$script:Rebuilding = $false

$MyTweaks = Read-MyJson 'tweaks.json'
if ($MyTweaks) { $TweakData.tweaks = Merge-ById $TweakData.tweaks $MyTweaks.tweaks }
$MyApps = Read-MyJson 'apps.json'
if ($MyApps) {
    foreach ($cat in @($MyApps.categories | Where-Object { $_ })) {
        $existing = @($AppData.categories | Where-Object { $_.name -eq $cat.name })[0]
        if ($existing) { $existing.apps = Merge-ById $existing.apps $cat.apps }
        else { $AppData.categories = @($AppData.categories) + $cat }
    }
}
$MyLooks = Read-MyJson 'customize.json'
if ($MyLooks) {
    $LookData.looks = Merge-ById $LookData.looks $MyLooks.looks
    $LookData.configLinks = @(@($LookData.configLinks) + @($MyLooks.configLinks | Where-Object { $_ }))
}

# Things Repogam will NEVER touch, even if a json file asks it to.
# (Security, Windows Update, Xbox/Game Pass and anti-cheat.)
$ProtectedServices = @(
    'WinDefend','WdNisSvc','SecurityHealthService','mpssvc','BFE',
    'wuauserv','UsoSvc','WaaSMedicSvc','BITS','CryptSvc',
    'XblAuthManager','XblGameSave','XboxNetApiSvc','XboxGipSvc','GamingServices','GamingServicesNet',
    'vgc','vgk','EasyAntiCheat','EasyAntiCheat_EOS','BEService','FACEIT'
)
$ProtectedApps = @(
    'Microsoft.WindowsStore','Microsoft.StorePurchaseApp','Microsoft.DesktopAppInstaller','Microsoft.SecHealthUI',
    'Microsoft.GamingApp','Microsoft.XboxIdentityProvider','Microsoft.Xbox.TCUI','Microsoft.XboxGamingOverlay',
    'Microsoft.XboxSpeechToTextOverlay','Microsoft.VCLibs*','Microsoft.UI.Xaml*','Microsoft.NET.*','Microsoft.WindowsAppRuntime*'
)

# ---------------------------------------------------------------------------
# 2. Logging
# ---------------------------------------------------------------------------
$script:Window = $null
$script:LogBox = $null

function Update-UI {
    if ($script:Window) {
        $script:Window.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
    }
}

function Write-Log([string]$msg) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg
    Add-Content -LiteralPath $LogFile -Value $line -ErrorAction SilentlyContinue
    if ($script:LogBox) {
        $script:LogBox.AppendText($line + "`r`n")
        $script:LogBox.ScrollToEnd()
        Update-UI
    }
}

# ---------------------------------------------------------------------------
# 3. The building blocks: registry, services, scheduled tasks, apps, commands
# ---------------------------------------------------------------------------
function Get-RegValue([string]$path, [string]$name) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Get-Item -LiteralPath $path).GetValue($name, $null)
}

function Set-RegValue([string]$path, [string]$name, $value, [string]$kind) {
    if (-not (Test-Path -LiteralPath $path)) { New-Item -Path $path -Force | Out-Null }
    if ($name -eq '') {
        Set-Item -LiteralPath $path -Value $value          # the key's (Default) value
    } else {
        New-ItemProperty -LiteralPath $path -Name $name -Value $value -PropertyType $kind -Force | Out-Null
    }
}

function Test-ProtectedApp([string]$name) {
    foreach ($p in $ProtectedApps) { if ($name -like $p) { return $true } }
    return $false
}

$ServiceStartMap = @{ 'Disabled' = 'disabled'; 'Manual' = 'demand'; 'Automatic' = 'auto'; 'AutomaticDelayed' = 'delayed-auto' }

function Invoke-Action($a, [bool]$Undo = $false) {
    switch ($a.type) {

        'registry' {
            $kind = if ($a.kind) { $a.kind } else { 'DWord' }
            $shown = if ($a.name) { $a.name } else { '(Default)' }
            if (-not $Undo) {
                Set-RegValue $a.path $a.name $a.value $kind
                Write-Log "  registry  $($a.path) -> $shown = $($a.value)"
            } elseif ($null -ne $a.undoValue) {
                Set-RegValue $a.path $a.name $a.undoValue $kind
                Write-Log "  registry  $($a.path) -> $shown = $($a.undoValue)"
            } else {
                if (Test-Path -LiteralPath $a.path) { Remove-ItemProperty -LiteralPath $a.path -Name $a.name -ErrorAction SilentlyContinue }
                Write-Log "  registry  removed $($a.path) -> $shown (back to Windows default)"
            }
        }

        'deleteKey' {
            if ($a.path -notlike 'HKCU:\Software\*') { Write-Log "  SKIPPED: deleteKey only works under HKCU:\Software ($($a.path))"; return }
            if (Test-Path -LiteralPath $a.path) { Remove-Item -LiteralPath $a.path -Recurse -Force }
            Write-Log "  registry  removed key $($a.path)"
        }

        'service' {
            if ($ProtectedServices -contains $a.name) { Write-Log "  SKIPPED protected service $($a.name)"; return }
            if (-not (Get-Service -Name $a.name -ErrorAction SilentlyContinue)) { Write-Log "  service $($a.name) not on this PC, skipping"; return }
            $start = if ($Undo) { $a.undoStartup } else { $a.startup }
            $out = & sc.exe config $a.name start= $ServiceStartMap[$start] 2>&1
            if ($LASTEXITCODE -ne 0) { throw "sc.exe couldn't change $($a.name): $out" }
            if ($start -eq 'Disabled') { Stop-Service -Name $a.name -Force -ErrorAction SilentlyContinue }
            Write-Log "  service   $($a.name) -> $start"
        }

        'task' {
            $t = Get-ScheduledTask -TaskPath $a.taskPath -TaskName $a.taskName -ErrorAction SilentlyContinue
            if (-not $t) { Write-Log "  task $($a.taskName) not on this PC, skipping"; return }
            if ($Undo) { $t | Enable-ScheduledTask -ErrorAction Stop | Out-Null; Write-Log "  task      enabled $($a.taskPath)$($a.taskName)" }
            else       { $t | Disable-ScheduledTask -ErrorAction Stop | Out-Null; Write-Log "  task      disabled $($a.taskPath)$($a.taskName)" }
        }

        'appx' {
            if ($Undo) { Write-Log "  $($a.name): reinstall it from the Microsoft Store if you want it back"; return }
            $pkgs = @(Get-AppxPackage -AllUsers -Name $a.name -ErrorAction SilentlyContinue | Where-Object { -not (Test-ProtectedApp $_.Name) })
            $prov = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like $a.name -and -not (Test-ProtectedApp $_.DisplayName) })
            if ($pkgs.Count -eq 0 -and $prov.Count -eq 0) { Write-Log "  app $($a.name) not installed, skipping"; return }
            foreach ($p in $pkgs) { Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction SilentlyContinue }
            foreach ($p in $prov) { Remove-AppxProvisionedPackage -Online -PackageName $p.PackageName -ErrorAction SilentlyContinue | Out-Null }
            Write-Log "  app       removed $($a.name)"
        }

        'command' {
            $cmd = if ($Undo) { $a.undo } else { $a.run }
            if (-not $cmd) { Write-Log '  (no undo for this step)'; return }
            Write-Log "  command   $cmd"
            $out = & cmd.exe /c $cmd 2>&1
            if ($out) { Write-Log ('            ' + (($out | Out-String).Trim() -replace '\s+', ' ')) }
        }

        default { Write-Log "  unknown action type '$($a.type)'" }
    }
}

function Invoke-Actions($list, [bool]$Undo = $false) {
    $items = @($list)
    if ($Undo) { [array]::Reverse($items) }
    foreach ($a in $items) {
        try { Invoke-Action $a $Undo } catch { Write-Log "  ERROR: $($_.Exception.Message)" }
    }
}

function Restart-Explorer {
    Write-Log 'Restarting Explorer so the taskbar picks up changes...'
    Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
    if (-not (Get-Process -Name explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
}

# ---------------------------------------------------------------------------
# 3b. Self-update from GitHub
#     update.json -> { "repo": "yourname/Repogam", "branch": "main", "path": "", "checkOnStart": true }
#     "path" = the folder inside the repo that holds Repogam.ps1 ("" if it's at the top).
#     Repogam compares version.txt on GitHub with $Version, downloads the repo
#     and copies it over this folder, keeping everything in $KeepOnUpdate.
# ---------------------------------------------------------------------------
$UpdateConfigPath = Join-Path $Root 'update.json'
$KeepOnUpdate = @('my', 'profiles', 'update.json', 'settings.json', 'repogam.log', '.git')

function Get-UpdateConfig {
    if (-not (Test-Path -LiteralPath $UpdateConfigPath)) { return $null }
    try { Get-Content -LiteralPath $UpdateConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $null }
}

function Install-Update([string]$repo, [string]$branch, [string]$newVersion) {
    $tmp = Join-Path $env:TEMP ('repogam-update-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        Write-Log "Downloading Repogam $newVersion..."
        $zip = Join-Path $tmp 'update.zip'
        Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/$repo/archive/refs/heads/$branch.zip" -OutFile $zip -TimeoutSec 120
        Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $tmp 'x') -Force
        $found = Get-ChildItem -LiteralPath (Join-Path $tmp 'x') -Recurse -Filter 'Repogam.ps1' | Select-Object -First 1
        if (-not $found) { throw 'Repogam.ps1 is missing from the download, so nothing was changed.' }
        foreach ($item in Get-ChildItem -LiteralPath $found.DirectoryName -Force) {
            if ($KeepOnUpdate -contains $item.Name) { continue }
            Copy-Item -LiteralPath $item.FullName -Destination $Root -Recurse -Force
            Write-Log "  updated $($item.Name)"
        }
        Write-Log "Updated to $newVersion. Restarting Repogam..."
        Start-Process powershell.exe -ArgumentList "-NoProfile -STA -ExecutionPolicy Bypass -File `"$(Join-Path $Root 'Repogam.ps1')`""
        $script:Window.Close()
    } catch {
        Write-Log "Update failed: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-UpdateCheck([bool]$Automatic) {
    $cfg = Get-UpdateConfig
    if (-not $cfg -or -not $cfg.repo) {
        if (-not $Automatic) { Write-Log 'Updates: no GitHub repo set in update.json yet (see README, "Updates").' }
        return
    }
    if ($Automatic -and $cfg.checkOnStart -eq $false) { return }
    $branch = if ($cfg.branch) { $cfg.branch } else { 'main' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    try {
        # GitHub's API (not raw.githubusercontent.com, which can serve a 5-minute-old copy)
        $url = "https://api.github.com/repos/$($cfg.repo)/contents/$(if ($cfg.path) { $cfg.path.Trim('/') + '/' })version.txt?ref=$branch"
        $body = (Invoke-WebRequest -UseBasicParsing -Uri $url -Headers @{ 'Accept' = 'application/vnd.github.raw'; 'User-Agent' = 'Repogam' } -TimeoutSec 10).Content
        if ($body -is [byte[]]) { $body = [Text.Encoding]::UTF8.GetString($body) }
        $remote = ([string]$body).Trim()
        $isNewer = [version]$remote -gt [version]$Version
    } catch {
        Write-Log "Updates: couldn't check right now ($($_.Exception.Message))"
        return
    }
    if (-not $isNewer) { Write-Log "Updates: you're on the latest version ($Version)."; return }
    $msg = "Repogam $remote is out (you have $Version).`n`nUpdate now? Your own stuff in the 'my' folder, your profiles and update settings are kept."
    $ans = [System.Windows.MessageBox]::Show($msg, 'Repogam update', 'YesNo', 'Question')
    if ("$ans" -ne 'Yes') { Write-Log "Updates: skipped $remote for now."; return }
    Install-Update $cfg.repo $branch $remote
}

# ---------------------------------------------------------------------------
# 4. Startup items (things that launch when you log in)
# ---------------------------------------------------------------------------
$ApprovedBase = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
$StartupSources = @(
    @{ Scope = 'You';                        Type = 'reg';    Where = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run';             Approved = "HKCU:\$ApprovedBase\Run" },
    @{ Scope = 'All users';                  Type = 'reg';    Where = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run';             Approved = "HKLM:\$ApprovedBase\Run" },
    @{ Scope = 'All users (32-bit)';         Type = 'reg';    Where = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Approved = "HKLM:\$ApprovedBase\Run32" },
    @{ Scope = 'You (Startup folder)';       Type = 'folder'; Where = [Environment]::GetFolderPath('Startup');                           Approved = "HKCU:\$ApprovedBase\StartupFolder" },
    @{ Scope = 'All users (Startup folder)'; Type = 'folder'; Where = [Environment]::GetFolderPath('CommonStartup');                     Approved = "HKLM:\$ApprovedBase\StartupFolder" }
)

function Get-StartupItems {
    foreach ($s in $StartupSources) {
        $entries = @()
        if ($s.Type -eq 'reg') {
            if (Test-Path -LiteralPath $s.Where) {
                $key = Get-Item -LiteralPath $s.Where
                foreach ($n in $key.GetValueNames()) {
                    if ($n) { $entries += [pscustomobject]@{ Name = $n; Command = [string]$key.GetValue($n) } }
                }
            }
        } elseif ($s.Where -and (Test-Path -LiteralPath $s.Where)) {
            foreach ($f in (Get-ChildItem -LiteralPath $s.Where -File | Where-Object { $_.Name -ne 'desktop.ini' })) {
                $entries += [pscustomobject]@{ Name = $f.Name; Command = $f.FullName }
            }
        }
        foreach ($e in $entries) {
            # Windows marks startup items on/off here: first byte even = on, odd = off.
            $bytes = Get-RegValue $s.Approved $e.Name
            $enabled = ($null -eq $bytes) -or (($bytes[0] % 2) -eq 0)
            [pscustomobject]@{ Name = $e.Name; Command = $e.Command; Scope = $s.Scope; Approved = $s.Approved; Enabled = $enabled }
        }
    }
}

function Set-StartupItem($item, [bool]$enabled) {
    [byte[]]$b = ,0 * 12
    $b[0] = if ($enabled) { 2 } else { 3 }
    Set-RegValue $item.Approved $item.Name $b 'Binary'
    Write-Log ("  startup   {0} ({1}) -> {2}" -f $item.Name, $item.Scope, $(if ($enabled) { 'on' } else { 'off' }))
}

# ---------------------------------------------------------------------------
# 5. Looks (customize)
# ---------------------------------------------------------------------------
function Test-LookState($look) {
    $a = @($look.on)[0]
    $cur = Get-RegValue $a.path $a.name
    if ($null -eq $cur) { return [bool]$look.defaultOn }
    return ("$cur" -eq "$($a.value)")
}

# ---------------------------------------------------------------------------
# 6. The window
# ---------------------------------------------------------------------------
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Repogam" Width="1000" Height="780" MinWidth="720" MinHeight="540"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="13" Background="#F5F5F3">
  <Window.Resources>
    <CombinedGeometry x:Key="FaceShape" GeometryCombineMode="Exclude">
      <CombinedGeometry.Geometry1><EllipseGeometry Center="128,128" RadiusX="118" RadiusY="118"/></CombinedGeometry.Geometry1>
      <CombinedGeometry.Geometry2>
        <GeometryGroup FillRule="Nonzero">
          <EllipseGeometry Center="226,30" RadiusX="44" RadiusY="44"/>
          <EllipseGeometry Center="252,74" RadiusX="30" RadiusY="30"/>
          <EllipseGeometry Center="194,6" RadiusX="30" RadiusY="30"/>
        </GeometryGroup>
      </CombinedGeometry.Geometry2>
    </CombinedGeometry>
    <DrawingImage x:Key="Logo">
      <DrawingImage.Drawing>
        <DrawingGroup>
          <GeometryDrawing Brush="#FFD23F" Geometry="{StaticResource FaceShape}"/>
          <DrawingGroup ClipGeometry="{StaticResource FaceShape}">
            <GeometryDrawing>
              <GeometryDrawing.Pen><Pen Brush="#C81D25" Thickness="16"/></GeometryDrawing.Pen>
              <GeometryDrawing.Geometry>
                <GeometryGroup>
                  <EllipseGeometry Center="226,30" RadiusX="44" RadiusY="44"/>
                  <EllipseGeometry Center="252,74" RadiusX="30" RadiusY="30"/>
                  <EllipseGeometry Center="194,6" RadiusX="30" RadiusY="30"/>
                </GeometryGroup>
              </GeometryDrawing.Geometry>
            </GeometryDrawing>
          </DrawingGroup>
          <GeometryDrawing Brush="#C81D25" Geometry="M203.8,62 L203.8,92 A6,6 0 1 0 210.2,92 L210.2,62 Z"/>
          <GeometryDrawing Brush="#C81D25" Geometry="M226.4,88 L226.4,109 A5,5 0 1 0 231.6,109 L231.6,88 Z"/>
          <GeometryDrawing Geometry="{StaticResource FaceShape}">
            <GeometryDrawing.Pen><Pen Brush="#1F1F1F" Thickness="10" LineJoin="Round"/></GeometryDrawing.Pen>
          </GeometryDrawing>
          <GeometryDrawing Brush="#1F1F1F">
            <GeometryDrawing.Geometry><EllipseGeometry Center="92,100" RadiusX="13" RadiusY="20"/></GeometryDrawing.Geometry>
          </GeometryDrawing>
          <GeometryDrawing Brush="#1F1F1F">
            <GeometryDrawing.Geometry><EllipseGeometry Center="164,100" RadiusX="13" RadiusY="20"/></GeometryDrawing.Geometry>
          </GeometryDrawing>
          <GeometryDrawing Geometry="M72,150 Q128,210 184,150">
            <GeometryDrawing.Pen><Pen Brush="#1F1F1F" Thickness="12" StartLineCap="Round" EndLineCap="Round"/></GeometryDrawing.Pen>
          </GeometryDrawing>
        </DrawingGroup>
      </DrawingImage.Drawing>
    </DrawingImage>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="14,6"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="MinHeight" Value="34"/>
    </Style>
  </Window.Resources>
  <Grid Margin="16">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="150"/>
    </Grid.RowDefinitions>

    <DockPanel Grid.Row="0" Margin="0,0,0,12">
      <StackPanel Orientation="Horizontal" DockPanel.Dock="Right" VerticalAlignment="Center">
        <Button x:Name="BtnUpdate" Content="Check for updates"/>
        <Button x:Name="BtnRestorePoint" Content="Create restore point"/>
        <Button x:Name="BtnSaveProfile" Content="Save profile"/>
        <Button x:Name="BtnLoadProfile" Content="Load profile" Margin="0"/>
      </StackPanel>
      <Image Source="{StaticResource Logo}" Width="44" Height="44" Margin="0,0,12,0" VerticalAlignment="Center"/>
      <StackPanel>
        <TextBlock x:Name="TitleText" Text="Repogam" FontSize="26" FontWeight="SemiBold"/>
        <TextBlock Text="Nothing changes until you press an Apply button. Everything it does shows up in the log below." Foreground="#555555"/>
      </StackPanel>
    </DockPanel>

    <TabControl Grid.Row="1" Padding="12">
      <TabItem Header="  Tweaks  ">
        <DockPanel>
          <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" Margin="0,12,0,0">
            <Button x:Name="BtnTweakSafe" Content="Select all safe"/>
            <Button x:Name="BtnTweakClear" Content="Clear"/>
            <Button x:Name="BtnTweakApply" Content="Apply selected" FontWeight="SemiBold"/>
            <Button x:Name="BtnTweakUndo" Content="Undo selected"/>
          </StackPanel>
          <ScrollViewer VerticalScrollBarVisibility="Auto"><StackPanel x:Name="TweakPanel" Margin="0,0,12,0"/></ScrollViewer>
        </DockPanel>
      </TabItem>

      <TabItem Header="  Startup  ">
        <DockPanel>
          <TextBlock DockPanel.Dock="Top" TextWrapping="Wrap" Foreground="#555555" Margin="0,0,0,8"
                     Text="Programs that launch when you log in. Untick to stop one from starting (it isn't uninstalled). For services and hidden startup stuff, use Autoruns."/>
          <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" Margin="0,12,0,0">
            <Button x:Name="BtnStartupSave" Content="Save startup changes" FontWeight="SemiBold"/>
            <Button x:Name="BtnStartupRefresh" Content="Refresh"/>
            <Button x:Name="BtnAutoruns" Content="Open Autoruns"/>
            <Button x:Name="BtnTaskMgr" Content="Open Task Manager"/>
          </StackPanel>
          <ScrollViewer VerticalScrollBarVisibility="Auto"><StackPanel x:Name="StartupPanel" Margin="0,0,12,0"/></ScrollViewer>
        </DockPanel>
      </TabItem>

      <TabItem Header="  Install  ">
        <DockPanel>
          <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" Margin="0,12,0,0">
            <Button x:Name="BtnInstall" Content="Install selected" FontWeight="SemiBold"/>
            <Button x:Name="BtnUpgradeAll" Content="Update all installed apps"/>
            <Button x:Name="BtnAppsClear" Content="Clear"/>
          </StackPanel>
          <ScrollViewer VerticalScrollBarVisibility="Auto"><StackPanel x:Name="AppPanel" Margin="0,0,12,0"/></ScrollViewer>
        </DockPanel>
      </TabItem>

      <TabItem Header="  Customize  ">
        <DockPanel>
          <StackPanel DockPanel.Dock="Bottom" Orientation="Horizontal" Margin="0,12,0,0">
            <Button x:Name="BtnLookApply" Content="Apply looks" FontWeight="SemiBold"/>
            <Button x:Name="BtnLookRefresh" Content="Re-read current settings"/>
            <Button x:Name="BtnExplorer" Content="Restart Explorer"/>
          </StackPanel>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="0,0,12,0">
              <TextBlock Text="Ticked = on. These show what your PC is set to right now." Foreground="#555555"/>
              <StackPanel x:Name="LookPanel"/>
              <TextBlock Text="Your tools' settings" FontSize="16" FontWeight="SemiBold" Margin="0,18,0,4"/>
              <TextBlock Text="Open the config files for your customization tools. Edit them yourself, or ask Claude to." Foreground="#555555" TextWrapping="Wrap"/>
              <WrapPanel x:Name="ConfigPanel" Margin="0,8,0,0"/>
            </StackPanel>
          </ScrollViewer>
        </DockPanel>
      </TabItem>
      <TabItem Header="  Settings  ">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel Margin="0,0,12,0">
            <TextBlock Text="Changes apply right away and are remembered." Foreground="#555555" Margin="0,0,0,4"/>
            <CheckBox x:Name="SetWarn" Margin="0,8,0,0" Content="Warn me when I tick two things that clash or do the same job"/>
            <CheckBox x:Name="SetGroup" Margin="0,8,0,0" Content="Split the Install tab into sub-categories (untick for one A-Z list)"/>
            <CheckBox x:Name="SetAdvanced" Margin="0,8,0,0" Content="Show ADVANCED tweaks"/>
            <CheckBox x:Name="SetBreaks" Margin="0,8,0,0" Content="Show the 'What stops working' arrows"/>
            <CheckBox x:Name="SetUpdates" Margin="0,8,0,0" Content="Check for updates when Repogam starts"/>
          </StackPanel>
        </ScrollViewer>
      </TabItem>
    </TabControl>

    <TextBlock Grid.Row="2" Text="Log" FontWeight="SemiBold" Margin="0,12,0,4"/>
    <TextBox Grid.Row="3" x:Name="LogBox" IsReadOnly="True" FontFamily="Consolas" FontSize="12"
             VerticalScrollBarVisibility="Auto" TextWrapping="Wrap"
             Background="#1E1E1E" Foreground="#DDDDDD" BorderThickness="0" Padding="8"/>
  </Grid>
</Window>
'@

$script:Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
function Find([string]$n) { $script:Window.FindName($n) }

$script:LogBox = Find 'LogBox'
$TweakPanel    = Find 'TweakPanel'
$StartupPanel  = Find 'StartupPanel'
$AppPanel      = Find 'AppPanel'
$LookPanel     = Find 'LookPanel'
$ConfigPanel   = Find 'ConfigPanel'

$GrayBrush   = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0x5A, 0x5A, 0x5A))
$OrangeBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0xB3, 0x4D, 0x00))

function Add-Header($panel, [string]$text) {
    $h = New-Object System.Windows.Controls.TextBlock
    $h.Text = $text
    $h.FontSize = 16
    $h.FontWeight = [System.Windows.FontWeights]::SemiBold
    $h.Margin = New-Object System.Windows.Thickness(0, 14, 0, 2)
    [void]$panel.Children.Add($h)
}

function New-OptionRow($panel, [string]$title, [string]$desc, $tag, [string]$badge, [string]$breaks = '') {
    $cb = New-Object System.Windows.Controls.CheckBox
    $cb.Tag = $tag
    $cb.Margin = New-Object System.Windows.Thickness(0, 8, 0, 0)
    $cb.VerticalContentAlignment = 'Top'

    $sp = New-Object System.Windows.Controls.StackPanel
    $t = New-Object System.Windows.Controls.TextBlock
    $run = New-Object System.Windows.Documents.Run -ArgumentList $title
    $run.FontWeight = [System.Windows.FontWeights]::SemiBold
    [void]$t.Inlines.Add($run)
    if ($badge) {
        $b = New-Object System.Windows.Documents.Run -ArgumentList ("   " + $badge)
        $b.Foreground = $OrangeBrush
        $b.FontSize = 11
        $b.FontWeight = [System.Windows.FontWeights]::SemiBold
        [void]$t.Inlines.Add($b)
    }
    [void]$sp.Children.Add($t)
    if ($desc) {
        $d = New-Object System.Windows.Controls.TextBlock
        $d.Text = $desc
        $d.TextWrapping = 'Wrap'
        $d.Foreground = $GrayBrush
        [void]$sp.Children.Add($d)
    }
    $cb.Content = $sp
    [void]$panel.Children.Add($cb)

    # "What stops working": a small arrow. Hover it to see the label, click it to read the details.
    if ($breaks -and $script:Settings.showBreaks) {
        $arrow = [string][char]0x25B8
        $hdr = New-Object System.Windows.Controls.TextBlock
        $hdr.Text = $arrow
        $hdr.FontSize = 12
        $hdr.Foreground = $GrayBrush
        $hdr.Cursor = [System.Windows.Input.Cursors]::Hand
        $hdr.Margin = New-Object System.Windows.Thickness(22, 0, 0, 0)
        $hdr.HorizontalAlignment = 'Left'
        $body = New-Object System.Windows.Controls.TextBlock
        $body.Text = $breaks
        $body.TextWrapping = 'Wrap'
        $body.Foreground = $OrangeBrush
        $body.Cursor = [System.Windows.Input.Cursors]::Hand
        $body.Margin = New-Object System.Windows.Thickness(22, 0, 0, 4)
        $body.Visibility = 'Collapsed'
        $hdr.Tag = $body
        $body.Tag = $hdr
        $hdr.Add_MouseEnter({ param($s, $e) $s.Text = ([string][char]0x25B8) + ' What stops working'; $s.Foreground = $OrangeBrush })
        $hdr.Add_MouseLeave({ param($s, $e) $s.Text = [string][char]0x25B8; $s.Foreground = $GrayBrush })
        $hdr.Add_MouseLeftButtonUp({ param($s, $e) $s.Visibility = 'Collapsed'; $s.Tag.Visibility = 'Visible' })
        $body.Add_MouseLeftButtonUp({ param($s, $e) $s.Visibility = 'Collapsed'; $h = $s.Tag; $h.Text = [string][char]0x25B8; $h.Foreground = $GrayBrush; $h.Visibility = 'Visible' })
        [void]$panel.Children.Add($hdr)
        [void]$panel.Children.Add($body)
    }
    return $cb
}

# --- Tweaks tab ---
$script:TweakBoxes = New-Object System.Collections.ArrayList
function Build-TweakList {
    $keep = @($script:TweakBoxes | Where-Object { $_.IsChecked } | ForEach-Object { $_.Tag.id })
    $TweakPanel.Children.Clear(); $script:TweakBoxes.Clear()
    $list = @($TweakData.tweaks | Where-Object { $script:Settings.showAdvanced -or $_.level -ne 'advanced' })
    foreach ($group in ($list | Group-Object -Property category)) {
        Add-Header $TweakPanel $group.Name
        foreach ($t in $group.Group) {
            $badge = if ($t.level -eq 'advanced') { 'ADVANCED' } else { '' }
            $cb = New-OptionRow $TweakPanel $t.name $t.description $t $badge ([string]$t.breaks)
            $cb.IsChecked = ($keep -contains $t.id)
            [void]$script:TweakBoxes.Add($cb)
        }
    }
}
Build-TweakList

# --- Startup tab ---
$script:StartupBoxes = New-Object System.Collections.ArrayList
function Build-StartupList {
    $StartupPanel.Children.Clear()
    $script:StartupBoxes.Clear()
    $items = @(Get-StartupItems)
    if ($items.Count -eq 0) { Add-Header $StartupPanel 'Nothing starts with Windows from these places.'; return }
    foreach ($item in $items) {
        $cb = New-OptionRow $StartupPanel $item.Name ("{0}  -  {1}" -f $item.Scope, $item.Command) $item '' 'It won''t run until you open it, so its tray icon, notifications and auto-sync are off until then.'
        $cb.IsChecked = $item.Enabled
        [void]$script:StartupBoxes.Add($cb)
    }
}
Build-StartupList

# --- Install tab ---
$script:AppBoxes = New-Object System.Collections.ArrayList
# Warn when two ticked apps share a job (apps.json "groups" + "conflictGroups")
function Test-AppClash($src) {
    if ($script:Rebuilding -or -not $script:Settings.warnConflicts) { return }
    $mine = @($src.Tag.groups)
    if ($mine.Count -eq 0) { return }
    foreach ($other in $script:AppBoxes) {
        if ($other -eq $src -or -not $other.IsChecked) { continue }
        $shared = @(@($other.Tag.groups) | Where-Object { $mine -contains $_ })
        if ($shared.Count -eq 0) { continue }
        $why = $AppData.conflictGroups.($shared[0])
        $msg = "$($src.Tag.name) and $($other.Tag.name) both $why, so running them together will clash.`n`nKeep both ticked?"
        $ans = [System.Windows.MessageBox]::Show($msg, 'Repogam - these clash', 'YesNo', 'Warning')
        if ("$ans" -ne 'Yes') { $src.IsChecked = $false } else { Write-Log "Kept both $($src.Tag.name) and $($other.Tag.name) ticked." }
        return
    }
}
function Build-AppList {
    $keep = @($script:AppBoxes | Where-Object { $_.IsChecked } | ForEach-Object { "$($_.Tag.id)$($_.Tag.url)" })
    $script:Rebuilding = $true
    $AppPanel.Children.Clear(); $script:AppBoxes.Clear()
    $cats = if ($script:Settings.groupApps) { $AppData.categories } else {
        @([pscustomobject]@{ name = 'All apps (A-Z)'; apps = @($AppData.categories | ForEach-Object { $_.apps } | Sort-Object name) })
    }
    foreach ($cat in $cats) {
        Add-Header $AppPanel $cat.name
        foreach ($app in $cat.apps) {
            $cb = New-OptionRow $AppPanel $app.name $app.description $app $(if ($app.url) { 'WEBSITE' } else { '' }) ([string]$app.breaks)
            $cb.IsChecked = ($keep -contains "$($app.id)$($app.url)")
            $cb.Add_Checked({ param($s, $e) Test-AppClash $s })
            [void]$script:AppBoxes.Add($cb)
        }
    }
    $script:Rebuilding = $false
}
Build-AppList

# --- Customize tab ---
$script:LookBoxes = New-Object System.Collections.ArrayList
function Sync-LookBoxes { foreach ($cb in $script:LookBoxes) { $cb.IsChecked = (Test-LookState $cb.Tag) } }
function Build-LookList {
    $LookPanel.Children.Clear(); $script:LookBoxes.Clear()
    foreach ($group in ($LookData.looks | Group-Object -Property category)) {
        if ($group.Name) { Add-Header $LookPanel $group.Name }
        foreach ($look in $group.Group) {
            $cb = New-OptionRow $LookPanel $look.name $look.description $look '' ([string]$look.breaks)
            [void]$script:LookBoxes.Add($cb)
        }
    }
    Sync-LookBoxes
}
Build-LookList

foreach ($link in $LookData.configLinks) {
    $btn = New-Object System.Windows.Controls.Button
    $btn.Content = $link.name
    $btn.Margin = New-Object System.Windows.Thickness(0, 0, 8, 8)
    $btn.Tag = $link
    $btn.Add_Click({
        param($src, $e)
        $l = $src.Tag
        $p = $l.path.Replace('{root}', $Root)
        $p = [Environment]::ExpandEnvironmentVariables($p)
        if (-not (Test-Path -LiteralPath $p)) { Write-Log "$($l.name): not found at $p (install that tool first?)"; return }
        $ext = [IO.Path]::GetExtension($p).ToLower()
        if ((Test-Path -LiteralPath $p -PathType Leaf) -and ($ext -in '.yaml', '.yml', '.json', '.nss', '.ini', '.css', '.toml', '.txt')) {
            Start-Process notepad.exe -ArgumentList "`"$p`""
        } else {
            Start-Process -FilePath $p
        }
        Write-Log "Opened $p"
    })
    [void]$ConfigPanel.Children.Add($btn)
}

# ---------------------------------------------------------------------------
# 7. Buttons
# ---------------------------------------------------------------------------
(Find 'BtnTweakSafe').Add_Click({ foreach ($cb in $script:TweakBoxes) { $cb.IsChecked = ($cb.Tag.level -eq 'safe') } })
(Find 'BtnTweakClear').Add_Click({ foreach ($cb in $script:TweakBoxes) { $cb.IsChecked = $false } })

(Find 'BtnTweakApply').Add_Click({
    $sel = @($script:TweakBoxes | Where-Object { $_.IsChecked })
    if ($sel.Count -eq 0) { Write-Log 'No tweaks selected.'; return }
    foreach ($cb in $sel) {
        Write-Log "Applying: $($cb.Tag.name)"
        Invoke-Actions $cb.Tag.actions $false
    }
    Write-Log 'Done. Some changes need a sign-out or restart to fully kick in.'
})

(Find 'BtnTweakUndo').Add_Click({
    $sel = @($script:TweakBoxes | Where-Object { $_.IsChecked })
    if ($sel.Count -eq 0) { Write-Log 'No tweaks selected.'; return }
    foreach ($cb in $sel) {
        Write-Log "Undoing: $($cb.Tag.name)"
        Invoke-Actions $cb.Tag.actions $true
    }
    Write-Log 'Undo done. Restart to be sure everything is back.'
})

(Find 'BtnStartupRefresh').Add_Click({ Build-StartupList; Write-Log 'Startup list refreshed.' })
(Find 'BtnStartupSave').Add_Click({
    $changed = 0
    foreach ($cb in $script:StartupBoxes) {
        $want = [bool]$cb.IsChecked
        if ($want -ne $cb.Tag.Enabled) {
            try { Set-StartupItem $cb.Tag $want; $changed++ } catch { Write-Log "  ERROR: $($_.Exception.Message)" }
        }
    }
    if ($changed -eq 0) { Write-Log 'Startup: nothing to change.' } else { Write-Log "Startup: changed $changed item(s). Takes effect next login."; Build-StartupList }
})
(Find 'BtnTaskMgr').Add_Click({ Start-Process taskmgr.exe })
(Find 'BtnAutoruns').Add_Click({
    foreach ($exe in 'autoruns64.exe', 'autoruns.exe', 'Autoruns64', 'Autoruns') {
        if (Get-Command $exe -ErrorAction SilentlyContinue) { Start-Process $exe; return }
    }
    Write-Log 'Autoruns not found. Tick it in the Install tab (Tools) and install it first.'
})

function Start-WingetWindow([string[]]$lines, [string]$title) {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Log 'winget not found. Update "App Installer" from the Microsoft Store, then try again.'
        return
    }
    $body = @("`$Host.UI.RawUI.WindowTitle = '$title'") + $lines + @(
        "Write-Host ''",
        "Write-Host 'All done. You can close this window.' -ForegroundColor Green",
        "Read-Host 'Press Enter to close'"
    )
    $tmp = Join-Path $env:TEMP 'repogam-winget.ps1'
    Set-Content -LiteralPath $tmp -Value ($body -join "`r`n") -Encoding UTF8
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$tmp`""
}

(Find 'BtnInstall').Add_Click({
    $sel = @($script:AppBoxes | Where-Object { $_.IsChecked })
    if ($sel.Count -eq 0) { Write-Log 'No apps selected.'; return }
    # Apps that aren't in winget have a "url": open their official page instead.
    foreach ($cb in @($sel | Where-Object { $_.Tag.url })) {
        Start-Process $cb.Tag.url
        Write-Log "Opened $($cb.Tag.name)'s website ($($cb.Tag.url)). It isn't in winget, so install it from there."
    }
    $wg = @($sel | Where-Object { $_.Tag.id })
    if ($wg.Count -eq 0) { return }
    $lines = foreach ($cb in $wg) {
        $id = $cb.Tag.id
        "Write-Host '==> Installing $($cb.Tag.name) ($id)' -ForegroundColor Cyan"
        "winget install --id '$id' -e --accept-package-agreements --accept-source-agreements"
    }
    Start-WingetWindow $lines 'Repogam - installing apps'
    Write-Log "Installing $($wg.Count) app(s) in a separate window so you can watch."
})
(Find 'BtnUpgradeAll').Add_Click({
    Start-WingetWindow @("winget upgrade --all --accept-package-agreements --accept-source-agreements") 'Repogam - updating apps'
    Write-Log 'Updating all apps in a separate window.'
})
(Find 'BtnAppsClear').Add_Click({ foreach ($cb in $script:AppBoxes) { $cb.IsChecked = $false } })

(Find 'BtnLookApply').Add_Click({
    $changed = $false
    foreach ($cb in $script:LookBoxes) {
        $look = $cb.Tag
        $want = [bool]$cb.IsChecked
        if ($want -ne (Test-LookState $look)) {
            Write-Log ("{0}: {1}" -f $look.name, $(if ($want) { 'on' } else { 'off' }))
            if ($want) { Invoke-Actions $look.on } else { Invoke-Actions $look.off }
            $changed = $true
        }
    }
    if ($changed) { Restart-Explorer; Write-Log 'Looks applied.' } else { Write-Log 'Looks: nothing to change.' }
})
(Find 'BtnLookRefresh').Add_Click({ Sync-LookBoxes; Write-Log 'Re-read current look settings.' })
(Find 'BtnExplorer').Add_Click({ Restart-Explorer })

(Find 'BtnRestorePoint').Add_Click({
    Write-Log 'Creating a restore point (can take a minute)...'
    try {
        Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
        # Windows normally allows only one restore point per 24h; lift that limit.
        Set-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' 'SystemRestorePointCreationFrequency' 0 'DWord'
        Checkpoint-Computer -Description ("Repogam " + (Get-Date -Format 'yyyy-MM-dd HH:mm')) -RestorePointType MODIFY_SETTINGS -ErrorAction Stop
        Write-Log 'Restore point created. (Undo everything: search "Create a restore point" > System Restore.)'
    } catch {
        Write-Log "Couldn't create a restore point: $($_.Exception.Message)"
    }
})

(Find 'BtnSaveProfile').Add_Click({
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.InitialDirectory = $ProfilesDir
    $dlg.Filter = 'Repogam profile (*.json)|*.json'
    $dlg.FileName = 'my-setup.json'
    if (-not $dlg.ShowDialog()) { return }
    $looks = [ordered]@{}
    foreach ($cb in $script:LookBoxes) { $looks[$cb.Tag.id] = [bool]$cb.IsChecked }
    $prof = [ordered]@{
        tweaks = @($script:TweakBoxes | Where-Object { $_.IsChecked } | ForEach-Object { $_.Tag.id })
        apps   = @($script:AppBoxes   | Where-Object { $_.IsChecked } | ForEach-Object { "$($_.Tag.id)$($_.Tag.url)" })
        looks  = $looks
    }
    $prof | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $dlg.FileName -Encoding UTF8
    Write-Log "Profile saved to $($dlg.FileName)"
})

(Find 'BtnLoadProfile').Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.InitialDirectory = $ProfilesDir
    $dlg.Filter = 'Repogam profile (*.json)|*.json'
    if (-not $dlg.ShowDialog()) { return }
    try { $p = Get-Content -LiteralPath $dlg.FileName -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { Write-Log "Couldn't read that profile: $($_.Exception.Message)"; return }
    $script:Rebuilding = $true
    foreach ($cb in $script:TweakBoxes) { $cb.IsChecked = (@($p.tweaks) -contains $cb.Tag.id) }
    foreach ($cb in $script:AppBoxes)   { $cb.IsChecked = (@($p.apps)   -contains "$($cb.Tag.id)$($cb.Tag.url)") }
    foreach ($cb in $script:LookBoxes) {
        $v = $p.looks.($cb.Tag.id)
        if ($null -ne $v) { $cb.IsChecked = [bool]$v }
    }
    $script:Rebuilding = $false
    Write-Log "Profile loaded from $($dlg.FileName). Nothing changed yet: press Apply on each tab to use it."
})

# ---------------------------------------------------------------------------
# 8. Go
# ---------------------------------------------------------------------------
# --- Settings tab ---
$setMap = [ordered]@{ SetWarn = 'warnConflicts'; SetGroup = 'groupApps'; SetAdvanced = 'showAdvanced'; SetBreaks = 'showBreaks' }
foreach ($n in $setMap.Keys) {
    $box = Find $n
    $box.Tag = $setMap[$n]
    $box.IsChecked = [bool]$script:Settings.($setMap[$n])
    $box.Add_Click({
        param($s, $e)
        $script:Settings.($s.Tag) = [bool]$s.IsChecked
        Save-Settings
        Build-TweakList; Build-AppList; Build-LookList
        Write-Log ("Setting: {0} -> {1}" -f $s.Content, $(if ($s.IsChecked) { 'on' } else { 'off' }))
    })
}
$updBox = Find 'SetUpdates'
$cfg0 = Get-UpdateConfig
$updBox.IsChecked = -not ($cfg0 -and $cfg0.checkOnStart -eq $false)
$updBox.Add_Click({
    param($s, $e)
    $c = Get-UpdateConfig
    if (-not $c) { Write-Log 'No update.json found, so there is nothing to change.'; return }
    $c | Add-Member -NotePropertyName checkOnStart -NotePropertyValue ([bool]$s.IsChecked) -Force
    $c | ConvertTo-Json | Set-Content -LiteralPath $UpdateConfigPath -Encoding UTF8
    Write-Log ("Setting: check for updates on start -> {0}" -f $(if ($s.IsChecked) { 'on' } else { 'off' }))
})

$script:Window.Title = "Repogam $Version"
$script:Window.Icon = $script:Window.Resources['Logo']
(Find 'TitleText').Text = "Repogam $Version"
(Find 'BtnUpdate').Add_Click({ Invoke-UpdateCheck $false })
$script:Window.Add_ContentRendered({ Invoke-UpdateCheck $true })

Write-Log "Repogam $Version started. Nothing changes until you press an Apply / Save / Install button."
foreach ($n in $script:StartupNotes) { Write-Log $n }
Write-Log 'Tip: press "Create restore point" before your first Apply.'
[void]$script:Window.ShowDialog()
