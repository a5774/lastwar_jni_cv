@echo off
"E:\android-sdk\cmake\3.22.1\bin\cmake.exe" ^
  -S "E:\lastwar_jni_cv\app\src\main\cpp\tools" ^
  -B "E:\lastwar_jni_cv\app\.cxx\event\arm64-v8a" ^
  -G Ninja ^
  -DCMAKE_SYSTEM_NAME=Android ^
  -DCMAKE_EXPORT_COMPILE_COMMANDS=ON ^
  -DCMAKE_SYSTEM_VERSION=28 ^
  -DANDROID_PLATFORM=android-28 ^
  -DANDROID_ABI=arm64-v8a ^
  -DCMAKE_ANDROID_ARCH_ABI=arm64-v8a ^
  -DANDROID_NDK="E:\android-sdk\ndk\27.0.12077973" ^
  -DCMAKE_ANDROID_NDK="E:\android-sdk\ndk\27.0.12077973" ^
  -DCMAKE_TOOLCHAIN_FILE="E:\android-sdk\ndk\27.0.12077973\build\cmake\android.toolchain.cmake" ^
  -DCMAKE_MAKE_PROGRAM="E:\android-sdk\cmake\3.22.1\bin\ninja.exe" ^
  -DCMAKE_CXX_FLAGS=-std=c++17 ^
  -DANDROID_STL=c++_static ^
  -DCMAKE_VERBOSE_MAKEFILE=ON ^
  -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="E:\lastwar_jni_cv\app\src\main\assets\bin" ^
  -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="E:\lastwar_jni_cv\app\src\main\assets\bin" ^
  -DCMAKE_BUILD_TYPE=Release
if errorlevel 1 exit /b %errorlevel%

"E:\android-sdk\cmake\3.22.1\bin\ninja.exe" -C "E:\lastwar_jni_cv\app\.cxx\event\arm64-v8a"
@REM  adb shell su -c dumpsys deviceidle whitelist +"com.tencent.mm"
@REM  adb disconnect
@REM  adb shell su -c pkill frp_scrcpy
@REM  adb -s 3c41b6f5 push E:\lastwar_jni_cv\app\src\main\assets\bin\frp_scrcpy /sdcard/
@REM  adb -s 3c41b6f5 shell su -c mv /sdcard/frp_scrcpy /data/adb/modules/kvm-weak-improve/
@REM  adb -s 3c41b6f5 shell su -c chmod 777 /data/adb/modules/kvm-weak-improve/frp_scrcpy
@REM  adb -s 3c41b6f5 shell su -c /data/adb/modules/kvm-weak-improve/frp_scrcpy
@REM  timeout /t 3
@REM  adb connect 139.196.194.141:7002

 adb shell su -c pkill frp_scrcpy
 adb push E:\lastwar_jni_cv\app\src\main\assets\bin\frp_scrcpy /sdcard/
 adb shell su -c mv /sdcard/frp_scrcpy /data/adb/modules/kvm-weak-improve/
 adb shell su -c chmod 777 /data/adb/modules/kvm-weak-improve/frp_scrcpy
@REM  adb shell su -c /data/adb/modules/kvm-weak-improve/frp_scrcpy

copy /Y E:\lastwar_jni_cv\app\src\main\assets\bin\frp_scrcpy  E:\android-sdk\platform-tools\kvm-wek-improve\

@REM  adb push E:\lastwar_jni_cv\app\src\main\assets\bin\inotify_stroge /sdcard/
@REM  adb push E:\lastwar_jni_cv\app\src\main\assets\bin\zoom_events /sdcard/
@REM  adb shell su -c mv /sdcard/zoom_events /data/lost+found
@REM  adb shell su -c chmod 777 /data/lost+found/zoom_events
@REM  adb shell su -c /data/lost+found/zoom_events

@REM adb push E:\lastwar_jni_cv\app\src\main\assets\bin\frp_scrcpy /sdcard/