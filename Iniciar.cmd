@echo off
rem Abre el Bloqueador de procesos. Pide permisos de administrador si hace falta.
rem Modo simulacion (no detiene nada):  Iniciar.cmd -WhatIf
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0BloqueadorProcesos.ps1" %*
