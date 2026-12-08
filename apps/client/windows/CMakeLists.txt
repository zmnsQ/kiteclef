# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(remote_desktop LANGUAGES CXX)
include("${CMAKE_CURRENT_SOURCE_DIR}/rust_target.cmake")
if(DEFINED FLUTTER_TARGET_PLATFORM AND NOT FLUTTER_TARGET_PLATFORM STREQUAL RD_FLUTTER_TARGET)
  message(FATAL_ERROR "Flutter target ${FLUTTER_TARGET_PLATFORM} does not match the CMake target ${RD_FLUTTER_TARGET}.")
endif()
set(FLUTTER_TARGET_PLATFORM "${RD_FLUTTER_TARGET}")

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "remote_desktop")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd4100)
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# The desktop process discovers the node and native platform helper next to its executable.
get_filename_component(RD_REPO "${CMAKE_CURRENT_SOURCE_DIR}/../../.." ABSOLUTE)
find_program(RD_CARGO cargo REQUIRED)
if(DEFINED ENV{CARGO_TARGET_DIR})
  get_filename_component(RD_TARGET "$ENV{CARGO_TARGET_DIR}" ABSOLUTE BASE_DIR "${RD_REPO}")
else()
  set(RD_TARGET "${RD_REPO}/target")
endif()
add_custom_target(rd_nodes
  COMMAND "${RD_CARGO}" build --locked --target "${RD_RUST_TARGET}" --target-dir "${RD_TARGET}" -p rd-host -p rd-viewer -p rd-platform -p rd-seamless "$<$<NOT:$<CONFIG:Debug>>:--release>"
  COMMAND "${RD_CARGO}" build --locked --target "${RD_RUST_TARGET}" --manifest-path "${RD_REPO}/native/platform/windows/gamepad/Cargo.toml" --target-dir "${RD_TARGET}" "$<$<NOT:$<CONFIG:Debug>>:--release>"
  WORKING_DIRECTORY "${RD_REPO}"
  COMMAND_EXPAND_LISTS VERBATIM)
add_dependencies(${BINARY_NAME} rd_nodes)
set(RD_PROFILE "$<IF:$<CONFIG:Debug>,debug,release>")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

foreach(node IN ITEMS rd-host rd-viewer rd-platform rd-gamepad-win rd-seamless-window)
  install(PROGRAMS "${RD_TARGET}/${RD_RUST_TARGET}/${RD_PROFILE}/${node}.exe" DESTINATION "${CMAKE_INSTALL_PREFIX}" COMPONENT Runtime)
endforeach()

# Release and Profile bundles must run on a machine with no external FFmpeg.
# Inputs are verified build-machine files; nothing is fetched at install time.
set(RD_WIN_FFMPEG_EXE "$ENV{RD_WIN_FFMPEG_EXE}" CACHE FILEPATH "Approved standalone Windows FFmpeg executable")
set(RD_WIN_FFMPEG_SHA256 "$ENV{RD_WIN_FFMPEG_SHA256}" CACHE STRING "Approved SHA-256 of the FFmpeg executable")
set(RD_WIN_FFMPEG_NOTICES "$ENV{RD_WIN_FFMPEG_NOTICES}" CACHE PATH "Notices and source/build information for the approved FFmpeg")
find_package(Python3 QUIET COMPONENTS Interpreter)
if(RD_FLUTTER_TARGET STREQUAL "windows-arm64")
  set(RD_WIN_FFMPEG_ARCH "arm64")
else()
  set(RD_WIN_FFMPEG_ARCH "x64")
endif()
configure_file("stage_encoder_install.cmake.in" "${CMAKE_CURRENT_BINARY_DIR}/stage_encoder_install.cmake" @ONLY)
install(SCRIPT "${CMAKE_CURRENT_BINARY_DIR}/stage_encoder_install.cmake" COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the hook/build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)
