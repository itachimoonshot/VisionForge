@echo off
cd /d "%~dp0..\.."
echo ================================================================================
echo TESTING ENHANCED BLENDER SCRIPT CHANGES
echo ================================================================================
echo.
echo 🧪 Running validation tests for:
echo   • Class mapping consistency fixes
echo   • Enhanced randomization scenarios
echo   • Small holes training improvements
echo   • Bracket orientation enhancements
echo.

python training/test_enhanced_script.py

echo.
echo ================================================================================
echo 🧪 TESTING COMPLETE
echo ================================================================================
echo.
echo If all tests PASSED, run the full data generation:
echo   run_memory_safe_desk_scene.bat
echo.
pause