@echo off
"%~dp0bin\noctilucent.bat" eval "Application.ensure_all_started(:noctilucent); Noctilucent.CLI.main(System.argv())" %*
