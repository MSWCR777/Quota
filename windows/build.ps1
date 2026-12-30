$ErrorActionPreference='Stop'
Set-Location $PSScriptRoot
python -m pip install imageio-ffmpeg pywin32 mss pillow
if (Get-Command winget -ErrorAction SilentlyContinue) {
  winget install --id 9PLM9XGG6VKS --source msstore --silent --disable-interactivity
}
$app = Get-StartApps | Where-Object { $_.Name -eq "Codex" } | Select-Object -First 1
if ($app) { Start-Process explorer.exe -ArgumentList ("shell:AppsFolder\"+$app.AppID); Start-Sleep 9 }
python record.py
if ($LASTEXITCODE) { throw "Capture failed" }
