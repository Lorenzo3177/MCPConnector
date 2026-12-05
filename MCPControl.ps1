#requires -Version 5.1
<#
  MCP Control — графическое управление Desktop Commander MCP + supergateway + ngrok.
  Даёт любому ИИ-клиенту с поддержкой удалённых MCP-серверов доступ к файлам и PowerShell на этом ПК.
  Запуск: Start-MCPControl.cmd или ярлык «MCP Control».
  -AutoStart  сразу запустить сервер, окно свёрнуто (автозапуск с Windows)
  -SelfTest   диагностика без показа окна и без изменений
#>
param(
    [switch]$AutoStart,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$AppName      = 'MCP Control'
$AppDir       = Join-Path $env:APPDATA 'MCPControl'
$LogDir       = Join-Path $AppDir 'logs'
$SettingsPath = Join-Path $AppDir 'settings.json'
$KeyPath      = Join-Path $AppDir 'key.dat'
$StatePath    = Join-Path $AppDir 'state.json'
$DcConfigPath = Join-Path $env:USERPROFILE '.claude-server-commander\config.json'
$ScriptPath   = $PSCommandPath
$PsExe        = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$StartupLink  = Join-Path ([Environment]::GetFolderPath('Startup')) 'MCP Control.lnk'
$DesktopLink  = Join-Path ([Environment]::GetFolderPath('Desktop')) 'MCP Control.lnk'
$SgLog        = Join-Path $LogDir 'supergateway.log'
$NgLog        = Join-Path $LogDir 'ngrok.log'

$C_OK = '#3FB950'; $C_WARN = '#D29922'; $C_ERR = '#F85149'; $C_MUTED = '#9AA0A6'

New-Item -ItemType Directory -Force -Path $AppDir, $LogDir | Out-Null

# =============================================================== settings / files
function Write-Utf8NoBom([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false))
}

function Read-Settings {
    $s = [pscustomobject]@{
        Domain    = ''
        Port      = 8000
        NgrokPath = ''
        DcPackage = '@wonderwhy-er/desktop-commander@latest'
    }
    if (Test-Path $SettingsPath) {
        try {
            $j = Get-Content $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if ($s.PSObject.Properties[$p.Name]) { $s.($p.Name) = $p.Value }
            }
        } catch {}
    }
    $s.Port = [int]$s.Port
    return $s
}

function Save-Settings($s) { Write-Utf8NoBom $SettingsPath ($s | ConvertTo-Json -Depth 5) }

# =============================================================== access key (DPAPI: only this Windows user can decrypt)
function Get-ApiKey {
    if (-not (Test-Path $KeyPath)) { return $null }
    try {
        $enc = (Get-Content $KeyPath -Raw).Trim()
        $sec = ConvertTo-SecureString $enc
        $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
    } catch { return $null }
}

function Set-ApiKey([string]$Key) {
    $sec = ConvertTo-SecureString $Key -AsPlainText -Force
    Set-Content -Path $KeyPath -Value ($sec | ConvertFrom-SecureString) -Encoding ASCII
}

function New-ApiKey { [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N') }

# =============================================================== Desktop Commander config
function Read-DcConfig {
    if (-not (Test-Path $DcConfigPath)) { return $null }
    return (Get-Content $DcConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-AllowedDirs {
    $c = Read-DcConfig
    if ($null -eq $c -or $null -eq $c.allowedDirectories) { return @() }
    return @($c.allowedDirectories)
}

function Get-Telemetry {
    $c = Read-DcConfig
    if ($null -eq $c -or $null -eq $c.telemetryEnabled) { return $true }
    return [bool]$c.telemetryEnabled
}

# $null = leave unchanged. Write only while the server is stopped:
# Desktop Commander rewrites this file itself and would overwrite our change.
function Set-DcConfigValues($Dirs, $Telemetry) {
    $c = Read-DcConfig
    if ($null -eq $c) { $c = [pscustomobject]@{} }
    if ($null -ne $Dirs) {
        $c | Add-Member -NotePropertyName allowedDirectories -NotePropertyValue ([string[]]@($Dirs)) -Force
    }
    if ($null -ne $Telemetry) {
        $c | Add-Member -NotePropertyName telemetryEnabled -NotePropertyValue ([bool]$Telemetry) -Force
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $DcConfigPath) | Out-Null
    if (Test-Path $DcConfigPath) { Copy-Item $DcConfigPath "$DcConfigPath.bak" -Force }
    Write-Utf8NoBom $DcConfigPath ($c | ConvertTo-Json -Depth 20)
}

# =============================================================== tools on this PC
function Find-Ngrok($s) {
    if ($s.NgrokPath -and (Test-Path $s.NgrokPath)) { return $s.NgrokPath }
    $cmd = Get-Command ngrok -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\ngrok.exe'
    if (Test-Path $alias) { return $alias }
    return $null
}

function Find-Npx {
    $cmd = Get-Command npx.cmd -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @("$env:ProgramFiles\nodejs\npx.cmd", "${env:ProgramFiles(x86)}\nodejs\npx.cmd")) {
        if (Test-Path $p) { return $p }
    }
    return $null
}

function Test-NgrokToken {
    $cands = @(
        (Join-Path $env:LOCALAPPDATA 'ngrok\ngrok.yml'),
        (Join-Path $env:USERPROFILE '.config\ngrok\ngrok.yml'),
        (Join-Path $env:USERPROFILE '.ngrok2\ngrok.yml')
    )
    $pk = Join-Path $env:LOCALAPPDATA 'Packages'
    $cands += @(Get-ChildItem $pk -Directory -Filter 'ngrok*' -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'LocalCache\Local\ngrok\ngrok.yml' })
    foreach ($p in $cands) {
        if ((Test-Path $p) -and (Select-String -Path $p -Pattern '^\s*authtoken:\s*\S+' -Quiet)) { return $true }
    }
    return $false
}

function Set-NgrokToken([string]$Token) {
    $ngrok = Find-Ngrok $script:settings
    if (-not $ngrok) { throw 'ngrok не найден. Сначала установи его.' }
    $ErrorActionPreference = 'Continue'
    $out = & $ngrok config add-authtoken $Token 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "ngrok не принял токен: $out" }
}

# =============================================================== processes
function Start-Hidden([string]$CommandLine, [string]$LogFile, [hashtable]$EnvVars) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = '/d /s /c "' + $CommandLine + ' > "' + $LogFile + '" 2>&1"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $AppDir
    if ($EnvVars) { foreach ($k in $EnvVars.Keys) { $psi.EnvironmentVariables[$k] = $EnvVars[$k] } }
    return [Diagnostics.Process]::Start($psi)
}

