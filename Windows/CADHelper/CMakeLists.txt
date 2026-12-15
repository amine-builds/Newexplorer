# nx-cad.exe, the STEP and IGES reader for the PC app's 3D view (build 64), and (build 66) its OpenSCAD reader. It links Open CASCADE statically,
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
# Build 66: Manifold and Clipper2, the iPhone app's fast mesh kernel for OpenSCAD previews and STL. They are
# fetched into Vendor/ by Scripts/prepare_manifold.sh, at the same versions as the iPhone app.
set(VENDOR "${CMAKE_CURRENT_SOURCE_DIR}/../../Vendor")
set(MANIFOLD_SOURCES
  "${VENDOR}/manifold/src/boolean3.cpp"
  "${VENDOR}/manifold/src/boolean_result.cpp"
  "${VENDOR}/manifold/src/constructors.cpp"
  "${VENDOR}/manifold/src/cross_section/cross_section.cpp"
  "${VENDOR}/manifold/src/csg_tree.cpp"
  "${VENDOR}/manifold/src/edge_op.cpp"
  "${VENDOR}/manifold/src/face_op.cpp"
  "${VENDOR}/manifold/src/impl.cpp"
  "${VENDOR}/manifold/src/manifold.cpp"
  "${VENDOR}/manifold/src/polygon.cpp"
  "${VENDOR}/manifold/src/properties.cpp"
  "${VENDOR}/manifold/src/quickhull.cpp"
  "${VENDOR}/manifold/src/sdf.cpp"
  "${VENDOR}/manifold/src/smoothing.cpp"
  "${VENDOR}/manifold/src/sort.cpp"
  "${VENDOR}/manifold/src/subdivision.cpp"
  "${VENDOR}/Clipper2/CPP/Clipper2Lib/src/clipper.engine.cpp"
  "${VENDOR}/Clipper2/CPP/Clipper2Lib/src/clipper.offset.cpp"
  "${VENDOR}/Clipper2/CPP/Clipper2Lib/src/clipper.rectclip.cpp")
foreach(f ${MANIFOLD_SOURCES})
  if(NOT EXISTS "${f}")
    message(FATAL_ERROR "Missing ${f}: run Scripts/prepare_manifold.sh first.")
  endif()
endforeach()
add_library(nxmanifold STATIC ${MANIFOLD_SOURCES})
target_include_directories(nxmanifold PUBLIC "${VENDOR}/manifold/include" "${VENDOR}/Clipper2/CPP/Clipper2Lib/include"
  PRIVATE "${VENDOR}/manifold/src")
target_compile_definitions(nxmanifold PUBLIC MANIFOLD_CROSS_SECTION MANIFOLD_PAR=-1)
if(MSVC)
  target_compile_options(nxmanifold PRIVATE /EHsc /utf-8 /bigobj /W0)
endif()

add_executable(nx-cad main.cpp scad.cpp scad_text.cpp "${APP}/CADMesh.cpp" "${APP}/SCADShape.cpp" "${APP}/SCADManifold.cpp")
target_include_directories(nx-cad PRIVATE "${APP}" ${OpenCASCADE_INCLUDE_DIR})
target_compile_definitions(nx-cad PRIVATE OCCT_STATIC_BUILD HAVE_NO_DLL)
if(MSVC)
  target_compile_options(nx-cad PRIVATE /EHsc /utf-8 /bigobj)
  # OpenSCAD scripts can nest deeply (the reader allows 80 levels of calls), so the main thread gets 64 MB.
  target_link_options(nx-cad PRIVATE /STACK:67108864)
endif()
target_link_libraries(nx-cad PRIVATE nxmanifold TKDESTEP TKDEIGES TKXSBase TKMesh TKPrim TKXCAF TKLCAF TKCAF TKBool TKBO
  TKShHealing TKTopAlgo TKGeomAlgo TKBRep TKG3d TKG2d TKGeomBase TKMath TKernel)
if(WIN32)
  target_link_libraries(nx-cad PRIVATE ws2_32 advapi32 user32 gdi32)
endif()
