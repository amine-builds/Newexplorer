# nx-cad.exe, the STEP and IGES reader for the PC app's 3D view (build 64). It links Open CASCADE statically,
# from Vendor/occt-windows (built by Scripts/build_occt_windows.ps1), and the C runtime statically too, so it
# needs nothing else installed on the PC.
cmake_minimum_required(VERSION 3.20)
cmake_policy(SET CMP0091 NEW)
project(nxcad CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded")

set(OCCT_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../Vendor/occt-windows" CACHE PATH "Open CASCADE install folder")
find_package(OpenCASCADE REQUIRED CONFIG PATHS "${OCCT_DIR}" "${OCCT_DIR}/cmake" NO_DEFAULT_PATH)

set(APP "${CMAKE_CURRENT_SOURCE_DIR}/../../App")
add_executable(nx-cad main.cpp "${APP}/CADMesh.cpp")
target_include_directories(nx-cad PRIVATE "${APP}" ${OpenCASCADE_INCLUDE_DIR})
target_compile_definitions(nx-cad PRIVATE OCCT_STATIC_BUILD HAVE_NO_DLL)
if(MSVC)
  target_compile_options(nx-cad PRIVATE /EHsc /utf-8 /bigobj)
endif()
target_link_libraries(nx-cad PRIVATE TKDESTEP TKDEIGES TKMesh TKPrim TKXCAF TKLCAF TKCAF TKTopAlgo TKBRep TKG3d TKG2d TKGeomBase TKMath TKernel)
if(WIN32)
  target_link_libraries(nx-cad PRIVATE ws2_32 advapi32 user32)
endif()
