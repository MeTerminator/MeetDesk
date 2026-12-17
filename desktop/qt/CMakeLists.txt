cmake_minimum_required(VERSION 3.21)
project(MeetDeskDesktop LANGUAGES C CXX)

set(CMAKE_INSTALL_BINDIR ".")
set(CMAKE_INSTALL_LIBDIR ".")
find_package(Qt6 6.4 REQUIRED COMPONENTS Widgets Concurrent Network)
find_package(Qt6Svg 6.4 REQUIRED CONFIG)
if(APPLE AND NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    get_target_property(qt_macos_minimum Qt6::Core QT_DARWIN_MIN_DEPLOYMENT_TARGET)
    if(qt_macos_minimum)
        set(CMAKE_OSX_DEPLOYMENT_TARGET "${qt_macos_minimum}")
    endif()
endif()
qt_standard_project_setup()

if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    # Avoid copy relocations against protected Qt symbols on newer distributions.
    add_compile_options($<$<COMPILE_LANGUAGE:CXX>:-fPIC>)
endif()

set(session_sources QuickAppIcons.cpp QuickAppDialog.cpp Style.cpp SessionWindow.cpp FileWindow.cpp
    TunnelWindow.cpp TerminalWindow.cpp TerminalScreen.cpp)
qt_add_executable(meetdesk WIN32 MACOSX_BUNDLE MeetDesk.cpp RemoteWindow.cpp ${session_sources})
file(GLOB quick_app_icons CONFIGURE_DEPENDS "quick-app-icons/*.png" "quick-app-icons/*.svg")
qt_add_resources(meetdesk "quick_app_icons" PREFIX "/quick-app-icons" BASE "quick-app-icons" FILES ${quick_app_icons})
qt_add_resources(meetdesk "device_cover" PREFIX "/artwork" BASE "../../assets" FILES ../../assets/desktop-cover.jpg)
qt_add_resources(meetdesk "application_icon" PREFIX "/icons" BASE "icons" FILES icons/MeetDesk.png)
if(APPLE OR WIN32)
    set_target_properties(meetdesk PROPERTIES OUTPUT_NAME MeetDesk)
    if(APPLE)
        target_sources(meetdesk PRIVATE icons/MeetDesk.icns)
        set_source_files_properties(icons/MeetDesk.icns PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
        set_target_properties(meetdesk PROPERTIES MACOSX_BUNDLE_ICON_FILE MeetDesk.icns)
    else()
        qt_add_resources(meetdesk "windows_startup" PREFIX "/startup" FILES WindowsStartup.ps1)
        target_sources(meetdesk PRIVATE icons/MeetDesk.rc)
        target_include_directories(meetdesk PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/icons")
    endif()
endif()
set(vterm "${CMAKE_CURRENT_SOURCE_DIR}/../../vendor/libvterm-0.3.3")
file(GLOB vterm_sources CONFIGURE_DEPENDS "${vterm}/src/*.c")
add_library(meetdesk_vterm STATIC ${vterm_sources})
set_target_properties(meetdesk_vterm PROPERTIES C_STANDARD 11 AUTOMOC OFF AUTOUIC OFF)
target_include_directories(meetdesk_vterm PUBLIC "${vterm}/include")
target_link_libraries(meetdesk PRIVATE Qt6::Concurrent Qt6::Network Qt6::Widgets Qt6::Svg meetdesk_vterm)
target_compile_features(meetdesk PRIVATE cxx_std_17)
if(APPLE)
    enable_language(OBJCXX)
    # Compile the AppKit bridge for the same architectures as Qt. The Unix
    # Makefiles generator used by our macOS build cannot enable Swift directly.
    set(panel_archs ${CMAKE_OSX_ARCHITECTURES})
    if(NOT panel_archs)
        set(panel_archs ${CMAKE_SYSTEM_PROCESSOR})
    endif()
    foreach(arch IN LISTS panel_archs)
        set(obj "${CMAKE_CURRENT_BINARY_DIR}/MacPermissionPanel-${arch}.o")
        add_custom_command(OUTPUT "${obj}"
            COMMAND xcrun --sdk macosx swiftc -O -parse-as-library -emit-object
                -target "${arch}-apple-macosx${CMAKE_OSX_DEPLOYMENT_TARGET}"
                "${CMAKE_CURRENT_SOURCE_DIR}/MacPermissionPanel.swift" -o "${obj}"
            DEPENDS MacPermissionPanel.swift VERBATIM)
        list(APPEND panel_objects "${obj}")
    endforeach()
    set(panel_object "${CMAKE_CURRENT_BINARY_DIR}/MacPermissionPanel.o")
    add_custom_command(OUTPUT "${panel_object}"
        COMMAND xcrun lipo -create ${panel_objects} -output "${panel_object}"
        DEPENDS ${panel_objects} VERBATIM)
    target_sources(meetdesk PRIVATE "${panel_object}")
    target_link_options(meetdesk PRIVATE -L/usr/lib/swift)

    target_sources(meetdesk PRIVATE MacSessionToolbar.mm MacHostPermissions.mm MacWallpaper.mm)
    set_source_files_properties(MacSessionToolbar.mm MacHostPermissions.mm MacWallpaper.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
    set_target_properties(meetdesk PROPERTIES OBJCXX_STANDARD 17 OBJCXX_STANDARD_REQUIRED YES)
    target_link_libraries(meetdesk PRIVATE "-framework ImageIO" "-framework AppKit" "-framework ApplicationServices")
else()
    target_sources(meetdesk PRIVATE Wallpaper.cpp)
    if(WIN32)
        add_executable(meetdesk-devices ../../native/windows/DeviceService.cpp)
        set_target_properties(meetdesk-devices PROPERTIES AUTOMOC OFF AUTOUIC OFF)
        target_compile_features(meetdesk-devices PRIVATE cxx_std_17)
        target_link_libraries(meetdesk-devices PRIVATE shell32 ole32 advapi32 setupapi uuid userenv wtsapi32)
        add_library(meetdesk-maintenance SHARED ../../native/windows/InstallerActions.cpp)
        set_target_properties(meetdesk-maintenance PROPERTIES AUTOMOC OFF AUTOUIC OFF
            MSVC_RUNTIME_LIBRARY MultiThreaded)
        target_compile_features(meetdesk-maintenance PRIVATE cxx_std_17)
        target_compile_options(meetdesk-maintenance PRIVATE $<$<CXX_COMPILER_ID:MSVC>:/utf-8>)
        target_link_libraries(meetdesk-maintenance PRIVATE shell32 ole32 oleaut32 advapi32 msi taskschd bcrypt uuid)
        install(TARGETS meetdesk-maintenance RUNTIME DESTINATION ".")
        install(TARGETS meetdesk-devices RUNTIME DESTINATION ".")
        target_link_libraries(meetdesk PRIVATE shell32 shlwapi ole32 user32 dwmapi advapi32)
    endif()
endif()
if(WIN32)
    file(GLOB session_icons CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/session-icons/*.svg")
else()
    file(GLOB session_icons CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/session-icons/*_20.svg")
endif()
qt_add_resources(meetdesk "session_artwork" PREFIX "/session" BASE "session-icons" FILES ${session_icons})
qt_add_resources(meetdesk "control_menu_icons"
    PREFIX "/control-menu-icons"
    BASE "control-menu-icons"
    FILES
        control-menu-icons/arrow.up.left.and.arrow.down.right.png
        control-menu-icons/cable.connector.png
        control-menu-icons/circle.lefthalf.filled.png
        control-menu-icons/command.png
        control-menu-icons/display.png
        control-menu-icons/eye.slash.png
        control-menu-icons/folder.png
        control-menu-icons/lock.shield.png
        control-menu-icons/macwindow.png
        control-menu-icons/mic.fill.png
        control-menu-icons/mic.png
        control-menu-icons/mic.slash.png
        control-menu-icons/photo.png
        control-menu-icons/point.3.connected.trianglepath.dotted.png
        control-menu-icons/rectangle.on.rectangle.png
        control-menu-icons/rectangle.portrait.and.arrow.right.png
        control-menu-icons/shippingbox.png
        control-menu-icons/speaker.slash.png
        control-menu-icons/speaker.wave.2.png
        control-menu-icons/terminal.png
)
set_target_properties(meetdesk PROPERTIES
    MACOSX_BUNDLE_BUNDLE_NAME MeetDesk
    MACOSX_BUNDLE_GUI_IDENTIFIER com.meetdesk.client
)
if(MSVC)
    target_compile_options(meetdesk PRIVATE /utf-8 /Zi)
    target_link_options(meetdesk PRIVATE /DEBUG:FULL /OPT:REF /OPT:ICF)
endif()

if(NOT APPLE)
    # The test runs itself as a scripted core in a private output directory.
    add_executable(dashboard_presence EXCLUDE_FROM_ALL ../../tests/dashboard_presence.cpp
        RemoteWindow.cpp Wallpaper.cpp ${session_sources})
    set_target_properties(dashboard_presence PROPERTIES OUTPUT_NAME meetdesk-core
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/presence-test")
    qt_add_resources(dashboard_presence "presence_icons" PREFIX "/session" BASE "session-icons"
        FILES session-icons/linux_offline_20.svg session-icons/linux_online_20.svg session-icons/all_device_20.svg)
    target_compile_features(dashboard_presence PRIVATE cxx_std_17)
    target_compile_options(dashboard_presence PRIVATE $<$<CXX_COMPILER_ID:MSVC>:/utf-8>)
    target_link_libraries(dashboard_presence PRIVATE Qt6::Concurrent Qt6::Network Qt6::Widgets Qt6::Svg meetdesk_vterm)
    if(WIN32)
        target_link_libraries(dashboard_presence PRIVATE shell32 shlwapi ole32 user32 dwmapi advapi32)
    endif()
    add_custom_target(check-dashboard-presence
        COMMAND ${CMAKE_COMMAND} -E env QT_QPA_PLATFORM=offscreen $<TARGET_FILE:dashboard_presence> --check
        DEPENDS dashboard_presence VERBATIM)

    # actual_size.cpp includes RemoteWindow.cpp to exercise the private Screen widget.
    add_executable(actual_size EXCLUDE_FROM_ALL ../../tests/actual_size.cpp ${session_sources})
    target_compile_features(actual_size PRIVATE cxx_std_17)
    target_compile_options(actual_size PRIVATE
        $<$<CXX_COMPILER_ID:MSVC>:/utf-8> $<$<CXX_COMPILER_ID:MSVC>:/UNDEBUG>
        $<$<NOT:$<CXX_COMPILER_ID:MSVC>>:-UNDEBUG>)
    target_link_libraries(actual_size PRIVATE Qt6::Concurrent Qt6::Network Qt6::Widgets Qt6::Svg meetdesk_vterm)
    if(WIN32)
        target_link_libraries(actual_size PRIVATE shell32 shlwapi ole32 user32 dwmapi advapi32)
    endif()
    add_custom_target(check-actual-size DEPENDS actual_size)
    foreach(scale IN ITEMS 1 1.25 1.5 1.75 2)
        add_custom_command(TARGET check-actual-size POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E env QT_QPA_PLATFORM=offscreen QT_SCALE_FACTOR=${scale}
                    $<TARGET_FILE:actual_size>
            VERBATIM)
    endforeach()
endif()

install(TARGETS meetdesk BUNDLE DESTINATION . RUNTIME DESTINATION "${CMAKE_INSTALL_BINDIR}")
if(WIN32 OR APPLE)
    qt_generate_deploy_app_script(
        TARGET meetdesk
        OUTPUT_SCRIPT deploy_script
        NO_TRANSLATIONS
    )
    install(SCRIPT ${deploy_script})
endif()