function Stop-Tree([int]$ProcId) {
    if ($ProcId -le 0) { return }
    $ErrorActionPreference = 'SilentlyContinue'
    & taskkill.exe /PID $ProcId /T /F 2>&1 | Out-Null
}

function Read-State {
    $st = [pscustomobject]@{ SgPid = 0; SgStart = 0; NgPid = 0; NgStart = 0 }
    if (Test-Path $StatePath) {
        try {
            $j = Get-Content $StatePath -Raw | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) { if ($st.PSObject.Properties[$p.Name]) { $st.($p.Name) = $p.Value } }
        } catch {}
    }
    return $st
}

function Save-State($Sg, $Ng) {
    $o = [ordered]@{ SgPid = 0; SgStart = 0; NgPid = 0; NgStart = 0 }
    if ($Sg) { $o.SgPid = $Sg.Id; $o.SgStart = $Sg.StartTime.ToFileTimeUtc() }
    if ($Ng) { $o.NgPid = $Ng.Id; $o.NgStart = $Ng.StartTime.ToFileTimeUtc() }
    Write-Utf8NoBom $StatePath ($o | ConvertTo-Json)
}

# PID + start time, so a reused PID after a reboot is never mistaken for ours.
function Test-ProcAlive($ProcId, $StartTicks) {
    if (-not $ProcId) { return $false }
    $p = Get-Process -Id ([int]$ProcId) -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    try { return ($p.StartTime.ToFileTimeUtc() -eq [long]$StartTicks) } catch { return $false }
}

function Test-ServerRunning {
    $st = Read-State
    return ((Test-ProcAlive $st.SgPid $st.SgStart) -or (Test-ProcAlive $st.NgPid $st.NgStart))
}

function Test-PortListening([int]$Port) {
    try { return [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop) } catch { return $false }
}

function Get-NgrokPublicUrls {
    try {
        $r = Invoke-RestMethod -Uri 'http://127.0.0.1:4040/api/tunnels' -TimeoutSec 2
        return @($r.tunnels | ForEach-Object { $_.public_url })
    } catch { return @() }
}

# Processes that block a start: anything on our port, any running ngrok (e.g. windows opened by hand).
function Get-Conflicts($s) {
    $list = @()
    try {
        foreach ($c in @(Get-NetTCPConnection -LocalPort $s.Port -State Listen -ErrorAction Stop)) {
            $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
            $name = '?'; if ($p) { $name = $p.ProcessName }
            $list += [pscustomobject]@{ ProcId = [int]$c.OwningProcess; Name = $name; What = "port $($s.Port)" }
        }
    } catch {}
    foreach ($p in @(Get-Process ngrok -ErrorAction SilentlyContinue)) {
        $list += [pscustomobject]@{ ProcId = $p.Id; Name = $p.ProcessName; What = 'ngrok' }
    }
    return $list
}

function Start-Server($s) {
    if (Test-ServerRunning) { return }
    $key = Get-ApiKey
    if (-not $key) { throw 'Не задан ключ доступа. Открой вкладку «Ключ доступа».' }
    if (-not $s.Domain) { throw 'Не задан домен ngrok. Укажи его на вкладке «Настройки» (бесплатный статический домен выдаётся в личном кабинете ngrok: Domains).' }
    if (@(Get-AllowedDirs).Count -eq 0) { throw 'Нет разрешённых папок: пустой список открыл бы агенту весь диск. Добавь папку на вкладке «Папки».' }
    $npx = Find-Npx
    if (-not $npx) { throw 'Не найден Node.js. Нажми «Установить» в блоке «Проверка системы» на главной.' }
    $ngrok = Find-Ngrok $s
    if (-not $ngrok) { throw 'Не найден ngrok. Нажми «Скачать» в блоке «Проверка системы» на главной.' }

    $nodeDir = Split-Path $npx
    $envVars = @{ SUPERGATEWAY_API_KEY = $key; Path = "$nodeDir;$env:Path" }
    $sgCmd = "`"$npx`" -y supergateway --stdio `"npx -y $($s.DcPackage)`" --outputTransport streamableHttp --stateful --sessionTimeout 1800000 --port $($s.Port) --host 127.0.0.1"
    $sg = Start-Hidden $sgCmd $SgLog $envVars
    $ngCmd = "`"$ngrok`" http $($s.Port) --url=$($s.Domain) --log=stdout --log-format=logfmt"
    $ng = Start-Hidden $ngCmd $NgLog $null
    Save-State $sg $ng
}

function Stop-Server {
    $st = Read-State
    if (Test-ProcAlive $st.NgPid $st.NgStart) { Stop-Tree $st.NgPid }
    if (Test-ProcAlive $st.SgPid $st.SgStart) { Stop-Tree $st.SgPid }
    Save-State $null $null
    Start-Sleep -Milliseconds 700
}

function Invoke-WithServerPaused([scriptblock]$Action) {
    $was = Test-ServerRunning
    if ($was) { Stop-Server }
    & $Action
    if ($was) { Start-Server $script:settings }
}

function Get-LogTail([string]$Path, [int]$Lines = 200) {
    if (-not (Test-Path $Path)) { return '' }
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $all = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
        $arr = @($all -split "`r?`n" | Where-Object { $_ -ne '' })
        return (($arr | Select-Object -Last $Lines) -join "`r`n")
    } catch { return '' }
}

function New-Shortcut([string]$LinkPath, [string]$Arguments) {
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($LinkPath)
    $sc.TargetPath = $PsExe
    $sc.Arguments = ("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File `"$ScriptPath`" $Arguments").Trim()
    $sc.WorkingDirectory = Split-Path $ScriptPath
    $sc.IconLocation = "$env:SystemRoot\System32\shell32.dll,13"
    $sc.Save()
}

# =============================================================== background work (keeps the window responsive)
$script:BgJobs = New-Object System.Collections.ArrayList

