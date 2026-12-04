$python = Get-Command python -ErrorAction Stop

$venvDir = Join-Path $PWD '.venv'
if(-not (Test-Path $venvDir)){ python -m venv $venvDir }

$activateScript = Join-Path $venvDir 'Scripts\Activate.ps1'
. $activateScript

python -m pip install --upgrade pip

$pinned=@(
    'numpy==1.26.4'
    'opencv-python==4.10.0.84'
    'pillow==10.2.0'
    'pyyaml==6.0.1'
    'tyro==0.8.5'
)
python -m pip install $pinned

$cuda=@('cu118','cu121','cpu')
foreach($c in $cuda){
    try{
        python -m pip install "torch==2.3.0+$c" "torchvision==0.18.0" "torchaudio==2.3.0" `
          --index-url https://download.pytorch.org/whl/$c `
          --no-build-isolation `
        Write-Host "Installed torch/$c"
        break
    }catch{}
}

Write-Host 'Installing LivePortrait requirements…'
python -m pip install -r .\python\requirements\liveportrait.txt

Write-Host 'Installing MuseTalk requirements…'
python -m pip install -r .\python\requirements\musetalk.txt

$helper=@(
  '✅ Environment ready.'
  'Activate the venv with: . .\.venv\Scripts\Activate.ps1'
  'Then run the app:'
  '  cd .\app'
  '  flutter pub get'
  '  flutter run -d windows'
  'If import errors appear for torch or torchvision, build a wheel that matches your CUDA version.'
)
Set-Content -Path env_ready.txt -Value $helper -Encoding UTF8

Write-Host 'All done – see env_ready.txt for the next steps.'

