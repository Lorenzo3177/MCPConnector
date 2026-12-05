# Builds C:\Projects\MCPControl\MCPControl.exe (launcher for MCPControl.ps1) and MCPControl.ico.
# Uses the C# compiler that ships with Windows (.NET Framework 4.x). Nothing is downloaded.
# -OutDir  folder for MCPControl.exe (default: project root). The icon is always written to the project root.
param([string]$OutDir = '')
$ErrorActionPreference = 'Stop'
$build = $PSScriptRoot
$root  = Split-Path $build
if (-not $OutDir) { $OutDir = $root }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$ico   = Join-Path $root 'MCPControl.ico'
$exe   = Join-Path $OutDir 'MCPControl.exe'
$src   = Join-Path $build 'Launcher.cs'

Add-Type -AssemblyName System.Drawing

function New-IconPng([int]$size) {
    $bmp = New-Object System.Drawing.Bitmap $size, $size, ([System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.TextRenderingHint = 'AntiAliasGridFit'
    $g.Clear([System.Drawing.Color]::Transparent)
    $r = [Math]::Max(2, [int]($size * 0.22))
    $d = $r * 2
    $w = $size - 1
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($w - $d, 0, $d, $d, 270, 90)
    $path.AddArc($w - $d, $w - $d, $d, $d, 0, 90)
    $path.AddArc(0, $w - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $rect = New-Object System.Drawing.Rectangle 0, 0, $size, $size
    $c1 = [System.Drawing.Color]::FromArgb(255, 59, 130, 246)
    $c2 = [System.Drawing.Color]::FromArgb(255, 30, 58, 138)
    $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush $rect, $c1, $c2, 45
    $g.FillPath($brush, $path)
    $fontSize = [single]($size * 0.46)
    $font = New-Object System.Drawing.Font 'Consolas', $fontSize, ([System.Drawing.FontStyle]::Bold), ([System.Drawing.GraphicsUnit]::Pixel)
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Alignment = 'Center'
    $fmt.LineAlignment = 'Center'
    $textRect = New-Object System.Drawing.RectangleF 0, ([single]($size * 0.02)), $size, $size
    $g.DrawString('>_', $font, [System.Drawing.Brushes]::White, $textRect, $fmt)
    if ($size -ge 32) {
        $dot = [int]($size * 0.2)
        $green = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 34, 197, 94))
        $g.FillEllipse($green, $size - $dot - [int]($size * 0.1), [int]($size * 0.1), $dot, $dot)
    }
    $g.Dispose()
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return ,$ms.ToArray()
}

# ICO container with PNG entries (supported since Windows Vista)
$sizes = 16, 24, 32, 48, 64, 128, 256
$pngs = @(foreach ($s in $sizes) { ,(New-IconPng $s) })
$out = New-Object System.IO.MemoryStream
$bw = New-Object System.IO.BinaryWriter $out
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $s = $sizes[$i]; $b = if ($s -ge 256) { 0 } else { $s }
    $bw.Write([byte]$b); $bw.Write([byte]$b); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32)
    $bw.Write([uint32]$pngs[$i].Length); $bw.Write([uint32]$offset)
    $offset += $pngs[$i].Length
}
foreach ($p in $pngs) { $bw.Write([byte[]]$p) }
$bw.Flush()
try {
    [System.IO.File]::WriteAllBytes($ico, $out.ToArray())
    "Icon: $ico"
} catch {
    # MCP Control is running and holds the icon open: keep the existing icon
    if (-not (Test-Path $ico)) { throw }
    "Icon: $ico (in use by the running app, existing icon kept)"
}

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { throw 'C# compiler (csc.exe) not found' }
& $csc /nologo /target:winexe /platform:anycpu /optimize+ /codepage:65001 "/win32icon:$ico" "/out:$exe" /reference:System.Windows.Forms.dll $src
if ($LASTEXITCODE -ne 0) { throw "csc failed with code $LASTEXITCODE" }
"Exe:  $exe ($((Get-Item $exe).Length) bytes)"
