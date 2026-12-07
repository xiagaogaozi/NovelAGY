@echo off
chcp 65001 > nul
cd /d "%~dp0"
echo 正在启动 NovelAGY 电脑端 Bridge 服务...
python main.py
pause