function Start-Bg([scriptblock]$Work, [object[]]$ArgList, [scriptblock]$OnDone) {
    $ps = [powershell]::Create()
    [void]$ps.AddScript($Work.ToString())
    foreach ($a in $ArgList) { [void]$ps.AddArgument($a) }
    $h = $ps.BeginInvoke()
    [void]$script:BgJobs.Add([pscustomobject]@{ Ps = $ps; Handle = $h; OnDone = $OnDone })
}

function Update-Bg {
    foreach ($j in @($script:BgJobs)) {
        if (-not $j.Handle.IsCompleted) { continue }
        $res = $null; $err = $null
        try {
            $out = $j.Ps.EndInvoke($j.Handle)
            if ($out.Count -gt 0) { $res = $out[$out.Count - 1] }
        } catch { $err = $_.Exception.Message }
        if (-not $err -and -not $res -and $j.Ps.Streams.Error.Count -gt 0) { $err = $j.Ps.Streams.Error[0].ToString() }
        $j.Ps.Dispose()
        $script:BgJobs.Remove($j)
        try { & $j.OnDone $res $err } catch {}
    }
}

$TestWork = {
    param($Domain, $Key)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $body = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"mcp-control","version":"2.0"}}}'
    $headers = @{
        'Authorization'              = "Bearer $Key"
        'Accept'                     = 'application/json, text/event-stream'
        'ngrok-skip-browser-warning' = 'true'
    }
    try {
        $r = Invoke-WebRequest -Uri "https://$Domain/mcp" -Method Post -Body $body -ContentType 'application/json' -Headers $headers -UseBasicParsing -TimeoutSec 25
        return [pscustomobject]@{ Ok = $true; Msg = "Всё работает: сервер ответил через интернет (HTTP $($r.StatusCode)), ключ принят." }
    } catch {
        $code = 0
        try { $code = [int]$_.Exception.Response.StatusCode } catch {}
        if ($code -eq 401) { return [pscustomobject]@{ Ok = $false; Msg = 'Ошибка 401: ключ не принят. Ключ в программе должен совпадать с токеном доступа в настройках MCP-коннектора ИИ-клиента.' } }
        if ($code -gt 0) { return [pscustomobject]@{ Ok = $false; Msg = "Ошибка HTTP ${code}: $($_.Exception.Message)" } }
        return [pscustomobject]@{ Ok = $false; Msg = "Нет связи: $($_.Exception.Message)" }
    }
}

$NodeWork = {
    $out = & winget install -e --id OpenJS.NodeJS.LTS --accept-source-agreements --accept-package-agreements 2>&1 | Out-String
    return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Msg = $out }
}

# =============================================================== UI (WPF, dark theme)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

