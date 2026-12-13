list(APPEND PLUGIN_SOURCES ${CMAKE_CURRENT_LIST_DIR}/just_audio.c)
list(APPEND PLUGIN_LIBS SceAudio_stub SceAudiodec_stub SceAvPlayer_stub SceSysmodule_stub SceAppMgr_stub)
