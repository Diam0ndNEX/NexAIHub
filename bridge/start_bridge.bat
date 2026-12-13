@echo off
rem Start Nex Bridge (the LM Studio bridge for NexAIHub) on port 8765.
rem Real mode: talks to the local LM Studio server. Use --fake-llm for tests.
cd /d "%~dp0"
python nex_bridge.py --port 8765 %*
pause