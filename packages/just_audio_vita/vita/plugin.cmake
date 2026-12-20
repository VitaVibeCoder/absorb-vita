# The C half of just_audio_vita: the player, ABSvita's MP4/AAC/MP3 code, Helix
# AAC, Sonic, and for URL sources its own HTTPS client over mbedTLS. mbedTLS is
# not in this repository: the build workflow clones it next to this file
# (see .github/workflows/build-vita.yml).
set(JAV ${CMAKE_CURRENT_LIST_DIR})
if(NOT EXISTS ${JAV}/mbedtls/library/ssl_tls.c)
  message(FATAL_ERROR "just_audio_vita: ${JAV}/mbedtls is missing. Run: git clone --depth 1 --branch v2.28.8 https://github.com/Mbed-TLS/mbedtls ${JAV}/mbedtls")
endif()

file(GLOB JAV_HELIX ${JAV}/helix-aac/*.c)
file(GLOB JAV_MBED ${JAV}/mbedtls/library/*.c)
list(FILTER JAV_MBED EXCLUDE REGEX "(net_sockets|timing|threading)[.]c$")

set(JAV_OWN
  ${JAV}/just_audio.c
  ${JAV}/soft.c
  ${JAV}/abs/reader.c
  ${JAV}/abs/mp4.c
  ${JAV}/abs/mp3.c
  ${JAV}/abs/aacstream.c
  ${JAV}/sonic/sonic.c
  ${JAV}/net/osal.c
  ${JAV}/net/entropy.c
  ${JAV}/net/http.c
  ${JAV}/net/httpsrc.c
  ${JAV}/net/blockcache.c)

list(APPEND PLUGIN_SOURCES ${JAV_OWN} ${JAV_HELIX} ${JAV_MBED})
set_source_files_properties(${JAV_OWN} ${JAV_MBED} PROPERTIES
  INCLUDE_DIRECTORIES "${JAV};${JAV}/net;${JAV}/mbedtls/include"
  COMPILE_DEFINITIONS "MBEDTLS_USER_CONFIG_FILE=\"jav_mbedtls_user.h\"")
list(APPEND PLUGIN_LIBS SceAudio_stub SceIofilemgr_stub SceKernelThreadMgr_stub SceProcessmgr_stub SceLibKernel_stub ScePower_stub SceNet_stub SceNetCtl_stub m)
