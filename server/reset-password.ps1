# KevinChat password reset: run on the server PC. Password never leaves it.
$cfgPath = Join-Path $PSScriptRoot 'config.json'
$cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
if (-not $cfg.user) {
  Write-Host 'No account yet. Open KevinChat locally to create one.'
  Read-Host 'Press Enter to close'; exit
}
function Read-Pw($prompt) {
  $secure = Read-Host $prompt -AsSecureString
  return [Runtime.InteropServices.Marshal]::PtrToStringUni(
    [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
}
Write-Host ("Account: " + $cfg.user.username)
$pw1 = Read-Pw 'Enter NEW password (at least 8 chars, hidden)'
$pw2 = Read-Pw 'Enter it AGAIN to confirm'
if ($pw1 -ne $pw2) { Write-Host 'Passwords do not match. Run again.'; Read-Host 'Press Enter to close'; exit }
if ($pw1.Length -lt 8) { Write-Host 'Too short (min 8). Run again.'; Read-Host 'Press Enter to close'; exit }
$env:KC_NEW_PW = $pw1
$env:KC_USER = $cfg.user.username
$nodeScript = @'
const crypto = require('crypto');
const fs = require('fs');
const https = require('https');
const cfgPath = process.argv[2];
const cfg = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
const salt = crypto.randomBytes(16).toString('hex');
cfg.user.salt = salt;
const pw = process.env.KC_NEW_PW.replace(/[\uFF01-\uFF5E]/g, c => String.fromCharCode(c.charCodeAt(0) - 0xFEE0)).replace(/\u3000/g, ' ');
cfg.user.passwordHash = crypto.scryptSync(pw, salt, 64).toString('hex');
fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2));
console.log('hash updated');
'@
$tmp = Join-Path $env:TEMP 'kc-reset.js'
[IO.File]::WriteAllText($tmp, $nodeScript)
& 'C:\Program Files\nodejs\node.exe' $tmp $cfgPath
Remove-Item $tmp -ErrorAction SilentlyContinue
# clear sessions
$dataPath = Join-Path $PSScriptRoot 'data\messages.json'
if (Test-Path $dataPath) {
  $clearScript = Join-Path $env:TEMP 'kc-clear.js'
  [IO.File]::WriteAllText($clearScript, "const fs=require('fs');const p=process.argv[2];const s=JSON.parse(fs.readFileSync(p,'utf8'));s.sessions={};fs.writeFileSync(p,JSON.stringify(s,null,2));")
  & 'C:\Program Files\nodejs\node.exe' $clearScript $dataPath
  Remove-Item $clearScript -ErrorAction SilentlyContinue
}
# restart service so it loads the new hash
$owner = (Get-NetTCPConnection -LocalPort 18787 -State Listen -ErrorAction SilentlyContinue).OwningProcess
if ($owner) { Stop-Process -Id $owner -Force }
Start-Sleep 1
Start-ScheduledTask -TaskName 'KevinChatServer'
Start-Sleep 3
# self-test login with the new password
$testScript = Join-Path $env:TEMP 'kc-test.js'
[IO.File]::WriteAllText($testScript, @'
const https = require('https');
const body = JSON.stringify({ username: process.env.KC_USER, password: process.env.KC_NEW_PW });
const req = https.request({ host: '127.0.0.1', port: 18787, path: '/api/login', method: 'POST',
  rejectUnauthorized: false, headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) } },
  res => { let d=''; res.on('data',c=>d+=c); res.on('end',()=>console.log('LOGIN TEST HTTP ' + res.statusCode)); });
req.on('error', e => console.log('LOGIN TEST ERROR ' + e.message));
req.end(body);
'@)
& 'C:\Program Files\nodejs\node.exe' $testScript
Remove-Item $testScript -ErrorAction SilentlyContinue
$env:KC_NEW_PW = $null
Write-Host 'Done. HTTP 200 above means the new password works.'
Read-Host 'Press Enter to close'