$XamlText = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="MCP Control" Width="1000" Height="700" MinWidth="900" MinHeight="600"
        WindowStartupLocation="CenterScreen" Background="#16171A" Foreground="#E6E6E6"
        FontFamily="Segoe UI" FontSize="13">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="#E6E6E6"/>
      <Setter Property="Background" Value="#2B2D33"/>
      <Setter Property="Padding" Value="14,7"/>
      <Setter Property="Margin" Value="0,0,8,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="7" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.7"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="bd" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#2F6FEB"/><Setter Property="Foreground" Value="White"/>
    </Style>
    <Style x:Key="Success" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#238636"/><Setter Property="Foreground" Value="White"/>
    </Style>
    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#B62324"/><Setter Property="Foreground" Value="White"/>
    </Style>
    <Style x:Key="Small" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="12,5"/><Setter Property="Margin" Value="10,0,0,0"/>
    </Style>
    <Style TargetType="TabItem">
      <Setter Property="Foreground" Value="#C9CDD2"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TabItem">
            <Border x:Name="bd" Background="Transparent" CornerRadius="7" Padding="14,10" Margin="0,0,0,4" Width="190">
              <ContentPresenter ContentSource="Header"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Background" Value="#222429"/></Trigger>
              <Trigger Property="IsSelected" Value="True"><Setter TargetName="bd" Property="Background" Value="#2B2D33"/><Setter Property="Foreground" Value="White"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#24262B"/><Setter Property="Foreground" Value="#E6E6E6"/>
      <Setter Property="BorderBrush" Value="#34373E"/><Setter Property="Padding" Value="6,5"/>
      <Setter Property="CaretBrush" Value="White"/><Setter Property="SelectionBrush" Value="#2F6FEB"/>
    </Style>
    <Style TargetType="PasswordBox">
      <Setter Property="Background" Value="#24262B"/><Setter Property="Foreground" Value="#E6E6E6"/>
      <Setter Property="BorderBrush" Value="#34373E"/><Setter Property="Padding" Value="6,5"/>
      <Setter Property="CaretBrush" Value="White"/>
    </Style>
    <Style TargetType="ListBox">
      <Setter Property="Background" Value="#24262B"/><Setter Property="Foreground" Value="#E6E6E6"/>
      <Setter Property="BorderBrush" Value="#34373E"/><Setter Property="Padding" Value="4"/>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="#E6E6E6"/><Setter Property="Margin" Value="0,4,0,6"/>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="#1F2024"/><Setter Property="BorderBrush" Value="#2E3036"/>
      <Setter Property="BorderThickness" Value="1"/><Setter Property="CornerRadius" Value="10"/>
      <Setter Property="Padding" Value="18"/><Setter Property="Margin" Value="0,0,0,14"/>
    </Style>
    <Style x:Key="H1" TargetType="TextBlock">
      <Setter Property="FontSize" Value="22"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,0,0,6"/><Setter Property="Foreground" Value="White"/>
    </Style>
    <Style x:Key="H2" TargetType="TextBlock">
      <Setter Property="FontSize" Value="15"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Margin" Value="0,0,0,10"/><Setter Property="Foreground" Value="White"/>
    </Style>
    <Style x:Key="Muted" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#9AA0A6"/><Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="Margin" Value="0,0,0,12"/>
    </Style>
    <Style x:Key="Log" TargetType="TextBox" BasedOn="{StaticResource {x:Type TextBox}}">
      <Setter Property="FontFamily" Value="Consolas"/><Setter Property="FontSize" Value="12"/>
      <Setter Property="IsReadOnly" Value="True"/><Setter Property="TextWrapping" Value="NoWrap"/>
      <Setter Property="VerticalScrollBarVisibility" Value="Auto"/><Setter Property="HorizontalScrollBarVisibility" Value="Auto"/>
    </Style>
  </Window.Resources>

  <Grid Margin="18">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <StackPanel Grid.Row="0" Margin="4,0,0,16">
      <TextBlock Text="MCP Control" FontSize="26" FontWeight="Bold" Foreground="White"/>
      <TextBlock Text="MCP-доступ ИИ-ассистента к файлам и PowerShell на этом компьютере" Foreground="#9AA0A6"/>
    </StackPanel>

    <Border x:Name="uiUpdateBar" Grid.Row="1" Visibility="Collapsed" Background="#3A2F0B" BorderBrush="#D29922" BorderThickness="1" CornerRadius="8" Padding="14,10" Margin="0,0,0,14">
      <DockPanel>
        <Button x:Name="uiBtnReloadApp" Content="Перезапустить окно" DockPanel.Dock="Right" Style="{StaticResource Accent}" Margin="10,0,0,0"/>
        <TextBlock Text="Программа обновлена. Перезапусти окно, чтобы увидеть изменения — сервер при этом продолжит работать." VerticalAlignment="Center" TextWrapping="Wrap"/>
      </DockPanel>
    </Border>

    <TabControl x:Name="uiTabs" Grid.Row="2" TabStripPlacement="Left" Background="Transparent" BorderThickness="0" Padding="18,0,0,0">

      <TabItem Header="Главная">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel>
            <Border Style="{StaticResource Card}">
              <Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                <Ellipse x:Name="uiDot" Width="20" Height="20" Fill="#6E7681" VerticalAlignment="Top" Margin="0,6,16,0"/>
                <StackPanel Grid.Column="1">
                  <TextBlock x:Name="uiStatusTitle" Text="..." FontSize="19" FontWeight="SemiBold" Foreground="White" TextWrapping="Wrap"/>
                  <TextBlock x:Name="uiSgStatus" Text="supergateway: ..." Foreground="#9AA0A6" Margin="0,8,0,0" TextWrapping="Wrap"/>
                  <TextBlock x:Name="uiNgStatus" Text="ngrok: ..." Foreground="#9AA0A6" Margin="0,2,0,0" TextWrapping="Wrap"/>
                  <WrapPanel Margin="0,16,0,0">
                    <Button x:Name="uiBtnStart" Content="Запустить" Style="{StaticResource Success}"/>
                    <Button x:Name="uiBtnStop" Content="Остановить" Style="{StaticResource Danger}"/>
                    <Button x:Name="uiBtnRestart" Content="Перезапустить"/>
                    <Button x:Name="uiBtnTest" Content="Проверить соединение" Style="{StaticResource Accent}"/>
                  </WrapPanel>
                </StackPanel>
              </Grid>
            </Border>

            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Адрес MCP-сервера" Style="{StaticResource H2}"/>
                <TextBlock Style="{StaticResource Muted}" Text="Вставь этот адрес в поле MCP server URL при добавлении коннектора в ИИ-клиенте, а в поле Access token вставь ключ с вкладки «Ключ доступа»."/>
                <DockPanel>
                  <Button x:Name="uiBtnCopyUrl" Content="Скопировать" DockPanel.Dock="Right" Style="{StaticResource Small}"/>
                  <TextBox x:Name="uiUrl" IsReadOnly="True" VerticalContentAlignment="Center"/>
                </DockPanel>
              </StackPanel>
            </Border>

            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Проверка системы" Style="{StaticResource H2}"/>
                <DockPanel Margin="0,3"><Button x:Name="uiFixNode" Content="Установить" DockPanel.Dock="Right" Style="{StaticResource Small}"/><TextBlock x:Name="uiChkNode" VerticalAlignment="Center" TextWrapping="Wrap"/></DockPanel>
                <DockPanel Margin="0,3"><Button x:Name="uiFixNgrok" Content="Скачать" DockPanel.Dock="Right" Style="{StaticResource Small}"/><TextBlock x:Name="uiChkNgrok" VerticalAlignment="Center" TextWrapping="Wrap"/></DockPanel>
                <DockPanel Margin="0,3"><Button x:Name="uiFixToken" Content="Ввести токен" DockPanel.Dock="Right" Style="{StaticResource Small}"/><TextBlock x:Name="uiChkToken" VerticalAlignment="Center" TextWrapping="Wrap"/></DockPanel>
                <DockPanel Margin="0,3"><Button x:Name="uiFixKey" Content="Задать ключ" DockPanel.Dock="Right" Style="{StaticResource Small}"/><TextBlock x:Name="uiChkKey" VerticalAlignment="Center" TextWrapping="Wrap"/></DockPanel>
                <DockPanel Margin="0,3"><Button x:Name="uiFixDirs" Content="Добавить папку" DockPanel.Dock="Right" Style="{StaticResource Small}"/><TextBlock x:Name="uiChkDirs" VerticalAlignment="Center" TextWrapping="Wrap"/></DockPanel>
                <Button x:Name="uiBtnRecheck" Content="Проверить ещё раз" HorizontalAlignment="Left" Margin="0,12,0,0"/>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>
      </TabItem>

      <TabItem Header="Папки">
        <DockPanel>
          <TextBlock DockPanel.Dock="Top" Text="Папки с доступом" Style="{StaticResource H1}"/>
          <TextBlock DockPanel.Dock="Top" Style="{StaticResource Muted}" Text="Агент может читать и менять файлы только в этих папках. После изменения сервер перезапускается сам. Пустой список запрещён: он открыл бы весь диск. Важно: команды PowerShell этим списком не ограничиваются."/>
          <WrapPanel DockPanel.Dock="Bottom" Margin="0,12,0,0">
            <Button x:Name="uiBtnAddDir" Content="Добавить папку" Style="{StaticResource Accent}"/>
            <Button x:Name="uiBtnRemoveDir" Content="Убрать выбранную"/>
            <Button x:Name="uiBtnOpenDir" Content="Открыть в проводнике"/>
          </WrapPanel>
          <ListBox x:Name="uiDirs" FontSize="14"/>
        </DockPanel>
      </TabItem>

      <TabItem Header="Ключ доступа">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel>
            <TextBlock Text="Ключ доступа" Style="{StaticResource H1}"/>
            <TextBlock Style="{StaticResource Muted}" Text="Это пароль между ИИ-клиентом и твоим ПК. Вставь его в поле Access token при добавлении MCP-коннектора. Не отправляй его в чат и не показывай на скриншотах. Хранится зашифрованным — расшифровать может только твоя учётная запись Windows."/>
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock x:Name="uiKeyStatus" FontSize="14" Margin="0,0,0,12"/>
                <WrapPanel>
                  <Button x:Name="uiBtnKeyCopy" Content="Скопировать ключ" Style="{StaticResource Accent}"/>
                  <Button x:Name="uiBtnKeyNew" Content="Создать новый ключ"/>
                </WrapPanel>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Ввести существующий ключ" Style="{StaticResource H2}"/>
                <DockPanel>
                  <Button x:Name="uiBtnKeySave" Content="Сохранить" DockPanel.Dock="Right" Style="{StaticResource Small}"/>
                  <PasswordBox x:Name="uiKeyInput" VerticalContentAlignment="Center"/>
                </DockPanel>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>
      </TabItem>

      <TabItem Header="Настройки">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel>
            <TextBlock Text="Настройки" Style="{StaticResource H1}"/>
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Туннель ngrok" Style="{StaticResource H2}"/>
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/><ColumnDefinition Width="12"/><ColumnDefinition Width="110"/><ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
                  <TextBlock Text="Домен" Foreground="#9AA0A6" Margin="0,0,0,4"/>
                  <TextBlock Grid.Column="2" Text="Порт" Foreground="#9AA0A6" Margin="0,0,0,4"/>
                  <TextBox x:Name="uiDomain" Grid.Row="1"/>
                  <TextBox x:Name="uiPort" Grid.Row="1" Grid.Column="2"/>
                  <Button x:Name="uiBtnSaveSettings" Grid.Row="1" Grid.Column="3" Content="Сохранить" Style="{StaticResource Small}"/>
                </Grid>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Токен ngrok" Style="{StaticResource H2}"/>
                <TextBlock Style="{StaticResource Muted}" Text="Нужен один раз на этом ПК. Возьми его в личном кабинете ngrok (Your Authtoken) и вставь сюда. Не отправляй его в чат."/>
                <DockPanel>
                  <Button x:Name="uiBtnNgTokenSave" Content="Сохранить токен" DockPanel.Dock="Right" Style="{StaticResource Small}"/>
                  <PasswordBox x:Name="uiNgToken" VerticalContentAlignment="Center"/>
                </DockPanel>
                <Button x:Name="uiBtnNgTokenPage" Content="Открыть страницу токена ngrok" HorizontalAlignment="Left" Margin="0,12,0,0"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Card}">
              <StackPanel>
                <TextBlock Text="Прочее" Style="{StaticResource H2}"/>
                <CheckBox x:Name="uiChkAutostart" Content="Запускать вместе с Windows (сервер стартует сам, окно свёрнуто)"/>
                <CheckBox x:Name="uiChkTelemetry" Content="Отправлять анонимную телеметрию Desktop Commander"/>
                <WrapPanel Margin="0,10,0,0">
                  <Button x:Name="uiBtnDesktop" Content="Создать ярлык на рабочем столе"/>
                  <Button x:Name="uiBtnOpenAppDir" Content="Открыть папку настроек"/>
                  <Button x:Name="uiBtnReloadApp2" Content="Перезапустить окно программы"/>
                </WrapPanel>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>
      </TabItem>

      <TabItem Header="Логи">
        <Grid>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="2*"/>
            <RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <TextBlock Text="Логи" Style="{StaticResource H1}"/>
          <TextBlock Grid.Row="1" Text="supergateway (запросы от ИИ-клиента)" Style="{StaticResource H2}" Margin="0,6,0,6"/>
          <TextBox x:Name="uiLogSg" Grid.Row="2" Style="{StaticResource Log}"/>
          <TextBlock Grid.Row="3" Text="ngrok (туннель)" Style="{StaticResource H2}" Margin="0,12,0,6"/>
          <TextBox x:Name="uiLogNg" Grid.Row="4" Style="{StaticResource Log}"/>
          <Button x:Name="uiBtnOpenLogs" Grid.Row="5" Content="Открыть папку логов" HorizontalAlignment="Left" Margin="0,12,0,0"/>
        </Grid>
      </TabItem>

    </TabControl>

    <Border Grid.Row="3" Background="#1F2024" CornerRadius="8" Padding="12,8" Margin="0,14,0,0">
      <TextBlock x:Name="uiStatusBar" Text="Готово." Foreground="#9AA0A6" TextWrapping="Wrap"/>
    </Border>
  </Grid>
