@echo off
REM Developer convenience: run the server from source. End users should use
REM weshare.exe instead (see scripts\build_exe.ps1). On first start the server
REM creates config.yaml, data\ and certs\ in this folder automatically.
cd /d "%~dp0"
python -m venv venv 2>nul
call venv\Scripts\activate.bat
pip install -r requirements.txt -q
python -m server %*
