@echo off
call "C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars32.bat" || exit /b 1
cd /d %~dp0licecap
if not exist obj mkdir obj
set SRC=..\WDL\giflib\dgif_lib.c ..\WDL\giflib\egif_lib.c ..\WDL\giflib\gif_hash.c ..\WDL\giflib\gifalloc.c ..\WDL\zlib\adler32.c ..\WDL\zlib\compress.c ..\WDL\zlib\crc32.c ..\WDL\zlib\deflate.c ..\WDL\zlib\infback.c ..\WDL\zlib\inffast.c ..\WDL\zlib\inflate.c ..\WDL\zlib\inftrees.c ..\WDL\zlib\trees.c ..\WDL\zlib\uncompr.c ..\WDL\zlib\zutil.c ..\WDL\win32_utf8.c
set SRCPP=..\WDL\lice\lice_gif.cpp ..\WDL\lice\lice.cpp ..\WDL\lice\lice_arc.cpp ..\WDL\lice\lice_gif_write.cpp ..\WDL\lice\lice_lcf.cpp ..\WDL\lice\lice_line.cpp ..\WDL\lice\lice_palette.cpp ..\WDL\lice\lice_text.cpp ..\WDL\filebrowse.cpp ..\WDL\wingui\wndsize.cpp licecap_ui.cpp
rc /nologo /fo obj\licecap.res licecap.rc || exit /b 1
cl /nologo /O2 /EHsc /W1 /DWIN32 /DNDEBUG /D_WINDOWS /DHAVE_CONFIG_H /D_CRT_SECURE_NO_WARNINGS /DNO_LCF_SUPPORT_DUMMY /I..\WDL\giflib /Fo.\obj\ /Fe:licecap.exe %SRC% %SRCPP% obj\licecap.res /link /subsystem:windows winmm.lib d3d11.lib dxgi.lib kernel32.lib user32.lib gdi32.lib comdlg32.lib advapi32.lib shell32.lib ole32.lib oleaut32.lib uuid.lib
