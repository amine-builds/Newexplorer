// nx-cad.exe: reads a STEP or IGES file for the PC app's 3D view (build 64), using the iPhone app's own
// reader (App/CADMesh.cpp) and Open CASCADE. The engine runs it as a separate process, so a file that makes
// Open CASCADE crash or run forever can't stop the engine.
//
//   nx-cad.exe <0 for STEP | 1 for IGES> <file> <answer file> [most triangles]
//   nx-cad.exe --self-test <folder>     writes a box as STEP and IGES and reads both back, and (build 65) a
//                                       two-part assembly as asm.step, read back with its part names (used by CI)
//   nx-cad.exe --scad ...               (build 66) OpenSCAD files: preview, export, save the Customizer's values,
//                                       and --scad-self-test <folder>; see scad.h
//
// The answer file (little-endian): "NXC2", i32 status (as CADMesh.h), u32 triangle floats, u32 line floats,
// u32 span count, u32 part count, spans (i32 part, i32 color or -1, i32 is-line, u32 first float, u32 float
// count), parts (i32 parent or -1, u32 name length, the name in UTF-8 padded with zeros to 4 bytes), then the
// triangle floats and the line floats. The exit code is the status too. (Build 65 added the parts, for the
// 3D view's parts list.)

#include "CADMesh.h"
#include "scad.h"

#include <BRepPrimAPI_MakeBox.hxx>
#include <STEPCAFControl_Writer.hxx>
#include <TDataStd_Name.hxx>
#include <TDocStd_Document.hxx>
#include <XCAFApp_Application.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <gp_Trsf.hxx>
#include <IGESControl_Controller.hxx>
#include <IGESControl_Writer.hxx>
#include <OSD_OpenFile.hxx>
#include <STEPControl_Writer.hxx>
#include <TCollection_AsciiString.hxx>
#include <TCollection_ExtendedString.hxx>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

// Build 64 fix: UTF-8 names go through Open CASCADE's own helpers. Its headers bring in windows.h with
// NONLS set, which leaves out CP_UTF8 and Windows' own UTF-8 conversions, so those didn't build.
#ifdef _WIN32
static std::string utf8(const wchar_t *w) { return TCollection_AsciiString(w).ToCString(); }
#endif
static FILE *openOut(const std::string &path) { return OSD_OpenFile(TCollection_ExtendedString(path.c_str(), Standard_True), "wb"); }

static void put32(FILE *f, uint32_t v) {
    unsigned char b[4] = {static_cast<unsigned char>(v), static_cast<unsigned char>(v >> 8),
                          static_cast<unsigned char>(v >> 16), static_cast<unsigned char>(v >> 24)};
    std::fwrite(b, 1, 4, f);
}

static void putFloats(FILE *f, const float *p, long n) {
    for (long i = 0; i < n; ++i) {
        uint32_t v;
        std::memcpy(&v, &p[i], 4);
        put32(f, v);
    }
}

int writeAnswer(const std::string &out, const CADMesh *m) {
    int status = m ? m->status : 4;
    FILE *f = openOut(out);
    if (!f) return 1;
    std::fwrite("NXC2", 1, 4, f);
    put32(f, static_cast<uint32_t>(status));
    if (!m || status != 0) {
        put32(f, 0); put32(f, 0); put32(f, 0); put32(f, 0);
        std::fclose(f);
        return status;
    }
    int spans = CADSpanCount(m);
    int parts = CADPartCount(m);
    put32(f, static_cast<uint32_t>(m->triangleFloats));
    put32(f, static_cast<uint32_t>(m->lineFloats));
    put32(f, static_cast<uint32_t>(spans));
    put32(f, static_cast<uint32_t>(parts));
    for (int i = 0; i < spans; ++i) {
        CADSpan s = CADSpanAt(m, i);
        put32(f, static_cast<uint32_t>(s.part));
        put32(f, static_cast<uint32_t>(s.color));
        put32(f, static_cast<uint32_t>(s.isLine));
        put32(f, static_cast<uint32_t>(s.start));
        put32(f, static_cast<uint32_t>(s.count));
    }
    for (int i = 0; i < parts; ++i) {
        const char *name = CADPartName(m, i);
        uint32_t len = name ? static_cast<uint32_t>(std::strlen(name)) : 0;
        put32(f, static_cast<uint32_t>(CADPartParent(m, i)));
        put32(f, len);
        if (len) std::fwrite(name, 1, len, f);
        static const char zeros[4] = {0, 0, 0, 0};
        if (len % 4) std::fwrite(zeros, 1, 4 - len % 4, f);
    }
    putFloats(f, m->triangles, m->triangleFloats);
    putFloats(f, m->lines, m->lineFloats);
    bool ok = std::ferror(f) == 0;
    ok = std::fclose(f) == 0 && ok;
    return ok ? 0 : 1;
}

static int read(const std::string &format, const std::string &in, const std::string &out, long most) {
    CADMesh *m = CADMeshRead(in.c_str(), format == "1" ? 1 : 0, most, nullptr);
    int code = writeAnswer(out, m);
    CADMeshFree(m);
    return code;
}

