// nx-cad.exe: reads a STEP or IGES file for the PC app's 3D view (build 64), using the iPhone app's own
// reader (App/CADMesh.cpp) and Open CASCADE. The engine runs it as a separate process, so a file that makes
// Open CASCADE crash or run forever can't stop the engine.
//
//   nx-cad.exe <0 for STEP | 1 for IGES> <file> <answer file> [most triangles]
//   nx-cad.exe --self-test <folder>     writes a box as STEP and IGES and reads both back (used by CI)
//
// The answer file (little-endian): "NXC1", i32 status (as CADMesh.h), u32 triangle floats, u32 line floats,
// u32 span count, spans (i32 part, i32 color or -1, i32 is-line, u32 first float, u32 float count), then the
// triangle floats and the line floats. The exit code is the status too.

#include "CADMesh.h"

#include <BRepPrimAPI_MakeBox.hxx>
#include <IGESControl_Controller.hxx>
#include <IGESControl_Writer.hxx>
#include <STEPControl_Writer.hxx>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#ifdef _WIN32
#include <windows.h>
static std::string utf8(const wchar_t *w) {
    int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, nullptr, 0, nullptr, nullptr);
    std::string s(n > 0 ? n - 1 : 0, '\0');
    if (n > 1) WideCharToMultiByte(CP_UTF8, 0, w, -1, s.data(), n, nullptr, nullptr);
    return s;
}
static FILE *openOut(const std::string &path) {
    int n = MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, nullptr, 0);
    std::wstring w(n > 0 ? n - 1 : 0, L'\0');
    if (n > 1) MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, w.data(), n);
    return _wfopen(w.c_str(), L"wb");
}
#else
static FILE *openOut(const std::string &path) { return std::fopen(path.c_str(), "wb"); }
#endif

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

static int writeAnswer(const std::string &out, const CADMesh *m) {
    int status = m ? m->status : 4;
    FILE *f = openOut(out);
    if (!f) return 1;
    std::fwrite("NXC1", 1, 4, f);
    put32(f, static_cast<uint32_t>(status));
    if (!m || status != 0) {
        put32(f, 0); put32(f, 0); put32(f, 0);
        std::fclose(f);
        return status;
    }
    int spans = CADSpanCount(m);
    put32(f, static_cast<uint32_t>(m->triangleFloats));
    put32(f, static_cast<uint32_t>(m->lineFloats));
    put32(f, static_cast<uint32_t>(spans));
    for (int i = 0; i < spans; ++i) {
        CADSpan s = CADSpanAt(m, i);
        put32(f, static_cast<uint32_t>(s.part));
        put32(f, static_cast<uint32_t>(s.color));
        put32(f, static_cast<uint32_t>(s.isLine));
        put32(f, static_cast<uint32_t>(s.start));
        put32(f, static_cast<uint32_t>(s.count));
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
    std::puts("self-test: OK");
    return 0;
}

static int run(const std::vector<std::string> &a) {
    if (a.size() == 3 && a[1] == "--self-test") return selfTest(a[2]);
    if (a.size() < 4) {
        std::puts("nx-cad.exe <0 STEP | 1 IGES> <file> <answer file> [most triangles]");
        return 1;
    }
    long most = a.size() > 4 ? std::strtol(a[4].c_str(), nullptr, 10) : 6000000;
    if (most <= 0) most = 6000000;
    return read(a[1], a[2], a[3], most);
}

#ifdef _WIN32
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
