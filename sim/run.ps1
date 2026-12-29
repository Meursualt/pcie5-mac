# Run one module's functional simulation with the Windows OSS CAD Suite.
# Use relative paths so the native Icarus tools can run in a Unicode workspace.
param(
    [Parameter(Mandatory, Position=0)]
    [ValidatePattern('^[a-z_]+$')][string]$Module,
    [hashtable]$Parameters=@{},
    [switch]$CompileOnly
)
$ErrorActionPreference='Stop'
$top="tb_$Module"
$bench="sim/$top.sv"
if (-not (Test-Path -LiteralPath $bench -PathType Leaf)) { throw "Missing $bench" }
$tools=Split-Path -Parent (Split-Path -Parent (Get-Command iverilog.exe).Source)
$library=Join-Path $tools 'lib/ivl'
$local='build/ivl'
New-Item -Path $local -ItemType Directory -Force | Out-Null
$plugins='system','vhdl_sys','vhdl_textio','v2005_math','va_math','v2009'
foreach ($file in @('ivlpp.exe','ivl.exe','vvp.tgt','vvp.conf') + ($plugins | ForEach-Object { "$_.vpi" })) {
    if (-not (Test-Path -LiteralPath "$local/$file")) {
        Copy-Item -LiteralPath "$library/$file" -Destination $local
    }
}
$sources=@(Get-Content -LiteralPath 'rtl/files.f')
if ($Module -in 'link','controller','compliance','loopback') { $sources+='sim/pipe_channel.sv' }
if ($Module -in 'controller','peer','dynamic','eq_feedback','link','fir_rate','eq_time') { $sources+='sim/pipe_sideband.sv' }
$sources+=$bench
$config="build/$top.cfg"
@(
    "root:$top"
    "basedir:$local"
    foreach ($plugin in $plugins) { "module:$local/$plugin.vpi" }
    'generation:2012'
    'generation:assertions'
    'generation:xtypes'
    'generation:shared-loop-index'
    'iwidth:32'
    'widthcap:131072'
    "out:build/$top.vvp"
    foreach ($entry in $Parameters.GetEnumerator()) {
        "defparam:$top.$($entry.Key)=$([int]$entry.Value)"
    }
) | Set-Content -LiteralPath $config -Encoding ascii
$preprocessed="build/$top.pp.sv"
& "$local/ivlpp.exe" -L @sources > $preprocessed
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& "$local/ivl.exe" "-C$config" "-C$local/vvp.conf" '--' $preprocessed
if ($LASTEXITCODE) { exit $LASTEXITCODE }
if ($CompileOnly) { return }
& vvp.exe -i "build/$top.vvp"
exit $LASTEXITCODE
