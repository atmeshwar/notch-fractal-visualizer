@echo off
title Notch Fractal Visualizer (Windows)
echo Starting local server for Notch Fractal Visualizer on http://localhost:8765 ...
echo Close this window to stop the server.
start "" "http://localhost:8765"
powershell -NoProfile -ExecutionPolicy Bypass -Command ^
  "$listener = [System.Net.HttpListener]::new(); $listener.Prefixes.Add('http://localhost:8765/'); $listener.Start(); $dir = '%~dp0'; while ($listener.IsListening) { $ctx = $listener.GetContext(); $path = Join-Path $dir 'index.html'; $bytes = [System.IO.File]::ReadAllBytes($path); $ctx.Response.ContentType = 'text/html; charset=utf-8'; $ctx.Response.ContentLength64 = $bytes.Length; $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length); $ctx.Response.Close(); }"
