cmake_minimum_required(VERSION 3.20)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0" CACHE STRING "Minimum macOS version")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "Universal binary")

project(xsvViewer VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 20)

set(NPP_MACOS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../notepad-plus-plus-macos"
    CACHE PATH "Path to the notepad-plus-plus-macos checkout")

set(XSV_CORE
    src/core/Dialect.cpp
    src/core/Export.cpp
    src/core/Filter.cpp
    src/core/Ini.cpp
    src/core/Options.cpp
    src/core/Table.cpp
    src/core/Text.cpp
    src/core/View.cpp
)

add_library(xsvViewer SHARED
    ${XSV_CORE}
    src/plugin/Document.cpp
    src/plugin/PluginMain.mm
    src/plugin/TableHostMac.mm
    src/plugin/GridMac.mm
    src/plugin/DialogsMac.mm
)
set_target_properties(xsvViewer PROPERTIES
    PREFIX ""
    SUFFIX ".dylib"
)

target_compile_options(xsvViewer PRIVATE
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
)

target_include_directories(xsvViewer PRIVATE
    src/core
    src/plugin
    "${NPP_MACOS_ROOT}/src"
    "${NPP_MACOS_ROOT}/scintilla/include"
)

find_library(COCOA_FRAMEWORK Cocoa REQUIRED)
target_link_libraries(xsvViewer PRIVATE ${COCOA_FRAMEWORK})
target_link_options(xsvViewer PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

if(NOT DEFINED NPP_PLUGIN_INSTALL_DIR)
    set(NPP_PLUGIN_INSTALL_DIR
        "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/xsvViewer")
endif()
install(TARGETS xsvViewer DESTINATION "${NPP_PLUGIN_INSTALL_DIR}")

# Offline test harness (host arch only is fine for development runs)
add_executable(xsvtests tests/test_core.cpp ${XSV_CORE})
target_include_directories(xsvtests PRIVATE src/core)
