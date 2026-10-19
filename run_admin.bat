@echo off
REM Developer convenience: run the admin GUI from source. End users should use
REM weshare.exe instead (see scripts\build_exe.ps1).
cd /d "%~dp0"
python -m venv venv 2>nul
call venv\Scripts\activate.bat
pip install -r requirements.txt -q
pip install -r admin_app\requirements-admin.txt -q
python weshare.py
