# macos specific target definitions

find_program(SWIFTC_EXECUTABLE swiftc REQUIRED)
set(TVSCREEN_BINARY "${CMAKE_BINARY_DIR}/tvscreen")
add_custom_command(
        OUTPUT "${TVSCREEN_BINARY}"
        COMMAND "${CMAKE_COMMAND}" -E env "TMPDIR=/tmp"
                "${SWIFTC_EXECUTABLE}" -O
                -module-cache-path "${CMAKE_BINARY_DIR}/swift-module-cache"
                -import-objc-header "${PROJECT_SOURCE_DIR}/tools/tvscreen/CGVirtualDisplay.h"
                "${PROJECT_SOURCE_DIR}/tools/tvscreen/main.swift"
                -framework AppKit
                -framework CoreGraphics
                -o "${TVSCREEN_BINARY}"
        DEPENDS
                "${PROJECT_SOURCE_DIR}/tools/tvscreen/CGVirtualDisplay.h"
                "${PROJECT_SOURCE_DIR}/tools/tvscreen/main.swift"
        COMMENT "Compiling standalone tvscreen CLI"
        VERBATIM)
add_custom_target(tvscreen_cli ALL DEPENDS "${TVSCREEN_BINARY}")

if (SUNSHINE_BUILD_HOMEBREW)
    target_link_options(sunshine PRIVATE LINKER:-sectcreate,__TEXT,__info_plist,${APPLE_PLIST_FILE})
else()
    # .app build
    set_target_properties(sunshine PROPERTIES
            OUTPUT_NAME "${CMAKE_PROJECT_NAME}"
            MACOSX_BUNDLE_BUNDLE_NAME "${CMAKE_PROJECT_NAME}"
            MACOSX_BUNDLE_GUI_IDENTIFIER "${PROJECT_FQDN}"
            MACOSX_BUNDLE_INFO_PLIST "${APPLE_PLIST_FILE}"
            MACOSX_BUNDLE_ICON_FILE "sunshine.icns"
            MACOSX_BUNDLE_SHORT_VERSION_STRING "${PROJECT_VERSION}"
            MACOSX_BUNDLE_BUNDLE_VERSION "${PROJECT_VERSION}")

    # Stage resources after Vite finishes, including on builds that do not relink Sunshine.
    set(_bundle_resources_dir "$<TARGET_BUNDLE_CONTENT_DIR:sunshine>/Resources")
    add_custom_target(sunshine_bundle_resources
            COMMENT "Copying bundle resources to build tree"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${_bundle_resources_dir}"
            COMMAND "${CMAKE_COMMAND}" -E copy_directory "${CMAKE_BINARY_DIR}/assets" "${_bundle_resources_dir}/assets"
            COMMAND "${CMAKE_COMMAND}" -E copy_if_different
                    "${PROJECT_SOURCE_DIR}/src_assets/macos/build/sunshine.icns"
                    "${_bundle_resources_dir}/sunshine.icns"
            COMMAND "${CMAKE_COMMAND}" -E copy_if_different
                    "${TVSCREEN_BINARY}"
                    "${_bundle_resources_dir}/tvscreen"
            VERBATIM)
    add_dependencies(sunshine_bundle_resources web-ui tvscreen_cli)
    add_dependencies(sunshine sunshine_bundle_resources)
endif()

# Tell linker to dynamically load these symbols at runtime, in case they're unavailable:
target_link_options(sunshine PRIVATE -Wl,-U,_CGPreflightScreenCaptureAccess -Wl,-U,_CGRequestScreenCaptureAccess)
