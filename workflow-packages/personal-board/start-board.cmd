@echo off
setlocal
python "%~dp0plugin\skills\personal-board\scripts\personal_board.py" start --open
if errorlevel 1 pause
