# Regenerates assets/icons/retrace.ico (16-256 px) and retrace.res from the Retrace logo SVGs
# (retrace-mark.svg for 32 px and up, retrace-glyph.svg for 16 and 24 px).
# Needs Inkscape (SVG -> PNG), ImageMagick (PNG -> ICO) and the Windows SDK rc.exe.
# Run with pwsh 7.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$icons = Join-Path $root 'assets/icons'
$svg = Join-Path $icons 'retrace-mark.svg'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('retrace-icon-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
    $sizes = 16, 24, 32, 48, 64, 128, 256
    $pngs = foreach ($s in $sizes) {
        $png = Join-Path $tmp ("retrace-$s.png")
        if ($s -le 24) {
            # Small sizes use the tile-less glyph, which stays readable at 16 px.
            & inkscape --export-type=png --export-filename=$png -w $s (Join-Path $icons 'retrace-glyph.svg') | Out-Null
            & magick $png -background none -gravity center -extent "$($s)x$($s)" $png
        } else {
            & inkscape --export-type=png --export-filename=$png -w $s -h $s $svg | Out-Null
        }
        if (-not (Test-Path $png)) { throw "inkscape did not write $png" }
        $png
    }
    $ico = Join-Path $icons 'retrace.ico'
    & magick @pngs $ico
    if ($LASTEXITCODE -ne 0) { throw 'magick failed' }
    & (Join-Path $PSScriptRoot 'compile-res.ps1')
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