</Window>
'@

$script:settings = Read-Settings
$script:U = @{}
$script:BrushConv = $null
$script:ScriptStamp = (Get-Item $ScriptPath).LastWriteTimeUtc
$script:SkipCloseAsk = $false

function Get-Brush([string]$Hex) {
    if (-not $script:BrushConv) { $script:BrushConv = New-Object Windows.Media.BrushConverter }
    return $script:BrushConv.ConvertFromString($Hex)
}

function Build-Ui {
    [xml]$x = $XamlText
    $reader = New-Object System.Xml.XmlNodeReader $x
    $script:Window = [Windows.Markup.XamlReader]::Load($reader)
$IconPath = Join-Path (Split-Path $ScriptPath) 'MCPControl.ico'
if (Test-Path $IconPath) { try { $script:Window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create([Uri]$IconPath) } catch { } }
    foreach ($m in [regex]::Matches($XamlText, 'x:Name="ui(\w+)"')) {
        $n = $m.Groups[1].Value
        $script:U[$n] = $script:Window.FindName('ui' + $n)
    }
}

function Set-Status([string]$Text, [string]$Kind = 'info') {
    $U.StatusBar.Text = $Text
    switch ($Kind) {
        'ok'    { $c = $C_OK }
        'err'   { $c = $C_ERR }
        'warn'  { $c = $C_WARN }
        default { $c = $C_MUTED }
    }
    $U.StatusBar.Foreground = Get-Brush $c
}

