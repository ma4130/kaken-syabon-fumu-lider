@echo off
chcp 65001 >nul
setlocal
rem ===== シャボン玉 ふみふみ：映しっぱなし版をローカルで起動 =====
rem  使いかた：このファイルをダブルクリック。終わるときは Alt+F4。
rem  game.html（時間つき）で起動したいときは start-game.bat。

set "HERE=%~dp0"
set "PAGE=%~1"
if "%PAGE%"=="" set "PAGE=index.html"
if not exist "%HERE%%PAGE%" (
  echo %PAGE% が見つかりません。zip をぜんぶ展開してから起動してください。
  pause
  exit /b 1
)

rem Chrome をさがす（なければ Edge）
set "BROWSER="
for %%P in (
  "%ProgramFiles%\Google\Chrome\Application\chrome.exe"
  "%ProgramFiles(x86)%\Google\Chrome\Application\chrome.exe"
  "%LocalAppData%\Google\Chrome\Application\chrome.exe"
  "%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe"
  "%ProgramFiles%\Microsoft\Edge\Application\msedge.exe"
) do if not defined BROWSER if exist %%P set "BROWSER=%%~P"
if not defined BROWSER (
  echo Chrome も Edge も見つかりませんでした。
  pause
  exit /b 1
)

rem ふだんのブラウザと分けた専用の設定フォルダ（位置合わせ・設定はここに残る）
set "PROFILE=%HERE%browser-data"

rem --kiosk                        全画面（Alt+F4 で終了）
rem --autoplay-policy=...          タッチしなくても音と BGM が鳴る
rem --use-fake-ui-for-media-stream カメラの「許可しますか？」を自動で許可（この専用ウィンドウだけ）
rem ファイルの場所をそのまま渡す（フォルダ名に空白や日本語があってもだいじょうぶ）
set "URL=%HERE%%PAGE%"

if defined DRYRUN (
  echo "%BROWSER%" --user-data-dir="%PROFILE%" --kiosk "%URL%"
  exit /b 0
)
start "" "%BROWSER%" --user-data-dir="%PROFILE%" --no-first-run --no-default-browser-check --kiosk --autoplay-policy=no-user-gesture-required --use-fake-ui-for-media-stream --disable-session-crashed-bubble --disable-features=Translate "%URL%"
endlocal
