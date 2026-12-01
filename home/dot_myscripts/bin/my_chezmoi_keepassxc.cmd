@echo off
setlocal

if not defined KEEPASSXC_PASSPHRASE (
    >&2 echo my_chezmoi_keepassxc.cmd: KEEPASSXC_PASSPHRASE is not set
    exit /b 1
)

set "KEEPASSXC_PASSWORD_FILE=%TEMP%\my_chezmoi_keepassxc-%RANDOM%-%RANDOM%.tmp"
> "%KEEPASSXC_PASSWORD_FILE%" echo(%KEEPASSXC_PASSPHRASE%

where.exe keepassxc-cli.exe >nul 2>&1
if errorlevel 1 (
    >&2 echo my_chezmoi_keepassxc.cmd: keepassxc-cli.exe is not in PATH
    del /f /q "%KEEPASSXC_PASSWORD_FILE%" >nul 2>&1
    exit /b 1
)

keepassxc-cli.exe %* < "%KEEPASSXC_PASSWORD_FILE%"
set "KEEPASSXC_EXIT=%ERRORLEVEL%"
del /f /q "%KEEPASSXC_PASSWORD_FILE%" >nul 2>&1
exit /b %KEEPASSXC_EXIT%