function Show-Error([string]$Text) {
    Set-Status $Text 'err'
    [System.Windows.MessageBox]::Show($Text, $AppName, 'OK', 'Error') | Out-Null
}

function Ask-YesNo([string]$Text) {
    return ([System.Windows.MessageBox]::Show($Text, $AppName, 'YesNo', 'Warning') -eq 'Yes')
}

function Invoke-Safe([scriptblock]$Action) {
    try { & $Action } catch { Show-Error $_.Exception.Message }
    try { Update-View } catch {}
}

function Set-IfChanged($Box, [string]$Text) {
    if ($Box.Text -ne $Text) { $Box.Text = $Text; $Box.ScrollToEnd() }
}

function Set-Check($Label, $Button, [string]$State, [string]$Text) {
    switch ($State) {
        'ok'    { $Label.Text = [string][char]0x2714 + '  ' + $Text; $Label.Foreground = Get-Brush $C_OK;   $Button.Visibility = 'Collapsed' }
        'warn'  { $Label.Text = '!   ' + $Text;                        $Label.Foreground = Get-Brush $C_WARN; $Button.Visibility = 'Visible' }
        default { $Label.Text = [string][char]0x2716 + '  ' + $Text; $Label.Foreground = Get-Brush $C_ERR;  $Button.Visibility = 'Visible' }
    }
}

function Update-Dirs {
    $U.Dirs.Items.Clear()
    foreach ($d in @(Get-AllowedDirs)) { [void]$U.Dirs.Items.Add($d) }
}

function Restart-App {
    # New window first, then close this one without stopping the server.
    $script:SkipCloseAsk = $true
    Start-Process -FilePath $PsExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-STA', '-File', "`"$ScriptPath`"")
    $script:Window.Close()
}

function Update-Checks {
    $s = $script:settings
    if (Find-Npx) { Set-Check $U.ChkNode $U.FixNode 'ok' 'Node.js установлен' }
    else { Set-Check $U.ChkNode $U.FixNode 'err' 'Node.js не найден' }
    if (Find-Ngrok $s) { Set-Check $U.ChkNgrok $U.FixNgrok 'ok' 'ngrok установлен' }
    else { Set-Check $U.ChkNgrok $U.FixNgrok 'err' 'ngrok не найден' }
    if (Test-NgrokToken) { Set-Check $U.ChkToken $U.FixToken 'ok' 'Токен ngrok настроен' }
    else { Set-Check $U.ChkToken $U.FixToken 'warn' 'Токен ngrok не найден (если туннель запускается — всё в порядке)' }
    if (Get-ApiKey) { Set-Check $U.ChkKey $U.FixKey 'ok' 'Ключ доступа задан' }
    else { Set-Check $U.ChkKey $U.FixKey 'err' 'Ключ доступа не задан' }
    $n = @(Get-AllowedDirs).Count
    if ($n -gt 0) { Set-Check $U.ChkDirs $U.FixDirs 'ok' "Разрешённых папок: $n" }
    else { Set-Check $U.ChkDirs $U.FixDirs 'err' 'Нет разрешённых папок (пустой список = доступ ко всему диску)' }
}

function Update-View {
    $s = $script:settings
    $st = Read-State
    $sgAlive = Test-ProcAlive $st.SgPid $st.SgStart
    $ngAlive = Test-ProcAlive $st.NgPid $st.NgStart
    $listen = Test-PortListening $s.Port
    $tunnel = $false
    if ($ngAlive) { $tunnel = (@(Get-NgrokPublicUrls).Count -gt 0) }

    $sgOk = $false
    if ($sgAlive -and $listen) { $U.SgStatus.Text = 'supergateway: работает'; $sgOk = $true }
    elseif ($sgAlive) { $U.SgStatus.Text = 'supergateway: запускается...' }
    elseif ($listen) { $U.SgStatus.Text = "supergateway: порт $($s.Port) занят другим процессом (например, окном PowerShell, запущенным вручную)" }
    else { $U.SgStatus.Text = 'supergateway: остановлен' }

    if ($tunnel) { $U.NgStatus.Text = "ngrok: туннель открыт (https://$($s.Domain))" }
    elseif ($ngAlive) { $U.NgStatus.Text = 'ngrok: запускается...' }
    else { $U.NgStatus.Text = 'ngrok: остановлен' }

    $running = $sgAlive -or $ngAlive
    if ($sgOk -and $tunnel) { $U.Dot.Fill = Get-Brush $C_OK;   $U.StatusTitle.Text = 'Сервер работает — ИИ-клиент имеет доступ к ПК' }
    elseif ($running)       { $U.Dot.Fill = Get-Brush $C_WARN; $U.StatusTitle.Text = 'Сервер запускается...' }
    else                    { $U.Dot.Fill = Get-Brush $C_ERR;  $U.StatusTitle.Text = 'Сервер остановлен' }

    $U.BtnStart.IsEnabled = -not $running
    $U.BtnStop.IsEnabled = $running
    $U.BtnRestart.IsEnabled = $running
    if ($s.Domain) { $U.Url.Text = "https://$($s.Domain)/mcp" } else { $U.Url.Text = '(домен ngrok не задан: вкладка «Настройки»)' }
    try {
        if ((Get-Item $ScriptPath).LastWriteTimeUtc -ne $script:ScriptStamp) { $U.UpdateBar.Visibility = 'Visible' }
    } catch {}

    if (Get-ApiKey) { $U.KeyStatus.Text = [string][char]0x2714 + '  Ключ сохранён'; $U.KeyStatus.Foreground = Get-Brush $C_OK }
    else { $U.KeyStatus.Text = [string][char]0x2716 + '  Ключ не задан — введи существующий или создай новый'; $U.KeyStatus.Foreground = Get-Brush $C_ERR }

    Set-IfChanged $U.LogSg (Get-LogTail $SgLog 200)
    Set-IfChanged $U.LogNg (Get-LogTail $NgLog 200)
}

function Invoke-StartFromGui {
    if (Test-ServerRunning) { return }
    $conf = @(Get-Conflicts $script:settings)
    if ($conf.Count -gt 0) {
        $txt = ($conf | ForEach-Object { "- $($_.What): $($_.Name) (PID $($_.ProcId))" }) -join "`n"
        if (-not (Ask-YesNo "Мешают уже запущенные процессы (например, окна PowerShell, открытые вручную):`n`n$txt`n`nЗавершить их и запустить сервер?")) { return }
        foreach ($c in $conf) { Stop-Tree $c.ProcId }
        Start-Sleep -Milliseconds 1000
    }
    Start-Server $script:settings
    Set-Status 'Сервер запускается — обычно 10–20 секунд. Когда индикатор станет зелёным, нажми «Проверить соединение».'
}