// A 10 x 20 x 30 mm box, written with Open CASCADE's own writers and read back: 6 faces, 12 triangles.
static int selfTest(const std::string &dir) {
    TopoDS_Shape box = BRepPrimAPI_MakeBox(10.0, 20.0, 30.0).Shape();
    std::string step = dir + "/box.step", iges = dir + "/box.igs";
    STEPControl_Writer sw;
    if (sw.Transfer(box, STEPControl_AsIs) != IFSelect_RetDone || sw.Write(step.c_str()) != IFSelect_RetDone) {
        std::puts("self-test: STEP writer failed");
        return 10;
    }
    IGESControl_Controller::Init();
    IGESControl_Writer iw("MM", 1);
    iw.AddShape(box);
    iw.ComputeModel();
    if (!iw.Write(iges.c_str())) {
        std::puts("self-test: IGES writer failed");
        return 11;
    }
    const char *names[2] = {"STEP", "IGES"};
    std::string files[2] = {step, iges};
    for (int k = 0; k < 2; ++k) {
        CADMesh *m = CADMeshRead(files[k].c_str(), k, 1000000, nullptr);
        long tris = m ? m->triangleFloats / 9 : -1;
        int status = m ? m->status : -1;
        float maxZ = 0;
        for (long i = 2; m && i < m->triangleFloats; i += 3) maxZ = m->triangles[i] > maxZ ? m->triangles[i] : maxZ;
        std::printf("self-test %s: status %d, %ld triangles, height %.2f mm\n", names[k], status, tris, maxZ);
        CADMeshFree(m);
        if (status != 0 || tris != 12 || maxZ < 29.99f || maxZ > 30.01f) return 12 + k;
    }
    // Build 65: an assembly with two named parts, so the 3D view's parts list can be checked.
    std::string asmPath = dir + "/asm.step";
    {
        Handle(XCAFApp_Application) app = XCAFApp_Application::GetApplication();
        Handle(TDocStd_Document) doc;
        app->NewDocument("MDTV-XCAF", doc);
        Handle(XCAFDoc_ShapeTool) shapes = XCAFDoc_DocumentTool::ShapeTool(doc->Main());
        TDF_Label assembly = shapes->NewShape();
        TDataStd_Name::Set(assembly, "Bracket assembly");
        TDF_Label plate = shapes->AddShape(BRepPrimAPI_MakeBox(40.0, 30.0, 6.0).Shape(), Standard_False);
        TDataStd_Name::Set(plate, "Base plate");
        TDF_Label pin = shapes->AddShape(BRepPrimAPI_MakeBox(8.0, 8.0, 24.0).Shape(), Standard_False);
        TDataStd_Name::Set(pin, "Pin");
        gp_Trsf up;
        up.SetTranslation(gp_Vec(16.0, 11.0, 6.0));
        shapes->AddComponent(assembly, plate, TopLoc_Location());
        shapes->AddComponent(assembly, pin, TopLoc_Location(up));
        shapes->UpdateAssemblies();
        STEPCAFControl_Writer aw;
        aw.SetNameMode(Standard_True);
        if (!aw.Transfer(doc, STEPControl_AsIs) || aw.Write(asmPath.c_str()) != IFSelect_RetDone) {
            std::puts("self-test: assembly writer failed");
            return 14;
        }
    }
    CADMesh *a = CADMeshRead(asmPath.c_str(), 0, 1000000, nullptr);
    int parts = a ? CADPartCount(a) : -1;
    bool named = parts == 3 && std::strcmp(CADPartName(a, 1), "Base plate") == 0 && std::strcmp(CADPartName(a, 2), "Pin") == 0 &&
                 CADPartParent(a, 1) == 0 && CADPartParent(a, 2) == 0;
    std::printf("self-test assembly: status %d, %d parts, %ld triangles\n", a ? a->status : -1, parts, a ? a->triangleFloats / 9 : -1);
    for (int i = 0; parts > 0 && i < parts; ++i) std::printf("  part %d: \"%s\" under %d\n", i, CADPartName(a, i), CADPartParent(a, i));
    bool ok = a && a->status == 0 && a->triangleFloats / 9 == 24 && named;
    CADMeshFree(a);
    if (!ok) return 15;
    std::puts("self-test: OK");
    return 0;
}

static int run(const std::vector<std::string> &a) {
    if (a.size() == 3 && a[1] == "--self-test") return selfTest(a[2]);
    // Build 66: OpenSCAD files.
    if (a.size() == 3 && a[1] == "--scad-self-test") return scadSelfTest(a[2]);
    if (a.size() >= 5 && a[1] == "--scad") {
        long most = a.size() > 6 ? std::strtol(a[6].c_str(), nullptr, 10) : 6000000;
        if (most <= 0) most = 6000000;
        return scadPreview(a[2], a[3], a[4], a.size() > 5 ? a[5] : "", most);
    }
    if (a.size() >= 6 && a[1] == "--scad-export") return scadExport(a[2], a[3], a[4], a[5], a.size() > 6 ? a[6] : "");
    if (a.size() == 6 && a[1] == "--scad-save") return scadSave(a[2], a[3], a[4], a[5]);
    if (a.size() < 4) {
        std::puts("nx-cad.exe <0 STEP | 1 IGES> <file> <answer file> [most triangles]");
        return 1;
    }
    long most = a.size() > 4 ? std::strtol(a[4].c_str(), nullptr, 10) : 6000000;
    if (most <= 0) most = 6000000;
    return read(a[1], a[2], a[3], most);
}

#ifdef _WIN32
#include <windows.h> // SetErrorMode (not part of what NONLS leaves out)
int wmain(int argc, wchar_t **argv) {
    // Windows shows no error boxes for this background reader.
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
    std::vector<std::string> a;
    for (int i = 0; i < argc; ++i) a.push_back(utf8(argv[i]));
    return run(a);
}
#else
int main(int argc, char **argv) { return run(std::vector<std::string>(argv, argv + argc)); }
#endif
