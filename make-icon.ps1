# make-icon.ps1 - GPU Selector icon: dark tile, teal GPU chip with pins.
Add-Type -AssemblyName System.Drawing
$out = Join-Path $PSScriptRoot 'GPUSelector.ico'
$sizes = 16, 20, 24, 32, 40, 48, 64, 128, 256

function New-Canvas([int]$s) {
    $bmp = [System.Drawing.Bitmap]::new($s, $s, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    # rounded dark tile
    $path = [System.Drawing.Drawing2D.GraphicsPath]::new()
    $r = $s * 0.22
    $path.AddArc(0, 0, $r, $r, 180, 90)
    $path.AddArc($s - $r, 0, $r, $r, 270, 90)
    $path.AddArc($s - $r, $s - $r, $r, $r, 0, 90)
    $path.AddArc(0, $s - $r, $r, $r, 90, 90)
    $path.CloseFigure()
    $g.FillPath([System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(255, 14, 17, 22)), $path)
    # chip body
    $m = $s * 0.26; $cw = $s - 2 * $m
    $chip = [System.Drawing.RectangleF]::new($m, $m, $cw, $cw)
    $g.FillRectangle([System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(255, 13, 148, 136)), $chip)
    # inner die
    $im = $s * 0.38
    $g.FillRectangle([System.Drawing.SolidBrush]::new([System.Drawing.Color]::FromArgb(255, 45, 212, 191)), [System.Drawing.RectangleF]::new($im, $im, $s - 2 * $im, $s - 2 * $im))
    # pins
    $pen = [System.Drawing.Pen]::new([System.Drawing.Color]::FromArgb(255, 230, 237, 243), [float][Math]::Max(1.0, $s * 0.045))
    foreach ($t in @(0.36, 0.5, 0.64)) {
        $p = $s * $t
        $g.DrawLine($pen, $p, $s * 0.12, $p, $m)
        $g.DrawLine($pen, $p, $s - $m, $p, $s * 0.88)
        $g.DrawLine($pen, $s * 0.12, $p, $m, $p)
        $g.DrawLine($pen, $s - $m, $p, $s * 0.88, $p)
    }
    $pen.Dispose(); $path.Dispose(); $g.Dispose()
    return $bmp
}

$imgs = @(); foreach ($s in $sizes) { $imgs += New-Canvas $s }
$pngs = @()
foreach ($b in $imgs) { $ms = [System.IO.MemoryStream]::new(); $b.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $pngs += ,($ms.ToArray()); $ms.Dispose() }
$fs = [System.IO.File]::Create($out); $bw = [System.IO.BinaryWriter]::new($fs)
$bw.Write([UInt16]0); $bw.Write([UInt16]1); $bw.Write([UInt16]$imgs.Count)
$offset = 6 + (16 * $imgs.Count)
for ($i = 0; $i -lt $imgs.Count; $i++) {
    $sz = $imgs[$i].Width
    $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz })); $bw.Write([Byte]$(if ($sz -ge 256) { 0 } else { $sz }))
    $bw.Write([Byte]0); $bw.Write([Byte]0); $bw.Write([UInt16]1); $bw.Write([UInt16]32)
    $bw.Write([UInt32]$pngs[$i].Length); $bw.Write([UInt32]$offset); $offset += $pngs[$i].Length
}
foreach ($p in $pngs) { $bw.Write($p) }
$bw.Flush(); $bw.Close(); $fs.Close()
$imgs[-1].Save((Join-Path $PSScriptRoot 'GPUSelector-256.png'), [System.Drawing.Imaging.ImageFormat]::Png)
foreach ($i in $imgs) { $i.Dispose() }
Write-Output "wrote $out"