function Copy-Key {
    $k = Get-ApiKey
    if ($k) { [System.Windows.Clipboard]::SetText($k); Set-Status 'Ключ скопирован в буфер обмена. Вставляй его только в поле Access token коннектора, не в чат.' 'ok' }
    else { Set-Status 'Ключ не задан.' 'err' }
}

function Connect-Handlers {
    # ---- main
    $U.BtnStart.Add_Click({ Invoke-Safe { Invoke-StartFromGui } })
    $U.BtnStop.Add_Click({ Invoke-Safe { Stop-Server; Set-Status 'Сервер остановлен. ИИ-клиент больше не имеет доступа к ПК.' } })
    $U.BtnRestart.Add_Click({ Invoke-Safe { Stop-Server; Start-Server $script:settings; Set-Status 'Сервер перезапускается...' } })
    $U.BtnTest.Add_Click({
        $key = Get-ApiKey
        if (-not $key) { Set-Status 'Сначала задай ключ доступа.' 'err'; return }
        $U.BtnTest.IsEnabled = $false
        Set-Status 'Проверяю соединение через интернет...'
        Start-Bg $TestWork @($script:settings.Domain, $key) {
            param($res, $err)
            $U.BtnTest.IsEnabled = $true
            if ($err) { Set-Status "Ошибка проверки: $err" 'err' }
            elseif ($res -and $res.Ok) { Set-Status $res.Msg 'ok' }
            elseif ($res) { Set-Status $res.Msg 'err' }
            else { Set-Status 'Проверка не вернула результат.' 'err' }
        }
    })
    $U.BtnCopyUrl.Add_Click({
        if (-not $script:settings.Domain) { Set-Status 'Сначала укажи домен ngrok на вкладке «Настройки».' 'err'; return }
        [System.Windows.Clipboard]::SetText($U.Url.Text); Set-Status 'Адрес скопирован.' 'ok'
    })

    # ---- system checks
    $U.FixNode.Add_Click({
        if (-not (Ask-YesNo 'Установить Node.js LTS через winget? Windows может запросить подтверждение.')) { return }
        $U.FixNode.IsEnabled = $false
        Set-Status 'Устанавливаю Node.js... это может занять пару минут.'
        Start-Bg $NodeWork @() {
            param($res, $err)
            $U.FixNode.IsEnabled = $true
            Update-Checks
            if (Find-Npx) { Set-Status 'Node.js установлен.' 'ok' }
            else { Set-Status 'Не удалось установить Node.js автоматически. Скачай его с nodejs.org и перезапусти программу.' 'err' }
        }
    })
    $U.FixNgrok.Add_Click({ Start-Process 'https://ngrok.com/download'; Set-Status 'Установи ngrok (можно через Microsoft Store), затем нажми «Проверить ещё раз».' })
    $U.FixToken.Add_Click({ $U.Tabs.SelectedIndex = 3 })
    $U.FixKey.Add_Click({ $U.Tabs.SelectedIndex = 2 })
    $U.FixDirs.Add_Click({ $U.Tabs.SelectedIndex = 1 })
    $U.BtnRecheck.Add_Click({ Invoke-Safe { Update-Checks; Set-Status 'Проверка обновлена.' } })

    # ---- folders
    $U.BtnAddDir.Add_Click({ Invoke-Safe {
        $d = New-Object System.Windows.Forms.FolderBrowserDialog
        $d.Description = 'Выбери папку, к которой агент получит доступ'
        if ($d.ShowDialog() -ne 'OK') { return }
        $path = $d.SelectedPath.TrimEnd('\')
        if ($path.Length -le 2) {
            if (-not (Ask-YesNo "Ты выбрал целый диск ($path\). Агент получит доступ ко всем файлам на нём. Точно?")) { return }
            $path = $path + '\'
        }
        $dirs = @(Get-AllowedDirs)
        if ($dirs -contains $path) { Set-Status 'Эта папка уже в списке.' 'warn'; return }
        $newDirs = @($dirs + $path)
        Invoke-WithServerPaused { Set-DcConfigValues $newDirs $null }
        Update-Dirs; Update-Checks
        Set-Status "Папка добавлена: $path" 'ok'
    } })
    $U.BtnRemoveDir.Add_Click({ Invoke-Safe {
        $sel = $U.Dirs.SelectedItem
        if (-not $sel) { Set-Status 'Выбери папку в списке.' 'warn'; return }
        $dirs = @(Get-AllowedDirs | Where-Object { $_ -ne $sel })
        if ($dirs.Count -eq 0) { Show-Error 'Нельзя убрать последнюю папку: пустой список открывает агенту весь диск. Сначала добавь другую.'; return }
        Invoke-WithServerPaused { Set-DcConfigValues $dirs $null }
        Update-Dirs; Update-Checks
        Set-Status "Папка убрана: $sel" 'ok'
    } })
    $U.BtnOpenDir.Add_Click({
        $sel = $U.Dirs.SelectedItem
        if (-not $sel -and $U.Dirs.Items.Count -gt 0) { $sel = $U.Dirs.Items[0] }
        if ($sel -and (Test-Path $sel)) { Start-Process explorer.exe $sel }
    })

    # ---- key
    $U.BtnKeyCopy.Add_Click({ Copy-Key })
    $U.BtnKeyNew.Add_Click({ Invoke-Safe {
        if (-not (Ask-YesNo 'Создать новый ключ? Старый перестанет работать, и новый нужно будет вставить в настройки MCP-коннектора ИИ-клиента.')) { return }
        $k = New-ApiKey
        Invoke-WithServerPaused { Set-ApiKey $k }
        [System.Windows.Clipboard]::SetText($k)
        Update-Checks
        Set-Status 'Новый ключ создан и скопирован. Вставь его в поле Access token MCP-коннектора ИИ-клиента.' 'ok'
    } })
    $U.BtnKeySave.Add_Click({ Invoke-Safe {
        $k = $U.KeyInput.Password.Trim()
        if ($k.Length -lt 32) { Set-Status 'Ключ слишком короткий (нужно не меньше 32 символов).' 'err'; return }
        Invoke-WithServerPaused { Set-ApiKey $k }
        $U.KeyInput.Password = ''
        Update-Checks
        Set-Status 'Ключ сохранён.' 'ok'
    } })

    # ---- settings
    $U.BtnSaveSettings.Add_Click({ Invoke-Safe {
        $dom = $U.Domain.Text.Trim() -replace '^https?://', '' -replace '/.*$', ''
        if (-not $dom) { Set-Status 'Укажи домен ngrok.' 'err'; return }
        $p = 0
        if (-not [int]::TryParse($U.Port.Text.Trim(), [ref]$p) -or $p -lt 1024 -or $p -gt 65535) { Set-Status 'Порт должен быть числом от 1024 до 65535.' 'err'; return }
        $newDom = $dom; $newPort = $p
        Invoke-WithServerPaused {
            $script:settings.Domain = $newDom
            $script:settings.Port = $newPort
            Save-Settings $script:settings
        }
        $U.Domain.Text = $newDom
        Set-Status 'Настройки сохранены. Если домен изменился — обнови адрес MCP-сервера в настройках коннектора.' 'ok'
    } })
    $U.BtnNgTokenSave.Add_Click({ Invoke-Safe {
        $t = $U.NgToken.Password.Trim()
        if ($t.Length -lt 10) { Set-Status 'Вставь токен ngrok.' 'err'; return }
        Set-NgrokToken $t
        $U.NgToken.Password = ''
        Update-Checks
        Set-Status 'Токен ngrok сохранён.' 'ok'
    } })
    $U.BtnNgTokenPage.Add_Click({ Start-Process 'https://dashboard.ngrok.com/get-started/your-authtoken' })
    $U.ChkTelemetry.Add_Click({
        $val = [bool]$U.ChkTelemetry.IsChecked
        Invoke-Safe { Invoke-WithServerPaused { Set-DcConfigValues $null $val }; Set-Status 'Настройка телеметрии сохранена.' 'ok' }
    })
    $U.ChkAutostart.Add_Click({
        Invoke-Safe {
            if ($U.ChkAutostart.IsChecked) { New-Shortcut $StartupLink '-AutoStart'; Set-Status 'Автозапуск включён.' 'ok' }
            else { if (Test-Path $StartupLink) { Remove-Item $StartupLink -Force }; Set-Status 'Автозапуск выключен.' }
        }
    })
    $U.BtnDesktop.Add_Click({ Invoke-Safe { New-Shortcut $DesktopLink ''; Set-Status 'Ярлык «MCP Control» создан на рабочем столе.' 'ok' } })
    $U.BtnOpenAppDir.Add_Click({ Start-Process explorer.exe $AppDir })

    # ---- logs
    $U.BtnOpenLogs.Add_Click({ Start-Process explorer.exe $LogDir })
    $U.BtnReloadApp.Add_Click({ Invoke-Safe { Restart-App } })
    $U.BtnReloadApp2.Add_Click({ Invoke-Safe { Restart-App } })

    # ---- window
    $script:Window.Add_Closing({
        param($sender, $e)
        if ($script:SkipCloseAsk) { return }
        if (Test-ServerRunning) {
            $r = [System.Windows.MessageBox]::Show("Остановить сервер перед выходом?`n`nДа — остановить (агент потеряет доступ к ПК).`nНет — оставить работать в фоне.", $AppName, 'YesNoCancel', 'Question')
            if ($r -eq 'Cancel') { $e.Cancel = $true; return }
            if ($r -eq 'Yes') { Stop-Server }
        }
    })
}

function Initialize-View {
    $U.Domain.Text = $script:settings.Domain
    $U.Port.Text = [string]$script:settings.Port
    $U.ChkTelemetry.IsChecked = (Get-Telemetry)
    $U.ChkAutostart.IsChecked = (Test-Path $StartupLink)
    Update-Dirs
    Update-Checks
    Update-View
}

# =============================================================== self test (no window shown, nothing changed)
if ($SelfTest) {
    $s = $script:settings
    "MCP Control self-test"
    "Script:          $ScriptPath"
    "Domain / port:   $($s.Domain) / $($s.Port)"
    "npx:             $(Find-Npx)"
    "ngrok:           $(Find-Ngrok $s)"
    "ngrok token:     $(Test-NgrokToken)"
    "Key stored:      $([bool](Get-ApiKey))"
    "Allowed dirs:    $((Get-AllowedDirs) -join '; ')"
    "Telemetry:       $(Get-Telemetry)"
    "Port listening:  $(Test-PortListening $s.Port)"
    "Managed running: $(Test-ServerRunning)"
    "Conflicts:       $((@(Get-Conflicts $s) | ForEach-Object { "$($_.What)=$($_.Name)#$($_.ProcId)" }) -join ', ')"
    Build-Ui
    $missing = @($script:U.Keys | Where-Object { $null -eq $script:U[$_] })
    "UI elements:     $($script:U.Count) (missing: $($missing -join ', '))"
    Connect-Handlers
    Initialize-View
    "UI init:         OK"
    exit 0
}

# =============================================================== run
Build-Ui
Connect-Handlers

$script:ViewTimer = New-Object Windows.Threading.DispatcherTimer
$script:ViewTimer.Interval = [TimeSpan]::FromSeconds(3)
$script:ViewTimer.Add_Tick({ try { Update-View } catch {} })

$script:BgTimer = New-Object Windows.Threading.DispatcherTimer
$script:BgTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$script:BgTimer.Add_Tick({ try { Update-Bg } catch {} })

$script:Window.Add_Loaded({
    try { Initialize-View } catch { Show-Error $_.Exception.Message }
    if ($AutoStart) {
        $script:Window.WindowState = 'Minimized'
        try { Start-Server $script:settings; Set-Status 'Автозапуск: сервер запускается...' } catch { Show-Error $_.Exception.Message }
    }
    $script:ViewTimer.Start()
    $script:BgTimer.Start()
})

[void]$script:Window.ShowDialog()
$script:ViewTimer.Stop()
$script:BgTimer.Stop()
