file(GLOB JAV_HELIX ${CMAKE_CURRENT_LIST_DIR}/helix-aac/*.c)
list(APPEND PLUGIN_SOURCES
  ${CMAKE_CURRENT_LIST_DIR}/just_audio.c
  ${CMAKE_CURRENT_LIST_DIR}/soft.c
  ${CMAKE_CURRENT_LIST_DIR}/abs/reader.c
  ${CMAKE_CURRENT_LIST_DIR}/abs/mp4.c
  ${CMAKE_CURRENT_LIST_DIR}/abs/mp3.c
  ${CMAKE_CURRENT_LIST_DIR}/abs/aacstream.c
  ${CMAKE_CURRENT_LIST_DIR}/sonic/sonic.c
  ${JAV_HELIX})
list(APPEND PLUGIN_LIBS SceAudio_stub SceIofilemgr_stub SceKernelThreadMgr_stub SceProcessmgr_stub m)
