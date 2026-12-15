// Build 66: OpenSCAD files in the PC app, through nx-cad.exe. scad.cpp is a C++ port of the iPhone app's
// OpenSCAD reader (App/SCAD.swift: Customizer, lexer, parser and evaluator), drawing with the same geometry
// code as the iPhone (App/SCADManifold.cpp for the view and STL, App/SCADShape.cpp for STEP).

#ifndef NX_SCAD_H
#define NX_SCAD_H

#include <string>
#include <utility>
#include <vector>

struct CADMesh;

// main.cpp: writes an NXC2 answer (see main.cpp's header comment).
int writeAnswer(const std::string &out, const CADMesh *m);

// nx-cad.exe --scad <file> <answer> <info.json> [set.json] [most triangles]
//   The 3D view: the model as NXC2, and info.json = {"params": [...], "console": [...], "error": "..."}.
int scadPreview(const std::string &file, const std::string &answer, const std::string &info,
                const std::string &setFile, long most);

// nx-cad.exe --scad-export <file> <step | stl> <out file> <info.json> [set.json]
int scadExport(const std::string &file, const std::string &format, const std::string &out,
               const std::string &info, const std::string &setFile);

// nx-cad.exe --scad-save <file> <set.json> <out file> <info.json>
//   Writes the file's text with the Customizer values in set.json put in place of the defaults.
int scadSave(const std::string &file, const std::string &setFile, const std::string &out, const std::string &info);

// nx-cad.exe --scad-self-test <folder>: runs a few OpenSCAD scripts (used by CI).
int scadSelfTest(const std::string &dir);

// scad_text.cpp: glyph outlines for text(), in mm with the baseline at y = 0. Windows only (GDI); elsewhere
// it returns false and text() draws nothing.
typedef std::vector<std::vector<std::pair<double, double>>> SCADRings;
bool scadTextOutline(const std::string &text, double size, const std::string &fontSpec, double spacing, SCADRings &rings);

#endif
