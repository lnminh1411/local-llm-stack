# Sends one command to the Local AI Host control pipe and prints the JSON reply.
# Usage: powershell -NoProfile -File Scripts\aipipe.ps1 -c "status"   (commands: docs\service.md, Control pipe)
param([Parameter(Mandatory)][Alias('c')][string]$Command, [int]$TimeoutMs = 5000)
$p = New-Object System.IO.Pipes.NamedPipeClientStream('.', 'LocalAIHost', [System.IO.Pipes.PipeDirection]::InOut)
$p.Connect($TimeoutMs)
$w = New-Object System.IO.StreamWriter($p, (New-Object System.Text.UTF8Encoding($false))); $w.AutoFlush = $true
$r = New-Object System.IO.StreamReader($p, [System.Text.Encoding]::UTF8)
$w.WriteLine($Command)
$r.ReadLine()
$p.Dispose()
