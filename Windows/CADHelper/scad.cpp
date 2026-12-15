// Build 66: a C++ port of the iPhone app's OpenSCAD reader (App/SCAD.swift), for nx-cad.exe. It keeps the
// iPhone's behaviour and wording: the same Customizer rules, language, built-in modules and functions, limits,
// and error messages. See scad.h for the commands.
//
// Differences from the iPhone, because the PC app has no CoreText or Swift file readers:
// - text() uses the fonts installed on Windows (GDI outlines, scad_text.cpp).
// - import() reads STL, STEP and IGES; 3MF isn't read here.
// - Strings count and index characters as Unicode code points.

#include "scad.h"

#include "CADMesh.h"
#include "SCADManifold.h"
#include "SCADShape.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <set>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

namespace fs = std::filesystem;

namespace {

const double kPi = 3.14159265358979323846;
const size_t kMaxSourceBytes = 10 * 1024 * 1024;

struct Err {
    std::string msg;
};
[[noreturn]] void fail(const std::string &m) { throw Err{m}; }

/* ---------- UTF-8 ---------- */

std::vector<uint32_t> codePoints(const std::string &s) {
    std::vector<uint32_t> out;
    size_t i = 0, n = s.size();
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        uint32_t cp;
        int len;
        if (c < 0x80) { cp = c; len = 1; }
        else if ((c >> 5) == 6) { cp = c & 0x1F; len = 2; }
        else if ((c >> 4) == 14) { cp = c & 0x0F; len = 3; }
        else if ((c >> 3) == 30) { cp = c & 0x07; len = 4; }
        else { out.push_back(0xFFFD); ++i; continue; }
        if (i + len > n) { out.push_back(0xFFFD); break; }
        for (int k = 1; k < len; ++k) cp = (cp << 6) | (static_cast<unsigned char>(s[i + k]) & 0x3F);
        out.push_back(cp);
        i += len;
    }
    return out;
}

void appendUTF8(std::string &s, uint32_t cp) {
    if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) cp = 0xFFFD;
    if (cp < 0x80) s += static_cast<char>(cp);
    else if (cp < 0x800) { s += static_cast<char>(0xC0 | (cp >> 6)); s += static_cast<char>(0x80 | (cp & 0x3F)); }
    else if (cp < 0x10000) {
        s += static_cast<char>(0xE0 | (cp >> 12)); s += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
        s += static_cast<char>(0x80 | (cp & 0x3F));
    } else {
        s += static_cast<char>(0xF0 | (cp >> 18)); s += static_cast<char>(0x80 | ((cp >> 12) & 0x3F));
        s += static_cast<char>(0x80 | ((cp >> 6) & 0x3F)); s += static_cast<char>(0x80 | (cp & 0x3F));
    }
}

std::string fromCodePoints(const std::vector<uint32_t> &cps, size_t a, size_t b) {
    std::string s;
    for (size_t i = a; i < b && i < cps.size(); ++i) appendUTF8(s, cps[i]);
    return s;
}

bool isWS(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\v' || c == '\f'; }

std::string trim(const std::string &s) {
    size_t a = 0, b = s.size();
    while (a < b && isWS(s[a])) ++a;
    while (b > a && isWS(s[b - 1])) --b;
    return s.substr(a, b - a);
}

std::string trimSpaces(const std::string &s) {
    size_t a = 0, b = s.size();
    while (a < b && (s[a] == ' ' || s[a] == '\t')) ++a;
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t')) --b;
    return s.substr(a, b - a);
}

bool startsWith(const std::string &s, const std::string &p) { return s.compare(0, p.size(), p) == 0; }
bool endsWith(const std::string &s, const std::string &p) {
    return s.size() >= p.size() && s.compare(s.size() - p.size(), p.size(), p) == 0;
}

std::string lower(std::string s) {
    for (char &c : s) if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    return s;
}

// Swift's Double(String): the whole text must be a number.
bool parseDouble(const std::string &s, double &out) {
    if (s.empty() || isWS(s[0])) return false;
    const char *b = s.c_str();
    char *e = nullptr;
    double v = std::strtod(b, &e);
    if (e == b || *e != '\0') return false;
    out = v;
    return true;
}

/* ---------- Values ---------- */

struct Value;
using List = std::vector<Value>;

struct Value {
    enum T : uint8_t { Undef, Bool, Num, Str, Lst, Rng } t = Undef;
    bool b = false;
    double n = 0, step = 0, end = 0;
    std::string s;
    std::shared_ptr<const List> l;

    static Value undef() { return Value(); }
    static Value boolean(bool v) { Value x; x.t = Bool; x.b = v; return x; }
    static Value num(double v) { Value x; x.t = Num; x.n = v; return x; }
    static Value str(std::string v) { Value x; x.t = Str; x.s = std::move(v); return x; }
    static Value list(List v) { Value x; x.t = Lst; x.l = std::make_shared<const List>(std::move(v)); return x; }
    static Value range(double a, double st, double e) { Value x; x.t = Rng; x.n = a; x.step = st; x.end = e; return x; }

    const List &items() const {
        static const List empty;
        return l ? *l : empty;
    }
    bool isUndef() const { return t == Undef; }
    bool isTruthy() const {
        switch (t) {
        case Undef: return false;
        case Bool: return b;
        case Num: return n != 0 && !std::isnan(n);
        case Str: return !s.empty();
        case Lst: return !items().empty();
        case Rng: return true;
        }
        return false;
    }
    // numberValue: finite numbers only.
    bool number(double &out) const {
        if (t == Num && std::isfinite(n)) { out = n; return true; }
        return false;
    }
    bool hasNumber() const { return t == Num && std::isfinite(n); }
};

bool operator==(const Value &a, const Value &b) {
    if (a.t != b.t) return false;
    switch (a.t) {
    case Value::Undef: return true;
    case Value::Bool: return a.b == b.b;
    case Value::Num: return a.n == b.n;
    case Value::Str: return a.s == b.s;
    case Value::Rng: return a.n == b.n && a.step == b.step && a.end == b.end;
    case Value::Lst: {
        const List &x = a.items(), &y = b.items();
        if (x.size() != y.size()) return false;
        for (size_t i = 0; i < x.size(); ++i) if (!(x[i] == y[i])) return false;
        return true;
    }
    }
    return false;
}
bool operator!=(const Value &a, const Value &b) { return !(a == b); }

std::string numberDisplay(double n) {
    if (!std::isfinite(n)) return "undef";
    if (n == std::round(n) && std::fabs(n) < 1e15) return std::to_string(static_cast<long long>(n));
    char buf[64];
    std::snprintf(buf, sizeof buf, "%g", n);
    return buf;
}

std::string display(const Value &v) {
    switch (v.t) {
    case Value::Undef: return "undef";
    case Value::Bool: return v.b ? "true" : "false";
    case Value::Num: return numberDisplay(v.n);
    case Value::Str: return v.s;
    case Value::Lst: {
        std::string out = "[";
        const List &it = v.items();
        for (size_t i = 0; i < it.size(); ++i) { if (i) out += ", "; out += display(it[i]); }
        return out + "]";
    }
    case Value::Rng: return "[" + numberDisplay(v.n) + ":" + numberDisplay(v.step) + ":" + numberDisplay(v.end) + "]";
    }
    return "undef";
}

std::string literalSource(const Value &v) {
    if (v.t == Value::Str) {
        std::string o = "\"";
        for (char c : v.s) {
            if (c == '\\') o += "\\\\";
            else if (c == '"') o += "\\\"";
            else if (c == '\n') o += "\\n";
            else if (c == '\t') o += "\\t";
            else o += c;
        }
        return o + "\"";
    }
    if (v.t == Value::Lst) {
        std::string out = "[";
        const List &it = v.items();
        for (size_t i = 0; i < it.size(); ++i) { if (i) out += ", "; out += literalSource(it[i]); }
        return out + "]";
    }
    return display(v);
}

/* ---------- JSON (the answer files, and the Customizer values the engine sends) ---------- */

std::string jsonString(const std::string &s) {
    std::string o = "\"";
    for (unsigned char c : s) {
        switch (c) {
        case '"': o += "\\\""; break;
        case '\\': o += "\\\\"; break;
        case '\n': o += "\\n"; break;
        case '\r': o += "\\r"; break;
        case '\t': o += "\\t"; break;
        default:
            if (c < 0x20) { char b[8]; std::snprintf(b, sizeof b, "\\u%04x", c); o += b; }
            else o += static_cast<char>(c);
        }
    }
    return o + "\"";
}

std::string jsonNumber(double n) {
    if (!std::isfinite(n)) return "null";
    if (n == std::round(n) && std::fabs(n) < 1e15) return std::to_string(static_cast<long long>(n));
    char buf[64];
    std::snprintf(buf, sizeof buf, "%.17g", n);
    return buf;
}

std::string jsonValue(const Value &v) {
    switch (v.t) {
    case Value::Bool: return v.b ? "true" : "false";
    case Value::Num: return jsonNumber(v.n);
    case Value::Str: return jsonString(v.s);
    case Value::Lst: {
        std::string o = "[";
        bool first = true;
        for (const Value &x : v.items()) {
            if (x.t == Value::Undef || x.t == Value::Rng) continue;
            if (!first) o += ",";
            first = false;
            o += jsonValue(x);
        }
        return o + "]";
    }
    default: return "null";
    }
}

struct JsonReader {
    const std::string &s;
    size_t i = 0;
    explicit JsonReader(const std::string &src) : s(src) {}
    void ws() { while (i < s.size() && isWS(s[i])) ++i; }
    bool eat(char c) { ws(); if (i < s.size() && s[i] == c) { ++i; return true; } return false; }
    std::string str() {
        if (!eat('"')) fail("bad json");
        std::string o;
        while (i < s.size()) {
            char c = s[i++];
            if (c == '"') return o;
            if (c == '\\' && i < s.size()) {
                char e = s[i++];
                switch (e) {
                case 'n': o += '\n'; break;
                case 't': o += '\t'; break;
                case 'r': o += '\r'; break;
                case 'b': o += '\b'; break;
                case 'f': o += '\f'; break;
                case 'u': {
                    if (i + 4 > s.size()) fail("bad json");
                    uint32_t cp = static_cast<uint32_t>(std::strtoul(s.substr(i, 4).c_str(), nullptr, 16));
                    i += 4;
                    if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= s.size() && s[i] == '\\' && s[i + 1] == 'u') {
                        uint32_t lo = static_cast<uint32_t>(std::strtoul(s.substr(i + 2, 4).c_str(), nullptr, 16));
                        if (lo >= 0xDC00 && lo <= 0xDFFF) { cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00); i += 6; }
                    }
                    appendUTF8(o, cp);
                    break;
                }
                default: o += e;
                }
            } else {
                o += c;
            }
        }
        fail("bad json");
    }
    // A JSON value as an OpenSCAD value; null comes back as undef.
    Value value() {
        ws();
        if (i >= s.size()) fail("bad json");
        char c = s[i];
        if (c == '"') return Value::str(str());
        if (c == '[') {
            ++i;
            List out;
            if (eat(']')) return Value::list(out);
            do {
                Value v = value();
                if (!v.isUndef()) out.push_back(v);
            } while (eat(','));
            if (!eat(']')) fail("bad json");
            return Value::list(out);
        }
        if (s.compare(i, 4, "true") == 0) { i += 4; return Value::boolean(true); }
        if (s.compare(i, 5, "false") == 0) { i += 5; return Value::boolean(false); }
        if (s.compare(i, 4, "null") == 0) { i += 4; return Value(); }
        const char *b = s.c_str() + i;
        char *e = nullptr;
        double d = std::strtod(b, &e);
        if (e == b) fail("bad json");
        i += static_cast<size_t>(e - b);
        return std::isfinite(d) ? Value::num(d) : Value();
    }
};

std::string readFile(const std::string &path, size_t limit) {
    std::ifstream f(fs::u8path(path), std::ios::binary);
    if (!f) fail("This file can't be opened.");
    std::string data((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    if (data.size() > limit) fail("This OpenSCAD file is too large to open (over 10 MB).");
    return data;
}

// PlainTextFile.load: UTF-8 (with or without a BOM), or UTF-16 with a BOM.
std::string loadText(const std::string &path) {
    std::string d = readFile(path, kMaxSourceBytes);
    if (d.size() >= 3 && static_cast<unsigned char>(d[0]) == 0xEF && static_cast<unsigned char>(d[1]) == 0xBB &&
        static_cast<unsigned char>(d[2]) == 0xBF)
        return d.substr(3);
    if (d.size() >= 2) {
        unsigned char a = static_cast<unsigned char>(d[0]), b = static_cast<unsigned char>(d[1]);
        bool le = a == 0xFF && b == 0xFE, be = a == 0xFE && b == 0xFF;
        if (le || be) {
            std::string o;
            for (size_t i = 2; i + 1 < d.size(); i += 2) {
                uint32_t u = le ? (static_cast<unsigned char>(d[i]) | (static_cast<unsigned char>(d[i + 1]) << 8))
                                : ((static_cast<unsigned char>(d[i]) << 8) | static_cast<unsigned char>(d[i + 1]));
                if (u >= 0xD800 && u <= 0xDBFF && i + 3 < d.size()) {
                    uint32_t lo = le ? (static_cast<unsigned char>(d[i + 2]) | (static_cast<unsigned char>(d[i + 3]) << 8))
                                     : ((static_cast<unsigned char>(d[i + 2]) << 8) | static_cast<unsigned char>(d[i + 3]));
                    if (lo >= 0xDC00 && lo <= 0xDFFF) { u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00); i += 2; }
                }
                appendUTF8(o, u);
            }
            return o;
        }
    }
    return d;
}

std::map<std::string, Value> readOverrides(const std::string &setFile) {
    std::map<std::string, Value> out;
    if (setFile.empty()) return out;
    std::string d = readFile(setFile, kMaxSourceBytes);
    JsonReader r(d);
    if (!r.eat('{')) return out;
    if (r.eat('}')) return out;
    do {
        std::string k = r.str();
        if (!r.eat(':')) fail("bad json");
        Value v = r.value();
        if (!v.isUndef()) out[k] = v;
    } while (r.eat(','));
    return out;
}

/* ---------- Lexer ---------- */

enum TT {
    TIdent, TNumber, TString, TInclude, TUse,
    TLParen, TRParen, TLBracket, TRBracket, TLBrace, TRBrace,
    TComma, TSemi, TColon, TQuestion, TDot, TAssign,
    TPlus, TMinus, TStar, TSlash, TPercent, TCaret, TBang, THash,
    TEq, TNeq, TLt, TLte, TGt, TGte, TAndAnd, TOrOr, TEof
};

struct Tok {
    TT t;
    std::string s;
    double n = 0;
    int line = 1;
};

std::string lineErr(int line, const std::string &what) {
    return "OpenSCAD syntax error on line " + std::to_string(line) + ": " + what;
}

std::vector<Tok> tokenize(const std::string &source) {
    std::vector<uint32_t> c = codePoints(source);
    size_t n = c.size(), i = 0;
    int line = 1;
    std::vector<Tok> out;
    auto peek = [&](size_t off) -> uint32_t { return i + off < n ? c[i + off] : 0; };
    auto isDigit = [](uint32_t x) { return x >= '0' && x <= '9'; };
    auto isAlpha = [](uint32_t x) { return (x >= 'a' && x <= 'z') || (x >= 'A' && x <= 'Z') || x == '_'; };
    auto push = [&](TT t, int l) { Tok k; k.t = t; k.line = l; out.push_back(k); };
    while (i < n) {
        uint32_t ch = c[i];
        if (ch == '\n') { ++line; ++i; continue; }
        if (ch == ' ' || ch == '\t' || ch == '\r') { ++i; continue; }
        if (ch == '/' && peek(1) == '/') {
            i += 2;
            while (i < n && c[i] != '\n') ++i;
            continue;
        }
        if (ch == '/' && peek(1) == '*') {
            int startLine = line;
            i += 2;
            bool closed = false;
            while (i + 1 < n) {
                if (c[i] == '\n') ++line;
                if (c[i] == '*' && c[i + 1] == '/') { i += 2; closed = true; break; }
                ++i;
            }
            if (!closed) fail(lineErr(startLine, "unclosed /* comment."));
            continue;
        }
        int tokLine = line;
        if (ch == '"') {
            ++i;
            std::string str;
            bool closed = false;
            while (i < n) {
                uint32_t sc = c[i];
                if (sc == '\n') ++line;
                if (sc == '"') { ++i; closed = true; break; }
                if (sc == '\\' && i + 1 < n) {
                    uint32_t nx = c[i + 1];
                    if (nx == 'n') { str += '\n'; i += 2; }
                    else if (nx == 't') { str += '\t'; i += 2; }
                    else if (nx == 'r') { str += '\r'; i += 2; }
                    else if (nx == '"') { str += '"'; i += 2; }
                    else if (nx == '\\') { str += '\\'; i += 2; }
                    else if (nx == 'u' && i + 5 < n) {
                        std::string hex = fromCodePoints(c, i + 2, i + 6);
                        char *e = nullptr;
                        unsigned long code = std::strtoul(hex.c_str(), &e, 16);
                        bool ok = e && *e == '\0' && hex.size() == 4 && !(code >= 0xD800 && code <= 0xDFFF);
                        if (ok) { appendUTF8(str, static_cast<uint32_t>(code)); i += 6; }
                        else { appendUTF8(str, nx); i += 2; }
                    } else { appendUTF8(str, nx); i += 2; }
                } else {
                    appendUTF8(str, sc);
                    ++i;
                }
            }
            if (!closed) fail(lineErr(tokLine, "unterminated string literal."));
            Tok k; k.t = TString; k.s = str; k.line = tokLine;
            out.push_back(k);
            continue;
        }
        if (isDigit(ch) || (ch == '.' && isDigit(peek(1)))) {
            size_t start = i;
            bool sawDot = ch == '.';
            ++i;
            while (i < n) {
                uint32_t d = c[i];
                if (isDigit(d)) ++i;
                else if (d == '.' && !sawDot) { sawDot = true; ++i; }
                else if (d == 'e' || d == 'E') {
                    ++i;
                    if (i < n && (c[i] == '+' || c[i] == '-')) ++i;
                    while (i < n && isDigit(c[i])) ++i;
                    break;
                } else break;
            }
            std::string raw = fromCodePoints(c, start, i);
            double v;
            if (!parseDouble(raw, v)) fail(lineErr(tokLine, "invalid number \xE2\x80\x98" + raw + "\xE2\x80\x99."));
            Tok k; k.t = TNumber; k.n = v; k.line = tokLine;
            out.push_back(k);
            continue;
        }
        if (isAlpha(ch) || ch == '$') {
            size_t start = i;
            ++i;
            while (i < n && (isAlpha(c[i]) || isDigit(c[i]))) ++i;
            std::string word = fromCodePoints(c, start, i);
            if (word == "include" || word == "use") {
                size_t j = i;
                while (j < n && (c[j] == ' ' || c[j] == '\t' || c[j] == '\r')) ++j;
                if (j < n && c[j] == '<') {
                    ++j;
                    size_t ps = j;
                    while (j < n && c[j] != '>' && c[j] != '\n') ++j;
                    if (j < n && c[j] == '>') {
                        std::string file = trimSpaces(fromCodePoints(c, ps, j));
                        i = j + 1;
                        while (i < n && (c[i] == ' ' || c[i] == '\t')) ++i;
                        if (i < n && c[i] == ';') ++i;
                        Tok k; k.t = word == "include" ? TInclude : TUse; k.s = file; k.line = tokLine;
                        out.push_back(k);
                        continue;
                    }
                }
            }
            Tok k; k.t = TIdent; k.s = word; k.line = tokLine;
            out.push_back(k);
            continue;
        }
        uint32_t p1 = peek(1);
        if (ch == '=' && p1 == '=') { push(TEq, tokLine); i += 2; continue; }
        if (ch == '!' && p1 == '=') { push(TNeq, tokLine); i += 2; continue; }
        if (ch == '<' && p1 == '=') { push(TLte, tokLine); i += 2; continue; }
        if (ch == '>' && p1 == '=') { push(TGte, tokLine); i += 2; continue; }
        if (ch == '&' && p1 == '&') { push(TAndAnd, tokLine); i += 2; continue; }
        if (ch == '|' && p1 == '|') { push(TOrOr, tokLine); i += 2; continue; }
        ++i;
        switch (ch) {
        case '(': push(TLParen, tokLine); break;
        case ')': push(TRParen, tokLine); break;
        case '[': push(TLBracket, tokLine); break;
        case ']': push(TRBracket, tokLine); break;
        case '{': push(TLBrace, tokLine); break;
        case '}': push(TRBrace, tokLine); break;
        case ',': push(TComma, tokLine); break;
        case ';': push(TSemi, tokLine); break;
        case ':': push(TColon, tokLine); break;
        case '?': push(TQuestion, tokLine); break;
        case '.': push(TDot, tokLine); break;
        case '=': push(TAssign, tokLine); break;
        case '+': push(TPlus, tokLine); break;
        case '-': push(TMinus, tokLine); break;
        case '*': push(TStar, tokLine); break;
        case '/': push(TSlash, tokLine); break;
        case '%': push(TPercent, tokLine); break;
        case '^': push(TCaret, tokLine); break;
        case '!': push(TBang, tokLine); break;
        case '#': push(THash, tokLine); break;
        case '<': push(TLt, tokLine); break;
        case '>': push(TGt, tokLine); break;
        default: {
            std::string s;
            appendUTF8(s, ch);
            fail(lineErr(tokLine, "unexpected character \xE2\x80\x98" + s + "\xE2\x80\x99."));
        }
        }
    }
    Tok e; e.t = TEof; e.line = line;
    out.push_back(e);
    return out;
}

/* ---------- Syntax tree ---------- */

struct Expr;
struct Stmt;
struct ListItem;
using EP = std::shared_ptr<Expr>;
using SP = std::shared_ptr<Stmt>;
using LP = std::shared_ptr<ListItem>;

struct Arg {
    bool named = false;
    std::string name;
    EP e;
};
struct Binding {
    std::string name;
    EP e;
};
struct Param {
    std::string name;
    EP def;
};

enum UnOp { UNeg, UPlus, UNot };
enum BinOp { BAdd, BSub, BMul, BDiv, BMod, BPow, BEq, BNeq, BLt, BLte, BGt, BGte, BAnd, BOr };

struct Expr {
    enum K { Lit, Var, Unary, Binary, Ternary, Index, Member, Range, ListE, Call, Let, Echo, Assert } k = Lit;
    Value lit;
    std::string name;
    int op = 0;
    EP a, b, c; // range: a start, b step (may be null), c end
    std::vector<LP> items;
    std::vector<Arg> args;
    std::vector<Binding> binds;
};

struct ListItem {
    enum K { E, Each, For, CFor, If, Let } k = E;
    EP e;
    std::vector<Binding> b1, b2;
    LP body, elseItem;
};

enum Mod { MDisable = 1, MRoot = 2, MHighlight = 4, MBackground = 8 };

struct Stmt {
    enum K { Empty, Include, Use, Assign, FuncDef, ModDef, Block, If, For, Let, Call } k = Empty;
    std::string name;
    EP e;
    std::vector<Param> params;
    SP body, elseB;
    std::vector<SP> list;
    bool inter = false;
    std::vector<Binding> binds;
    int mods = 0;
    std::vector<Arg> args;
    int line = 0;
};

EP mkExpr(Expr::K k) { auto e = std::make_shared<Expr>(); e->k = k; return e; }
EP lit(const Value &v) { auto e = mkExpr(Expr::Lit); e->lit = v; return e; }
EP bin(int op, EP a, EP b) { auto e = mkExpr(Expr::Binary); e->op = op; e->a = std::move(a); e->b = std::move(b); return e; }

class Parser {
public:
    explicit Parser(std::vector<Tok> t) : toks(std::move(t)) {}

    std::vector<SP> program() {
        std::vector<SP> out;
        while (cur().t != TEof) out.push_back(stmt());
        return out;
    }

    EP onlyExpression() {
        EP e = expr();
        if (cur().t != TEof) fail("Unexpected trailing tokens.");
        return e;
    }

private:
    std::vector<Tok> toks;
    size_t pos = 0;

    const Tok &cur() const { return toks[pos]; }
    int line() const { return toks[pos].line; }
    const Tok &peekTok(size_t off = 1) const {
        static Tok eof{TEof, "", 0, 0};
        return pos + off < toks.size() ? toks[pos + off] : eof;
    }
    TT peekT(size_t off = 1) const { return peekTok(off).t; }
    bool isIdent(const char *w) const { return cur().t == TIdent && cur().s == w; }
    void advance() { if (pos + 1 < toks.size()) ++pos; }
    bool match(TT t) { if (cur().t == t) { advance(); return true; } return false; }
    void expect(TT t, const std::string &what) {
        if (!match(t)) fail(lineErr(line(), "expected " + what + "."));
    }
    std::string expectIdent(const std::string &what) {
        if (cur().t == TIdent) { std::string s = cur().s; advance(); return s; }
        fail(lineErr(line(), "expected " + what + "."));
    }

    static std::string q(const char *s) { return std::string("\xE2\x80\x98") + s + "\xE2\x80\x99"; }

    SP stmt() {
        auto s = std::make_shared<Stmt>();
        if (match(TSemi)) return s;
        if (cur().t == TInclude) { s->k = Stmt::Include; s->name = cur().s; advance(); return s; }
        if (cur().t == TUse) { s->k = Stmt::Use; s->name = cur().s; advance(); return s; }
        if (match(TLBrace)) {
            s->k = Stmt::Block;
            while (cur().t != TRBrace && cur().t != TEof) s->list.push_back(stmt());
            expect(TRBrace, q("}"));
            return s;
        }
        int mods = 0;
        while (true) {
            TT t = cur().t;
            if (t == TStar) { advance(); mods |= MDisable; }
            else if (t == TBang) { advance(); mods |= MRoot; }
            else if (t == THash) { advance(); mods |= MHighlight; }
            else if (t == TPercent) { advance(); mods |= MBackground; }
            t = cur().t;
            if (t != TStar && t != TBang && t != THash && t != TPercent) break;
        }
        if (mods == 0 && cur().t == TIdent) {
            std::string kw = cur().s;
            if (kw == "module") {
                advance();
                s->k = Stmt::ModDef;
                s->name = expectIdent("module name");
                s->params = paramDecls();
                s->body = stmt();
                return s;
            }
            if (kw == "function") {
                advance();
                s->k = Stmt::FuncDef;
                s->name = expectIdent("function name");
                s->params = paramDecls();
                expect(TAssign, q("=") + " in function definition");
                s->e = expr();
                expect(TSemi, q(";") + " after function definition");
                return s;
            }
            if (peekT() == TAssign) {
                advance();
                advance();
                s->k = Stmt::Assign;
                s->name = kw;
                s->e = expr();
                expect(TSemi, q(";") + " after assignment");
                return s;
            }
        }
        if (cur().t == TIdent) {
            std::string kw = cur().s;
            if (kw == "if") {
                advance();
                expect(TLParen, q("(") + " after if");
                s->k = Stmt::If;
                s->e = expr();
                expect(TRParen, q(")") + " after if condition");
                s->body = wrap(mods, stmt());
                if (isIdent("else")) {
                    advance();
                    s->elseB = wrap(mods, stmt());
                }
                return s;
            }
            if (kw == "for" || kw == "intersection_for") {
                advance();
                s->k = Stmt::For;
                s->inter = kw == "intersection_for";
                s->binds = assignmentsInParens();
                s->body = stmt();
                return wrap(mods, s);
            }
            if (kw == "let" || kw == "assign") {
                advance();
                s->k = Stmt::Let;
                s->binds = assignmentsInParens();
                s->body = stmt();
                return wrap(mods, s);
            }
        }
        int callLine = line();
        s->k = Stmt::Call;
        s->mods = mods;
        s->name = expectIdent("module or statement");
        s->args = callArgs();
        s->list = moduleChildren();
        s->line = callLine;
        return s;
    }

    SP wrap(int mods, SP inner) {
        if (!mods) return inner;
        auto s = std::make_shared<Stmt>();
        s->k = Stmt::Call;
        s->mods = mods;
        s->name = "union";
        s->list.push_back(std::move(inner));
        s->line = line();
        return s;
    }

    std::vector<SP> moduleChildren() {
        std::vector<SP> out;
        if (match(TSemi)) return out;
        if (match(TLBrace)) {
            while (cur().t != TRBrace && cur().t != TEof) out.push_back(stmt());
            expect(TRBrace, q("}"));
            return out;
        }
        out.push_back(stmt());
        return out;
    }

    std::vector<Param> paramDecls() {
        expect(TLParen, q("("));
        std::vector<Param> out;
        while (cur().t != TRParen && cur().t != TEof) {
            Param p;
            p.name = expectIdent("parameter name");
            if (match(TAssign)) p.def = expr();
            out.push_back(p);
            if (!match(TComma)) break;
        }
        expect(TRParen, q(")"));
        return out;
    }

    std::vector<Binding> assignmentsInParens() {
        expect(TLParen, q("("));
        std::vector<Binding> out;
        while (cur().t != TRParen && cur().t != TEof) {
            Binding b;
            b.name = expectIdent("variable name");
            expect(TAssign, q("="));
            b.e = expr();
            out.push_back(b);
            if (!match(TComma)) break;
        }
        expect(TRParen, q(")"));
        return out;
    }

    std::vector<Arg> callArgs() {
        expect(TLParen, q("("));
        std::vector<Arg> out;
        while (cur().t != TRParen && cur().t != TEof) {
            Arg a;
            if (cur().t == TIdent && peekT() == TAssign) {
                a.named = true;
                a.name = cur().s;
                advance();
                advance();
            }
            a.e = expr();
            out.push_back(a);
            if (!match(TComma)) break;
        }
        expect(TRParen, q(")"));
        return out;
    }

    bool endsBody() const {
        TT t = cur().t;
        return t == TRParen || t == TComma || t == TSemi || t == TRBracket || t == TEof;
    }

public:
    EP expr() {
        if (isIdent("let") && peekT() == TLParen) {
            advance();
            auto e = mkExpr(Expr::Let);
            e->binds = assignmentsInParens();
            e->a = expr();
            return e;
        }
        if (isIdent("echo") && peekT() == TLParen) {
            advance();
            auto e = mkExpr(Expr::Echo);
            e->args = callArgs();
            if (!endsBody()) e->a = expr();
            return e;
        }
        if (isIdent("assert") && peekT() == TLParen) {
            advance();
            auto e = mkExpr(Expr::Assert);
            e->args = callArgs();
            if (!endsBody()) e->a = expr();
            return e;
        }
        EP cond = orExpr();
        if (match(TQuestion)) {
            auto e = mkExpr(Expr::Ternary);
            e->a = cond;
            e->b = expr();
            expect(TColon, q(":") + " in conditional expression");
            e->c = expr();
            return e;
        }
        return cond;
    }

private:
    EP orExpr() { EP l = andExpr(); while (match(TOrOr)) l = bin(BOr, l, andExpr()); return l; }
    EP andExpr() { EP l = equality(); while (match(TAndAnd)) l = bin(BAnd, l, equality()); return l; }
    EP equality() {
        EP l = comparison();
        while (true) {
            if (match(TEq)) l = bin(BEq, l, comparison());
            else if (match(TNeq)) l = bin(BNeq, l, comparison());
            else break;
        }
        return l;
    }
    EP comparison() {
        EP l = additive();
        while (true) {
            if (match(TLt)) l = bin(BLt, l, additive());
            else if (match(TLte)) l = bin(BLte, l, additive());
            else if (match(TGt)) l = bin(BGt, l, additive());
            else if (match(TGte)) l = bin(BGte, l, additive());
            else break;
        }
        return l;
    }
    EP additive() {
        EP l = multiplicative();
        while (true) {
            if (match(TPlus)) l = bin(BAdd, l, multiplicative());
            else if (match(TMinus)) l = bin(BSub, l, multiplicative());
            else break;
        }
        return l;
    }
    EP multiplicative() {
        EP l = unary();
        while (true) {
            if (match(TStar)) l = bin(BMul, l, unary());
            else if (match(TSlash)) l = bin(BDiv, l, unary());
            else if (match(TPercent)) l = bin(BMod, l, unary());
            else break;
        }
        return l;
    }
    EP unary() {
        int op = -1;
        if (match(TMinus)) op = UNeg;
        else if (match(TPlus)) op = UPlus;
        else if (match(TBang)) op = UNot;
        if (op >= 0) {
            auto e = mkExpr(Expr::Unary);
            e->op = op;
            e->a = unary();
            return e;
        }
        return power();
    }
    EP power() {
        EP base = postfix();
        if (match(TCaret)) return bin(BPow, base, unary());
        return base;
    }
    EP postfix() {
        EP e = primary();
        while (true) {
            if (match(TLBracket)) {
                auto x = mkExpr(Expr::Index);
                x->a = e;
                x->b = expr();
                expect(TRBracket, q("]"));
                e = x;
            } else if (match(TDot)) {
                auto x = mkExpr(Expr::Member);
                x->a = e;
                x->name = expectIdent("member name (.x, .y, .z)");
                e = x;
            } else {
                break;
            }
        }
        return e;
    }
    EP primary() {
        const Tok &t = cur();
        switch (t.t) {
        case TNumber: { double v = t.n; advance(); return lit(Value::num(v)); }
        case TString: { std::string s = t.s; advance(); return lit(Value::str(s)); }
        case TIdent: {
            std::string name = t.s;
            advance();
            if (name == "true") return lit(Value::boolean(true));
            if (name == "false") return lit(Value::boolean(false));
            if (name == "undef") return lit(Value());
            if (cur().t == TLParen) {
                auto e = mkExpr(Expr::Call);
                e->name = name;
                e->args = callArgs();
                return e;
            }
            auto e = mkExpr(Expr::Var);
            e->name = name;
            return e;
        }
        case TLParen: {
            advance();
            EP inner = expr();
            expect(TRParen, q(")"));
            return inner;
        }
        case TLBracket: return bracket();
        default: fail(lineErr(line(), "unexpected token in expression."));
        }
    }
    EP bracket() {
        expect(TLBracket, q("["));
        auto list = mkExpr(Expr::ListE);
        if (match(TRBracket)) return list;
        if (comprehensionStarter(0)) {
            while (cur().t != TRBracket && cur().t != TEof) {
                list->items.push_back(listItem());
                if (!match(TComma)) break;
            }
            expect(TRBracket, q("]"));
            return list;
        }
        EP first = expr();
        if (match(TColon)) {
            EP second = expr();
            auto r = mkExpr(Expr::Range);
            r->a = first;
            if (match(TColon)) {
                r->b = second;
                r->c = expr();
            } else {
                r->c = second;
            }
            expect(TRBracket, q("]") + " after range");
            return r;
        }
        auto it = std::make_shared<ListItem>();
        it->e = first;
        list->items.push_back(it);
        while (match(TComma)) {
            if (cur().t == TRBracket) break;
            list->items.push_back(listItem());
        }
        expect(TRBracket, q("]"));
        return list;
    }
    bool comprehensionStarter(size_t off) const {
        const Tok &t = off == 0 ? cur() : peekTok(off);
        if (t.t != TIdent) return false;
        if (t.s == "each") return true;
        if ((t.s == "for" || t.s == "if" || t.s == "let") && peekT(off + 1) == TLParen) return true;
        return false;
    }
    LP listItem() {
        auto it = std::make_shared<ListItem>();
        if (cur().t == TIdent) {
            std::string kw = cur().s;
            if (kw == "each") {
                advance();
                it->k = ListItem::Each;
                if (comprehensionStarter(0)) {
                    auto l = mkExpr(Expr::ListE);
                    l->items.push_back(listItem());
                    it->e = l;
                } else {
                    it->e = expr();
                }
                return it;
            }
            if (kw == "let" && peekT() == TLParen) {
                advance();
                it->k = ListItem::Let;
                it->b1 = assignmentsInParens();
                it->body = listItem();
                return it;
            }
            if (kw == "if" && peekT() == TLParen) {
                advance();
                expect(TLParen, q("("));
                it->k = ListItem::If;
                it->e = expr();
                expect(TRParen, q(")"));
                it->body = listItem();
                if (isIdent("else")) {
                    advance();
                    it->elseItem = listItem();
                }
                return it;
            }
            if (kw == "for" && peekT() == TLParen) {
                advance();
                expect(TLParen, q("("));
                std::vector<Binding> init;
                while (cur().t != TSemi && cur().t != TRParen && cur().t != TEof) {
                    Binding b;
                    b.name = expectIdent("loop variable");
                    expect(TAssign, q("="));
                    b.e = expr();
                    init.push_back(b);
                    if (!match(TComma)) break;
                }
                if (match(TSemi)) {
                    it->k = ListItem::CFor;
                    it->b1 = init;
                    it->e = expr();
                    expect(TSemi, q(";") + " in C-style for comprehension");
                    while (cur().t != TRParen && cur().t != TEof) {
                        Binding b;
                        b.name = expectIdent("loop variable");
                        expect(TAssign, q("="));
                        b.e = expr();
                        it->b2.push_back(b);
                        if (!match(TComma)) break;
                    }
                    expect(TRParen, q(")"));
                    it->body = listItem();
                    return it;
                }
                expect(TRParen, q(")"));
                it->k = ListItem::For;
                it->b1 = init;
                it->body = listItem();
                return it;
            }
        }
        if (cur().t == TLParen && comprehensionStarter(1)) {
            advance();
            LP inner = listItem();
            expect(TRParen, q(")"));
            return inner;
        }
        it->k = ListItem::E;
        it->e = expr();
        return it;
    }
};

std::vector<SP> parseProgram(const std::string &src) { return Parser(tokenize(src)).program(); }

/* ---------- Customizer ---------- */

struct Option {
    Value value;
    std::string label;
};

struct Control {
    enum K { Toggle, Number, Slider, Text, Options, Vector } k = Text;
    double min = 0, step = 1, max = 0;
    std::vector<Option> options;
    int count = 0;
    bool operator==(const Control &o) const {
        if (k != o.k) return false;
        if (k == Slider) return min == o.min && step == o.step && max == o.max;
        if (k == Vector) return count == o.count;
        if (k == Options) {
            if (options.size() != o.options.size()) return false;
            for (size_t i = 0; i < options.size(); ++i)
                if (options[i].value != o.options[i].value || options[i].label != o.options[i].label) return false;
        }
        return true;
    }
};

struct Parameter {
    std::string name, group, caption;
    bool hasCaption = false;
    Value def;
    Control control;
    size_t start = 0, length = 0; // the default value's bytes in the source
};

bool identStart(char c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || c == '$'; }
bool identChar(char c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_'; }
bool lineSpace(char c) { return c == ' ' || c == '\t' || c == '\r'; }

const char *const kKeywords[] = {"module", "function", "include", "use", "for", "if", "let"};
bool isKeyword(const std::string &s) {
    for (const char *k : kKeywords) if (s == k) return true;
    return false;
}

bool isTopLevelAssignmentLine(const std::string &l) {
    size_t i = 0, n = l.size();
    while (i < n && lineSpace(l[i])) ++i;
    if (i >= n || !identStart(l[i])) return false;
    size_t s = i++;
    while (i < n && identChar(l[i])) ++i;
    if (isKeyword(l.substr(s, i - s))) return false;
    while (i < n && lineSpace(l[i])) ++i;
    if (i >= n || l[i] != '=') return false;
    if (i + 1 < n && l[i + 1] == '=') return false;
    return true;
}

bool customizerLiteral(const std::string &text, Value &out) {
    std::string s = trim(text);
    if (s == "true") { out = Value::boolean(true); return true; }
    if (s == "false") { out = Value::boolean(false); return true; }
    double d;
    if (parseDouble(s, d)) {
        if (!std::isfinite(d)) return false;
        out = Value::num(d);
        return true;
    }
    if (s.size() >= 2 && s.front() == '"' && s.back() == '"') {
        try {
            EP e = Parser(tokenize(s)).onlyExpression();
            if (e->k != Expr::Lit) return false;
            out = e->lit;
            return true;
        } catch (const Err &) {
            return false;
        }
    }
    if (s.size() >= 2 && s.front() == '[' && s.back() == ']') {
        std::string inner = trimSpaces(s.substr(1, s.size() - 2));
        if (inner.empty()) return false;
        std::vector<std::string> parts;
        size_t a = 0;
        while (true) {
            size_t c = inner.find(',', a);
            std::string p = inner.substr(a, c == std::string::npos ? std::string::npos : c - a);
            if (!p.empty()) parts.push_back(trimSpaces(p)); // Swift's split drops empty pieces
            if (c == std::string::npos) break;
            a = c + 1;
        }
        if (parts.size() >= 2 && parts.size() <= 4) {
            List nums;
            for (const std::string &p : parts) {
                double v;
                if (!parseDouble(p, v) || !std::isfinite(v)) return false;
                nums.push_back(Value::num(v));
            }
            out = Value::list(nums);
            return true;
        }
    }
    return false;
}

struct LineAssignment {
    std::string name;
    Value value;
    size_t start, length;
    bool hasTrailing = false;
    std::string trailing;
};

bool simpleAssignment(const std::string &l, size_t lineStart, LineAssignment &out) {
    size_t i = 0, n = l.size();
    while (i < n && lineSpace(l[i])) ++i;
    if (i >= n || !identStart(l[i])) return false;
    size_t ns = i++;
    while (i < n && identChar(l[i])) ++i;
    std::string name = l.substr(ns, i - ns);
    if (isKeyword(name)) return false;
    while (i < n && lineSpace(l[i])) ++i;
    if (i >= n || l[i] != '=') return false;
    if (i + 1 < n && l[i + 1] == '=') return false;
    ++i;
    while (i < n && lineSpace(l[i])) ++i;
    size_t vs = i;
    bool inStr = false, esc = false;
    size_t semi = std::string::npos;
    while (i < n) {
        char c = l[i];
        if (inStr) {
            if (esc) esc = false;
            else if (c == '\\') esc = true;
            else if (c == '"') inStr = false;
        } else {
            if (c == '"') inStr = true;
            else if (c == ';') { semi = i; break; }
        }
        ++i;
    }
    if (semi == std::string::npos || semi <= vs) return false;
    size_t ve = semi;
    while (ve > vs && lineSpace(l[ve - 1])) --ve;
    Value v;
    if (!customizerLiteral(l.substr(vs, ve - vs), v)) return false;
    size_t after = semi + 1;
    while (after < n && lineSpace(l[after])) ++after;
    out.hasTrailing = false;
    if (after + 1 < n && l[after] == '/' && l[after + 1] == '/') {
        out.hasTrailing = true;
        out.trailing = trim(l.substr(after + 2));
    } else if (after + 1 < n && l[after] == '/' && l[after + 1] == '*') {
        std::string rest = l.substr(after + 2);
        size_t end = rest.find("*/");
        if (end != std::string::npos) { out.hasTrailing = true; out.trailing = trim(rest.substr(0, end)); }
    } else if (after < n) {
        return false; // several statements on one line: the Customizer stops
    }
    out.name = name;
    out.value = v;
    out.start = lineStart + vs;
    out.length = ve - vs;
    return true;
}

Control defaultControl(const Value &v) {
    Control c;
    switch (v.t) {
    case Value::Bool: c.k = Control::Toggle; break;
    case Value::Num: c.k = Control::Number; break;
    case Value::Str: c.k = Control::Text; break;
    case Value::Lst: c.k = Control::Vector; c.count = static_cast<int>(v.items().size()); break;
    default: c.k = Control::Text;
    }
    return c;
}

double defaultStep(double mn, double mx, double current) {
    if (current != std::round(current) || mn != std::round(mn) || mx != std::round(mx)) return (mx - mn) <= 5 ? 0.05 : 0.1;
    return 1;
}

std::string stripQuotes(const std::string &s) {
    size_t a = 0, b = s.size();
    while (a < b && s[a] == '"') ++a;
    while (b > a && s[b - 1] == '"') --b;
    return s.substr(a, b - a);
}

Control inferControl(const Value &def, bool hasComment, const std::string &comment) {
    Control fallback = defaultControl(def);
    if (!hasComment) return fallback;
    size_t open = comment.find('['), close = comment.rfind(']');
    if (open == std::string::npos || close == std::string::npos || open >= close) return fallback;
    std::string spec = trimSpaces(comment.substr(open + 1, close - open - 1));
    if (spec.empty()) return fallback;
    if (spec.find(',') == std::string::npos && def.t == Value::Num) {
        std::vector<std::string> parts;
        size_t a = 0;
        while (true) {
            size_t c = spec.find(':', a);
            parts.push_back(trimSpaces(spec.substr(a, c == std::string::npos ? std::string::npos : c - a)));
            if (c == std::string::npos) break;
            a = c + 1;
        }
        double hi, lo, st;
        if (parts.size() == 2 && parseDouble(parts[1], hi) && std::isfinite(hi)) {
            if (parts[0].empty()) lo = std::min(0.0, def.n);
            else if (!parseDouble(parts[0], lo)) lo = NAN;
            if (std::isfinite(lo) && lo < hi) {
                double step = defaultStep(lo, hi, def.n);
                if (std::isfinite(step) && step > 0) {
                    Control c;
                    c.k = Control::Slider; c.min = lo; c.step = step; c.max = hi;
                    return c;
                }
            }
        } else if (parts.size() == 3 && parseDouble(parts[0], lo) && parseDouble(parts[1], st) && parseDouble(parts[2], hi) &&
                   std::isfinite(lo) && std::isfinite(st) && std::isfinite(hi) && lo < hi && st > 0) {
            Control c;
            c.k = Control::Slider; c.min = lo; c.step = st; c.max = hi;
            return c;
        }
    }
    std::vector<std::string> raw;
    size_t a = 0;
    while (true) {
        size_t c = spec.find(',', a);
        std::string p = trimSpaces(spec.substr(a, c == std::string::npos ? std::string::npos : c - a));
        if (!p.empty()) raw.push_back(p);
        if (c == std::string::npos) break;
        a = c + 1;
    }
    if (raw.size() >= 2) {
        Control c;
        c.k = Control::Options;
        for (const std::string &item : raw) {
            size_t colon = item.find(':');
            Option o;
            if (colon != std::string::npos) {
                std::string rv = trimSpaces(item.substr(0, colon));
                std::string label = trimSpaces(item.substr(colon + 1));
                double d;
                if (def.t == Value::Num && parseDouble(rv, d) && std::isfinite(d)) o.value = Value::num(d);
                else o.value = Value::str(stripQuotes(rv));
                o.label = label.empty() ? display(o.value) : label;
            } else {
                std::string clean = stripQuotes(item);
                double d;
                if (def.t == Value::Num && parseDouble(clean, d) && std::isfinite(d)) o.value = Value::num(d);
                else o.value = Value::str(clean);
                o.label = clean;
            }
            c.options.push_back(o);
        }
        if (!c.options.empty()) return c;
    }
    return fallback;
}

bool cleanCaption(bool hasTrailing, const std::string &trailing, bool hasPreceding, const std::string &preceding, bool hasSpec,
                  std::string &out) {
    if (hasTrailing && !trailing.empty()) {
        size_t open = trailing.find('['), close = trailing.rfind(']');
        if (hasSpec && open != std::string::npos && close != std::string::npos && open < close) {
            std::string before = trimSpaces(trailing.substr(0, open)), after = trimSpaces(trailing.substr(close + 1));
            std::string combined = before;
            if (!after.empty()) combined += combined.empty() ? after : " " + after;
            if (!combined.empty()) { out = combined; return true; }
            if (hasPreceding) { out = preceding; return true; }
            return false;
        }
        out = trailing;
        return true;
    }
    if (hasPreceding) { out = preceding; return true; }
    return false;
}

std::vector<Parameter> customizerParameters(const std::string &source) {
    std::vector<Parameter> params;
    std::string group = "Parameters";
    bool hasPending = false;
    std::string pending;
    bool inBlock = false;
    size_t offset = 0;
    size_t pos = 0;
    while (pos <= source.size()) {
        size_t nl = source.find('\n', pos);
        std::string raw = source.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);
        size_t lineStart = pos;
        pos = nl == std::string::npos ? source.size() + 1 : nl + 1;
        offset = lineStart;
        std::string t = trim(raw);
        if (inBlock) {
            size_t end = t.find("*/");
            if (end != std::string::npos) {
                inBlock = false;
                if (trimSpaces(t.substr(end + 2)).empty()) continue;
            } else {
                continue;
            }
        }
        if (t.empty()) { hasPending = false; continue; }
        if (startsWith(t, "/*") && endsWith(t, "*/") && t.size() >= 4) {
            std::string inner = trimSpaces(t.substr(2, t.size() - 4));
            if (inner.size() >= 2 && inner.front() == '[' && inner.back() == ']') {
                group = trimSpaces(inner.substr(1, inner.size() - 2));
                hasPending = false;
                continue;
            }
        }
        if (startsWith(t, "/*") && t.find("*/") == std::string::npos) { inBlock = true; continue; }
        if (startsWith(t, "//")) {
            std::string note = trimSpaces(t.substr(2));
            if (!note.empty()) { hasPending = true; pending = note; }
            continue;
        }
        if (startsWith(t, "include") || startsWith(t, "use")) { hasPending = false; continue; }
        if (startsWith(t, "module ") || startsWith(t, "function ")) break;
        LineAssignment as;
        if (!simpleAssignment(raw, offset, as)) {
            if (isTopLevelAssignmentLine(raw)) { hasPending = false; continue; }
            break;
        }
        if (lower(group) != "hidden" && as.name[0] != '$') {
            Parameter p;
            p.name = as.name;
            p.group = group;
            p.def = as.value;
            p.control = inferControl(as.value, as.hasTrailing, as.trailing);
            bool hasSpec = !(p.control == defaultControl(as.value));
            p.hasCaption = cleanCaption(as.hasTrailing, as.trailing, hasPending, pending, hasSpec, p.caption);
            p.start = as.start;
            p.length = as.length;
            bool replaced = false;
            for (Parameter &e : params) if (e.name == p.name) { e = p; replaced = true; break; }
            if (!replaced) params.push_back(p);
        }
        hasPending = false;
    }
    return params;
}

std::string paramsJSON(const std::vector<Parameter> &params) {
    std::string o = "[";
    for (size_t i = 0; i < params.size(); ++i) {
        const Parameter &p = params[i];
        if (i) o += ",";
        o += "{\"name\":" + jsonString(p.name) + ",\"group\":" + jsonString(p.group) + ",\"caption\":" +
             (p.hasCaption ? jsonString(p.caption) : "null") + ",\"default\":" + jsonValue(p.def) + ",\"control\":";
        const Control &c = p.control;
        switch (c.k) {
        case Control::Toggle: o += "{\"kind\":\"toggle\"}"; break;
        case Control::Number: o += "{\"kind\":\"number\"}"; break;
        case Control::Text: o += "{\"kind\":\"text\"}"; break;
        case Control::Vector: o += "{\"kind\":\"vector\",\"count\":" + std::to_string(c.count) + "}"; break;
        case Control::Slider:
            o += "{\"kind\":\"slider\",\"min\":" + jsonNumber(c.min) + ",\"step\":" + jsonNumber(c.step) + ",\"max\":" +
                 jsonNumber(c.max) + "}";
            break;
        case Control::Options: {
            o += "{\"kind\":\"options\",\"options\":[";
            for (size_t k = 0; k < c.options.size(); ++k) {
                if (k) o += ",";
                o += "{\"value\":" + jsonValue(c.options[k].value) + ",\"label\":" + jsonString(c.options[k].label) + "}";
            }
            o += "]}";
            break;
        }
        }
        o += "}";
    }
    return o + "]";
}

/* ---------- Geometry (the iPhone's two kernels) ---------- */

struct Backend {
    virtual ~Backend() = default;
    virtual bool analyticalCurves() const = 0;
    virtual void *box(double dx, double dy, double dz, bool c) = 0;
    virtual void *sphere(double r, int segs) = 0;
    virtual void *cylinder(double h, double r1, double r2, bool c, int segs) = 0;
    virtual void *polyhedron(const std::vector<double> &pts, int n, const std::vector<int> &idx, const std::vector<int> &cnt) = 0;
    virtual void *triangles(const std::vector<float> &pos) = 0;
    virtual void *circle(double r, int segs) = 0;
    virtual void *square(double dx, double dy, bool c) = 0;
    virtual void *polygon(const std::vector<double> &pts, int n, const std::vector<int> *idx, const std::vector<int> *cnt, bool nonZero) = 0;
    virtual void *linearExtrude(void *s, double h, bool c, double twist, double sx, double sy, int slices) = 0;
    virtual void *rotateExtrude(void *s, double angle, int segs) = 0;
    virtual void *projection(void *s, bool cut) = 0;
    virtual void *offset(void *s, double delta, bool round, int segs) = 0;
    virtual void *transform(void *s, const double m[16]) = 0;
    virtual void *boolean(int op, const std::vector<void *> &shapes) = 0;
    virtual void *hull(const std::vector<void *> &shapes) = 0;
    virtual void *minkowski(void *a, void *b) = 0;
    virtual bool empty(void *s) = 0;
    virtual void release(void *s) = 0;
    virtual void *sceneCreate() = 0;
    virtual int sceneAdd(void *scene, int parent, const std::string &name, int color, void *leaf) = 0;
    virtual void sceneFree(void *scene) = 0;
};

struct FastBackend : Backend {
    static SCADFastShape *S(void *p) { return static_cast<SCADFastShape *>(p); }
    bool analyticalCurves() const override { return false; }
    void *box(double dx, double dy, double dz, bool c) override { return SCADFastMakeBox(dx, dy, dz, c); }
    void *sphere(double r, int segs) override { return SCADFastMakeSphere(r, segs); }
    void *cylinder(double h, double r1, double r2, bool c, int segs) override { return SCADFastMakeCylinder(h, r1, r2, c, segs); }
    void *polyhedron(const std::vector<double> &pts, int n, const std::vector<int> &idx, const std::vector<int> &cnt) override {
        return SCADFastMakePolyhedron(pts.data(), n, idx.data(), cnt.data(), static_cast<int>(cnt.size()));
    }
    void *triangles(const std::vector<float> &pos) override { return SCADFastFromTriangles(pos.data(), static_cast<long>(pos.size())); }
    void *circle(double r, int segs) override { return SCADFastMakeCircle2D(r, segs); }
    void *square(double dx, double dy, bool c) override { return SCADFastMakeSquare2D(dx, dy, c); }
    void *polygon(const std::vector<double> &pts, int n, const std::vector<int> *idx, const std::vector<int> *cnt, bool nz) override {
        if (idx && cnt) return SCADFastMakePolygon2D(pts.data(), n, idx->data(), cnt->data(), static_cast<int>(cnt->size()), nz);
        return SCADFastMakePolygon2D(pts.data(), n, nullptr, nullptr, 0, nz);
    }
    void *linearExtrude(void *s, double h, bool c, double tw, double sx, double sy, int sl) override {
        return SCADFastLinearExtrude(S(s), h, c, tw, sx, sy, sl, nullptr);
    }
    void *rotateExtrude(void *s, double a, int segs) override { return SCADFastRotateExtrude(S(s), a, segs, nullptr); }
    void *projection(void *s, bool cut) override { return SCADFastProjection2D(S(s), cut, nullptr); }
    void *offset(void *s, double d, bool r, int segs) override { return SCADFastOffset2D(S(s), d, r, segs, nullptr); }
    void *transform(void *s, const double m[16]) override { return SCADFastTransform(S(s), m); }
    void *boolean(int op, const std::vector<void *> &shapes) override {
        SCADFastList *l = SCADFastListCreate();
        if (!l) fail("Not enough memory for boolean operation.");
        for (void *p : shapes) SCADFastListAdd(l, S(p));
        void *r = SCADFastBoolean(op, l, nullptr);
        SCADFastListFree(l);
        return r;
    }
    void *hull(const std::vector<void *> &shapes) override {
        SCADFastList *l = SCADFastListCreate();
        if (!l) fail("Not enough memory for hull.");
        for (void *p : shapes) SCADFastListAdd(l, S(p));
        void *r = SCADFastHull(l, nullptr);
        SCADFastListFree(l);
        return r;
    }
    void *minkowski(void *a, void *b) override { return SCADFastMinkowski(S(a), S(b), nullptr); }
    bool empty(void *s) override { return SCADFastShapeIsEmpty(S(s)) != 0; }
    void release(void *s) override { SCADFastFreeShape(S(s)); }
    void *sceneCreate() override { return SCADFastSceneCreate(); }
    int sceneAdd(void *sc, int parent, const std::string &name, int color, void *leaf) override {
        return SCADFastSceneAddPart(static_cast<SCADFastScene *>(sc), parent, name.c_str(), color, S(leaf));
    }
    void sceneFree(void *sc) override { SCADFastSceneFree(static_cast<SCADFastScene *>(sc)); }
};

struct BRepBackend : Backend {
    static ::SCADShape *S(void *p) { return static_cast<::SCADShape *>(p); }
    bool analyticalCurves() const override { return true; }
    void *box(double dx, double dy, double dz, bool c) override { return SCADMakeBox(dx, dy, dz, c); }
    void *sphere(double r, int segs) override { return SCADMakeSphere(r, segs); }
    void *cylinder(double h, double r1, double r2, bool c, int segs) override { return SCADMakeCylinder(h, r1, r2, c, segs); }
    void *polyhedron(const std::vector<double> &pts, int n, const std::vector<int> &idx, const std::vector<int> &cnt) override {
        return SCADMakePolyhedron(pts.data(), n, idx.data(), cnt.data(), static_cast<int>(cnt.size()));
    }
    void *triangles(const std::vector<float> &pos) override { return SCADFromTriangles(pos.data(), static_cast<long>(pos.size())); }
    void *circle(double r, int segs) override { return SCADMakeCircle2D(r, segs); }
    void *square(double dx, double dy, bool c) override { return SCADMakeSquare2D(dx, dy, c); }
    void *polygon(const std::vector<double> &pts, int n, const std::vector<int> *idx, const std::vector<int> *cnt, bool nz) override {
        if (idx && cnt) return SCADMakePolygon2D(pts.data(), n, idx->data(), cnt->data(), static_cast<int>(cnt->size()), nz);
        return SCADMakePolygon2D(pts.data(), n, nullptr, nullptr, 0, nz);
    }
    void *linearExtrude(void *s, double h, bool c, double tw, double sx, double sy, int sl) override {
        return SCADLinearExtrude(S(s), h, c, tw, sx, sy, sl, nullptr);
    }
    void *rotateExtrude(void *s, double a, int segs) override { return SCADRotateExtrude(S(s), a, segs, nullptr); }
    void *projection(void *s, bool cut) override { return SCADProjection2D(S(s), cut, nullptr); }
    void *offset(void *s, double d, bool r, int segs) override { return SCADOffset2D(S(s), d, r, segs, nullptr); }
    void *transform(void *s, const double m[16]) override { return SCADTransform(S(s), m); }
    void *boolean(int op, const std::vector<void *> &shapes) override {
        SCADShapeList *l = SCADListCreate();
        if (!l) fail("Not enough memory for boolean operation.");
        for (void *p : shapes) SCADListAdd(l, S(p));
        void *r = SCADBoolean(op, l, nullptr);
        SCADListFree(l);
        return r;
    }
    void *hull(const std::vector<void *> &shapes) override {
        SCADShapeList *l = SCADListCreate();
        if (!l) fail("Not enough memory for hull.");
        for (void *p : shapes) SCADListAdd(l, S(p));
        void *r = SCADHull(l, nullptr);
        SCADListFree(l);
        return r;
    }
    void *minkowski(void *a, void *b) override { return SCADMinkowski(S(a), S(b), nullptr); }
    bool empty(void *s) override { return SCADShapeIsEmpty(S(s)) != 0; }
    void release(void *s) override { SCADFreeShape(S(s)); }
    void *sceneCreate() override { return SCADSceneCreate(); }
    int sceneAdd(void *sc, int parent, const std::string &name, int color, void *leaf) override {
        return SCADSceneAddPart(static_cast<SCADScene *>(sc), parent, name.c_str(), color, S(leaf));
    }
    void sceneFree(void *sc) override { SCADSceneFree(static_cast<SCADScene *>(sc)); }
};

struct ShapeBox {
    void *p;
    Backend *be;
    ShapeBox(void *ptr, Backend *b) : p(ptr), be(b) {}
    ~ShapeBox() { be->release(p); }
    ShapeBox(const ShapeBox &) = delete;
    ShapeBox &operator=(const ShapeBox &) = delete;
    bool isEmpty() const { return be->empty(p); }
};
using ShapeP = std::shared_ptr<ShapeBox>;

struct Node {
    ShapeP shape;
    int color = -1; // -1: none
    std::string name;
    bool root = false, background = false;
    std::vector<Node> children;
};

/* ---------- Scopes ---------- */

struct Env;
using EnvP = std::shared_ptr<Env>;

struct FuncClosure {
    std::vector<Param> params;
    EP body;
    EnvP lex;
};
struct ModClosure {
    std::vector<Param> params;
    SP body;
    EnvP lex;
};
struct ChildCtx {
    std::vector<SP> stmts;
    EnvP env;
};

// The iPhone copies a scope's variables into each inner scope; here an inner scope looks outward instead,
// which gives the same answers because a scope's names are all set before its inner scopes run.
struct Env {
    EnvP parent;
    std::unordered_map<std::string, Value> vars, dvars; // dvars: the $ variables
    std::unordered_map<std::string, std::shared_ptr<FuncClosure>> funcs;
    std::unordered_map<std::string, std::shared_ptr<ModClosure>> mods;
    std::shared_ptr<ChildCtx> ctx;
    bool ctxSet = false;

    const Value *find(const std::string &n) const {
        bool dyn = !n.empty() && n[0] == '$';
        for (const Env *e = this; e; e = e->parent.get()) {
            const auto &m = dyn ? e->dvars : e->vars;
            auto it = m.find(n);
            if (it != m.end()) return &it->second;
        }
        return nullptr;
    }
    Value get(const std::string &n) const {
        const Value *v = find(n);
        return v ? *v : Value();
    }
    void set(const std::string &n, const Value &v) {
        if (!n.empty() && n[0] == '$') dvars[n] = v;
        else vars[n] = v;
    }
    std::shared_ptr<FuncClosure> func(const std::string &n) const {
        for (const Env *e = this; e; e = e->parent.get()) {
            auto it = e->funcs.find(n);
            if (it != e->funcs.end()) return it->second;
        }
        return nullptr;
    }
    std::shared_ptr<ModClosure> mod(const std::string &n) const {
        for (const Env *e = this; e; e = e->parent.get()) {
            auto it = e->mods.find(n);
            if (it != e->mods.end()) return it->second;
        }
        return nullptr;
    }
    std::shared_ptr<ChildCtx> childContext() const {
        for (const Env *e = this; e; e = e->parent.get())
            if (e->ctxSet) return e->ctx;
        return nullptr;
    }
};

EnvP childScope(const EnvP &e) {
    auto c = std::make_shared<Env>();
    c->parent = e;
    return c;
}

// A call runs in the definition's scope, with the caller's $ variables.
EnvP dynamicCallScope(const EnvP &lexical, const EnvP &caller) {
    auto c = childScope(lexical);
    for (const Env *e = caller.get(); e; e = e->parent.get())
        for (const auto &kv : e->dvars)
            if (!c->dvars.count(kv.first)) c->dvars[kv.first] = kv.second;
    return c;
}

/* ---------- Evaluator ---------- */

struct Bound {
    List positional;
    std::map<std::string, Value> named;

    const Value *get(int index, std::initializer_list<const char *> names) const {
        for (const char *n : names) {
            auto it = named.find(n);
            if (it != named.end() && !it->second.isUndef()) return &it->second;
        }
        if (index >= 0 && index < static_cast<int>(positional.size()) && !positional[index].isUndef()) return &positional[index];
        return nullptr;
    }
    const Value *get(int index) const { return get(index, {}); }
    bool boolean(int index, const char *name, bool def) const {
        const Value *v = get(index, {name});
        return v ? v->isTruthy() : def;
    }
    double number(int index, std::initializer_list<const char *> names, double def) const {
        double d;
        for (const char *n : names) {
            auto it = named.find(n);
            if (it != named.end() && it->second.number(d)) return d;
        }
        if (index >= 0 && index < static_cast<int>(positional.size()) && positional[index].number(d)) return d;
        return def;
    }
    bool namedNumber(const char *n, double &d) const {
        auto it = named.find(n);
        return it != named.end() && it->second.number(d);
    }
};

const std::map<std::string, int> &namedColors() {
    static const std::map<std::string, int> m = {
        {"red", 0xFF0000}, {"green", 0x008000}, {"lime", 0x00FF00}, {"blue", 0x0000FF},
        {"yellow", 0xFFFF00}, {"cyan", 0x00FFFF}, {"aqua", 0x00FFFF}, {"magenta", 0xFF00FF}, {"fuchsia", 0xFF00FF},
        {"orange", 0xFFA500}, {"darkorange", 0xFF8C00}, {"coral", 0xFF7F50}, {"tomato", 0xFF6347}, {"salmon", 0xFA8072},
        {"purple", 0x800080}, {"violet", 0xEE82EE}, {"indigo", 0x4B0082}, {"pink", 0xFFC0CB}, {"hotpink", 0xFF69B4},
        {"white", 0xFFFFFF}, {"black", 0x1A1A1A}, {"gray", 0x808080}, {"grey", 0x808080},
        {"lightgray", 0xD3D3D3}, {"lightgrey", 0xD3D3D3}, {"darkgray", 0xA9A9A9}, {"darkgrey", 0xA9A9A9},
        {"dimgray", 0x696969}, {"dimgrey", 0x696969}, {"silver", 0xC0C0C0}, {"gold", 0xFFD700},
        {"steelblue", 0x4682B4}, {"royalblue", 0x4169E1}, {"dodgerblue", 0x1E90FF}, {"skyblue", 0x87CEEB},
        {"navy", 0x000080}, {"teal", 0x008080}, {"turquoise", 0x40E0D0}, {"forestgreen", 0x228B22},
        {"darkgreen", 0x006400}, {"olive", 0x808000}, {"brown", 0xA52A2A}, {"saddlebrown", 0x8B4513},
        {"sienna", 0xA0522D}, {"tan", 0xD2B48C}, {"maroon", 0x800000}, {"crimson", 0xDC143C}};
    return m;
}

std::vector<float> readSTL(const std::string &path) {
    std::string d = readFile(path, static_cast<size_t>(1) << 31);
    std::vector<float> out;
    auto f32 = [&](size_t at) { float v; std::memcpy(&v, d.data() + at, 4); return v; };
    if (d.size() >= 84) {
        uint32_t n;
        std::memcpy(&n, d.data() + 80, 4);
        if (n > 0 && static_cast<uint64_t>(n) * 50 + 84 == d.size()) {
            out.reserve(static_cast<size_t>(n) * 9);
            for (uint32_t t = 0; t < n; ++t)
                for (int k = 0; k < 9; ++k) out.push_back(f32(84 + static_cast<size_t>(t) * 50 + 12 + k * 4));
            return out;
        }
    }
    std::istringstream in(d);
    std::string word;
    while (in >> word) {
        if (word == "vertex") {
            double x, y, z;
            if (!(in >> x >> y >> z)) break;
            out.push_back(static_cast<float>(x));
            out.push_back(static_cast<float>(y));
            out.push_back(static_cast<float>(z));
        }
    }
    out.resize(out.size() / 9 * 9);
    if (out.empty()) fail("This STL file has no triangles.");
    return out;
}

class Evaluator {
public:
    Evaluator(Backend *b, fs::path folder, std::map<std::string, Value> overrides, bool preview)
        : be(b), folder(std::move(folder)), overrides(std::move(overrides)), isPreview(preview) {}

    std::vector<std::string> console;

    // Returns the scene; the caller frees it with the backend.
    void *buildScene(const std::vector<SP> &program) {
        auto root = std::make_shared<Env>();
        root->set("PI", Value::num(kPi));
        root->set("$fn", Value::num(0));
        root->set("$fa", Value::num(12));
        root->set("$fs", Value::num(2));
        root->set("$t", Value::num(0));
        root->set("$preview", Value::boolean(isPreview));
        root->set("$children", Value::num(0));
        std::vector<SP> expanded = expandIncludes(program, folder, root);
        std::vector<Node> nodes = evalBlock(expanded, root, true);
        std::vector<Node> roots;
        collectRoots(nodes, roots);
        const std::vector<Node> &final = roots.empty() ? nodes : roots;
        void *scene = be->sceneCreate();
        if (!scene) fail("Not enough memory to assemble the OpenSCAD scene.");
        for (const Node &n : final) emit(n, -1, -1, scene);
        return scene;
    }

private:
    Backend *be;
    fs::path folder;
    std::map<std::string, Value> overrides;
    bool isPreview;
    std::set<std::string> included;
    long steps = 0, exprSteps = 0;
    int depth = 0;
    const long maxSteps = 300000, maxExprSteps = 2000000;
    const int maxDepth = 80;
    uint64_t rng = 0x9E3779B97F4A7C15ULL;

    void tick() {
        if (++steps > maxSteps) fail("This OpenSCAD script exceeded the evaluation step limit (possible infinite loop).");
    }

    ShapeP box(void *p) {
        if (!p) fail("Not enough memory to build OpenSCAD geometry.");
        return std::make_shared<ShapeBox>(p, be);
    }

    static void collectRoots(const std::vector<Node> &nodes, std::vector<Node> &out) {
        for (const Node &n : nodes) {
            if (n.root) out.push_back(n);
            else if (!n.children.empty()) collectRoots(n.children, out);
        }
    }

    static bool renderable(const Node &n) {
        if (n.shape && !n.shape->isEmpty()) return true;
        for (const Node &c : n.children) if (renderable(c)) return true;
        return false;
    }

    void emit(const Node &n, int parent, int inherited, void *scene) {
        int color = n.color >= 0 ? n.color : inherited;
        if (!n.children.empty()) {
            if (!renderable(n)) return;
            int id = be->sceneAdd(scene, parent, n.name, color, nullptr);
            for (const Node &c : n.children) emit(c, id, color, scene);
        } else if (n.shape && !n.shape->isEmpty()) {
            be->sceneAdd(scene, parent, n.name, color, n.shape->p);
        }
    }

    fs::path resolveSibling(const std::string &rel, const fs::path &base) {
        if (base.empty()) fail("Cannot load \xE2\x80\x9C" + rel + "\xE2\x80\x9D without access to the containing folder.");
        fs::path target = (base / fs::u8path(rel)).lexically_normal();
        std::error_code ec;
        fs::path canonBase = fs::weakly_canonical(base, ec);
        fs::path canonTarget = fs::weakly_canonical(target, ec);
        fs::path relp = canonTarget.lexically_relative(canonBase);
        bool inside = !relp.empty() && *relp.begin() != "..";
        if (!inside) fail("OpenSCAD files cannot reference paths outside their folder (\xE2\x80\x9C" + rel + "\xE2\x80\x9D).");
        if (!fs::is_regular_file(canonTarget, ec))
            fail("Referenced file \xE2\x80\x9C" + rel + "\xE2\x80\x9D was not found next to this OpenSCAD file.");
        return canonTarget;
    }

    std::vector<SP> expandIncludes(const std::vector<SP> &stmts, const fs::path &current, const EnvP &env) {
        std::vector<SP> out;
        for (const SP &s : stmts) {
            if (s->k == Stmt::Include) {
                fs::path f = resolveSibling(s->name, current);
                std::string canon = f.u8string();
                if (included.count(canon)) continue;
                included.insert(canon);
                std::vector<SP> sub = expandIncludes(parseProgram(loadText(canon)), f.parent_path(), env);
                included.erase(canon);
                out.insert(out.end(), sub.begin(), sub.end());
            } else if (s->k == Stmt::Use) {
                fs::path f = resolveSibling(s->name, current);
                std::string canon = "use:" + f.u8string();
                if (included.count(canon)) continue;
                included.insert(canon);
                auto useEnv = std::make_shared<Env>();
                useEnv->vars = env->vars;
                useEnv->dvars = env->dvars;
                std::vector<SP> sub = expandIncludes(parseProgram(loadText(f.u8string())), f.parent_path(), useEnv);
                registerDefinitions(sub, useEnv, false);
                for (const auto &kv : useEnv->funcs) env->funcs[kv.first] = kv.second;
                for (const auto &kv : useEnv->mods) env->mods[kv.first] = kv.second;
                included.erase(canon);
            } else {
                out.push_back(s);
            }
        }
        return out;
    }

    void registerDefinitions(const std::vector<SP> &stmts, const EnvP &env, bool applyOverrides) {
        for (const SP &s : stmts) {
            if (s->k == Stmt::FuncDef) env->funcs[s->name] = std::make_shared<FuncClosure>(FuncClosure{s->params, s->e, env});
            else if (s->k == Stmt::ModDef) env->mods[s->name] = std::make_shared<ModClosure>(ModClosure{s->params, s->body, env});
        }
        for (const SP &s : stmts) {
            if (s->k != Stmt::Assign) continue;
            auto it = applyOverrides ? overrides.find(s->name) : overrides.end();
            if (applyOverrides && it != overrides.end()) env->set(s->name, it->second);
            else env->set(s->name, eval(s->e, env));
        }
        if (applyOverrides)
            for (const auto &kv : overrides)
                if (!env->find(kv.first)) env->set(kv.first, kv.second);
    }

    std::vector<Node> evalBlock(const std::vector<SP> &stmts, const EnvP &env, bool top = false) {
        tick();
        EnvP local = top ? env : childScope(env);
        registerDefinitions(stmts, local, top);
        std::vector<Node> out;
        for (const SP &s : stmts) {
            std::vector<Node> r = evalStmt(s, local);
            out.insert(out.end(), r.begin(), r.end());
        }
        return out;
    }

    static std::vector<Node> groupIfMultiple(std::vector<Node> nodes, const std::string &name) {
        if (nodes.size() <= 1) return nodes;
        std::vector<Node> active, bg;
        for (Node &n : nodes) (n.background ? bg : active).push_back(n);
        if (active.size() <= 1) {
            active.insert(active.end(), bg.begin(), bg.end());
            return active;
        }
        Node g;
        g.name = name;
        for (const Node &n : active) g.root = g.root || n.root;
        g.children = active;
        std::vector<Node> out{g};
        out.insert(out.end(), bg.begin(), bg.end());
        return out;
    }

    std::vector<Node> evalStmt(const SP &s, const EnvP &env) {
        tick();
        switch (s->k) {
        case Stmt::Empty: case Stmt::Assign: case Stmt::FuncDef: case Stmt::ModDef: case Stmt::Include: case Stmt::Use:
            return {};
        case Stmt::Block:
            return groupIfMultiple(evalBlock(s->list, env), "group");
        case Stmt::If:
            if (eval(s->e, env).isTruthy()) return evalStmt(s->body, childScope(env));
            if (s->elseB) return evalStmt(s->elseB, childScope(env));
            return {};
        case Stmt::Let: {
            EnvP sub = childScope(env);
            for (const Binding &b : s->binds) sub->set(b.name, eval(b.e, sub));
            return evalStmt(s->body, sub);
        }
        case Stmt::For: {
            std::vector<std::vector<Node>> iterations;
            runFor(s->binds, 0, childScope(env), [&](const EnvP &loop) {
                std::vector<Node> step = evalStmt(s->body, loop);
                if (!step.empty()) iterations.push_back(step);
            });
            if (!s->inter) {
                std::vector<Node> flat;
                for (auto &it : iterations) flat.insert(flat.end(), it.begin(), it.end());
                return groupIfMultiple(flat, "for");
            }
            if (iterations.empty()) return {};
            std::vector<ShapeP> shapes;
            for (auto &g : iterations) shapes.push_back(combine(g, 0));
            ShapeP inter = booleanBox(2, shapes);
            if (inter->isEmpty()) return {};
            return {leaf(inter, "intersection_for")};
        }
        case Stmt::Call: {
            if (s->mods & MDisable) return {};
            std::vector<Node> results = evalModule(s->name, s->args, s->list, env, s->line);
            bool isRoot = s->mods & MRoot, isBg = s->mods & MBackground;
            int highlight = (s->mods & MHighlight) ? 0xFF5577 : -1;
            if (isRoot || isBg || highlight >= 0) {
                for (Node &n : results) {
                    if (n.color < 0) n.color = highlight;
                    n.root = n.root || isRoot;
                    n.background = n.background || isBg;
                }
            }
            return results;
        }
        }
        return {};
    }

    void runFor(const std::vector<Binding> &binds, size_t index, const EnvP &env, const std::function<void(const EnvP &)> &body) {
        tick();
        if (index >= binds.size()) { body(env); return; }
        List seq = iterable(eval(binds[index].e, env));
        for (const Value &item : seq) {
            tick();
            EnvP next = childScope(env);
            next->set(binds[index].name, item);
            runFor(binds, index + 1, next, body);
        }
    }

    static List iterable(const Value &v) {
        List out;
        if (v.t == Value::Lst) return v.items();
        if (v.t == Value::Rng) {
            double start = v.n, step = v.step, end = v.end;
            if (step == 0 || !std::isfinite(start) || !std::isfinite(step) || !std::isfinite(end)) return out;
            double x = start;
            const size_t limit = 10000;
            if (step > 0) {
                while (x <= end + std::fabs(step) * 1e-9 && out.size() < limit) { out.push_back(Value::num(x)); x += step; }
            } else {
                while (x >= end - std::fabs(step) * 1e-9 && out.size() < limit) { out.push_back(Value::num(x)); x += step; }
            }
            return out;
        }
        if (v.t == Value::Str) {
            for (uint32_t cp : codePoints(v.s)) { std::string c; appendUTF8(c, cp); out.push_back(Value::str(c)); }
        }
        return out;
    }

    Bound callArgs(const std::vector<Arg> &args, const EnvP &env, const EnvP &into = nullptr) {
        Bound b;
        for (const Arg &a : args) {
            Value v = eval(a.e, env);
            if (a.named) {
                b.named[a.name] = v;
                if (into && !a.name.empty() && a.name[0] == '$') into->set(a.name, v);
            } else {
                b.positional.push_back(v);
            }
        }
        return b;
    }

    static int explicitSegments(const EnvP &env) {
        double fn;
        if (env->get("$fn").number(fn) && fn >= 3) return static_cast<int>(std::min(std::max(std::round(fn), 3.0), 360.0));
        return 0;
    }

    int curvedSegments(double radius, const EnvP &env) {
        int ex = explicitSegments(env);
        if (ex > 0 || be->analyticalCurves()) return ex;
        double r = std::fabs(radius);
        if (!(r > 1e-8) || !std::isfinite(r)) return 24;
        double fa = 12, fsz = 2;
        env->get("$fa").number(fa);
        env->get("$fs").number(fsz);
        fa = std::max(fa, 0.5);
        fsz = std::max(fsz, 0.05);
        double segs = std::ceil(std::min(360.0 / fa, (r * 2.0 * kPi) / fsz));
        return static_cast<int>(std::min(std::max(segs, 24.0), 256.0));
    }

    static Node leaf(const ShapeP &s, const std::string &name, int color = -1) {
        Node n;
        n.shape = s;
        n.name = name;
        n.color = color;
        return n;
    }

    static int firstColor(const std::vector<Node> &nodes) {
        for (const Node &n : nodes) {
            if (n.color >= 0) return n.color;
            int c = firstColor(n.children);
            if (c >= 0) return c;
        }
        return -1;
    }

    static void applyColor(int color, Node &n) {
        n.color = color;
        for (Node &c : n.children) applyColor(color, c);
    }

    static void collectLeaves(const std::vector<Node> &nodes, std::vector<ShapeP> &out) {
        for (const Node &n : nodes) {
            if (n.background) continue;
            if (!n.children.empty()) collectLeaves(n.children, out);
            else if (n.shape && !n.shape->isEmpty()) out.push_back(n.shape);
        }
    }

    static void collectBackground(const std::vector<Node> &nodes, std::vector<Node> &out) {
        for (const Node &n : nodes) {
            if (n.background) out.push_back(n);
            else collectBackground(n.children, out);
        }
    }

    ShapeP combine(const std::vector<Node> &nodes, int op) {
        std::vector<ShapeP> shapes;
        collectLeaves(nodes, shapes);
        if (shapes.size() == 1 && op == 0) return shapes[0];
        return booleanBox(op, shapes);
    }

    ShapeP booleanBox(int op, const std::vector<ShapeP> &shapes) {
        if (shapes.empty()) return box(be->box(0, 0, 0, false));
        std::vector<void *> raw;
        for (const ShapeP &s : shapes) raw.push_back(s->p);
        return box(be->boolean(op, raw));
    }

    std::vector<Node> transformNodes(std::vector<Node> nodes, const double m[16]) {
        for (Node &n : nodes) transformOne(n, m);
        return nodes;
    }

    void transformOne(Node &n, const double m[16]) {
        if (n.shape && !n.shape->isEmpty()) n.shape = box(be->transform(n.shape->p, m));
        else n.shape = nullptr;
        for (Node &c : n.children) transformOne(c, m);
    }

    static void vector3(const Value *v, double d0, double d1, double d2, double out[3]) {
        out[0] = d0; out[1] = d1; out[2] = d2;
        if (!v || v->t != Value::Lst) return;
        const List &it = v->items();
        for (int k = 0; k < 3; ++k) if (static_cast<int>(it.size()) > k) it[k].number(out[k]);
    }

    static void rotation(const Bound &b, double m[16]) {
        static const double id[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
        std::memcpy(m, id, sizeof id);
        const double d2r = kPi / 180.0;
        const Value *a = b.get(0, {"a"});
        if (!a) return;
        if (a->t == Value::Lst) {
            const List &e = a->items();
            double r[3] = {0, 0, 0};
            for (int k = 0; k < 3; ++k) if (static_cast<int>(e.size()) > k) e[k].number(r[k]);
            double rx = r[0] * d2r, ry = r[1] * d2r, rz = r[2] * d2r;
            double cx = std::cos(rx), sx = std::sin(rx), cy = std::cos(ry), sy = std::sin(ry), cz = std::cos(rz), sz = std::sin(rz);
            double out[16] = {cz * cy, cz * sy * sx - sz * cx, cz * sy * cx + sz * sx, 0,
                              sz * cy, sz * sy * sx + cz * cx, sz * sy * cx - cz * sx, 0,
                              -sy, cy * sx, cy * cx, 0,
                              0, 0, 0, 1};
            std::memcpy(m, out, sizeof out);
            return;
        }
        double deg;
        if (a->number(deg)) {
            double axis[3];
            vector3(b.get(1, {"v"}), 0, 0, 1, axis);
            double len = std::sqrt(axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2]);
            if (!(len > 1e-12)) return;
            double ux = axis[0] / len, uy = axis[1] / len, uz = axis[2] / len;
            double rad = deg * d2r, c = std::cos(rad), s = std::sin(rad), t = 1 - c;
            double out[16] = {t * ux * ux + c, t * ux * uy - s * uz, t * ux * uz + s * uy, 0,
                              t * uy * ux + s * uz, t * uy * uy + c, t * uy * uz - s * ux, 0,
                              t * uz * ux - s * uy, t * uz * uy + s * ux, t * uz * uz + c, 0,
                              0, 0, 0, 1};
            std::memcpy(m, out, sizeof out);
        }
    }

    static int parseColor(const Bound &b) {
        const Value *c = b.get(0, {"c"});
        if (!c) return -1;
        if (c->t == Value::Lst && c->items().size() >= 3) {
            const List &rgb = c->items();
            int ch[3];
            for (int k = 0; k < 3; ++k) {
                double v = 0;
                rgb[k].number(v);
                ch[k] = static_cast<int>(std::round(std::min(std::max(v, 0.0), 1.0) * 255));
            }
            return (ch[0] << 16) | (ch[1] << 8) | ch[2];
        }
        if (c->t == Value::Str) {
            std::string s = lower(trim(c->s));
            if (!s.empty() && s[0] == '#') {
                std::string hex = s.substr(1);
                auto isHex = [](const std::string &h) {
                    return !h.empty() && std::all_of(h.begin(), h.end(), [](char x) { return std::isxdigit(static_cast<unsigned char>(x)) != 0; });
                };
                if ((hex.size() == 6 || hex.size() == 8) && isHex(hex.substr(0, 6))) return static_cast<int>(std::strtol(hex.substr(0, 6).c_str(), nullptr, 16));
                if (hex.size() == 3 && isHex(hex)) {
                    int v = static_cast<int>(std::strtol(hex.c_str(), nullptr, 16));
                    int r = ((v >> 8) & 0xF) * 17, g = ((v >> 4) & 0xF) * 17, bl = (v & 0xF) * 17;
                    return (r << 16) | (g << 8) | bl;
                }
            }
            auto it = namedColors().find(s);
            return it == namedColors().end() ? -1 : it->second;
        }
        return -1;
    }

    std::vector<Node> children(const std::vector<SP> &stmts, const EnvP &env) {
        std::vector<Node> out;
        for (const SP &s : stmts) {
            std::vector<Node> r = evalStmt(s, childScope(env));
            out.insert(out.end(), r.begin(), r.end());
        }
        return out;
    }

    static void split(const std::vector<Node> &nodes, std::vector<Node> &active, std::vector<Node> &bg) {
        for (const Node &n : nodes) (n.background ? bg : active).push_back(n);
    }

    static std::vector<Node> plus(std::vector<Node> a, const std::vector<Node> &b) {
        a.insert(a.end(), b.begin(), b.end());
        return a;
    }

    ShapeP importGeometry(const fs::path &f) {
        std::string ext = lower(f.extension().u8string());
        if (ext == ".stl") return box(be->triangles(readSTL(f.u8string())));
        if (ext == ".step" || ext == ".stp" || ext == ".iges" || ext == ".igs") {
            CADMesh *m = CADMeshRead(f.u8string().c_str(), (ext == ".iges" || ext == ".igs") ? 1 : 0, 6000000, nullptr);
            if (!m || m->status != 0) {
                CADMeshFree(m);
                fail("OpenSCAD import() couldn\xE2\x80\x99t read \xE2\x80\x9C" + f.filename().u8string() + "\xE2\x80\x9D.");
            }
            std::vector<float> pos(m->triangles, m->triangles + m->triangleFloats);
            CADMeshFree(m);
            return box(be->triangles(pos));
        }
        if (ext == ".3mf") fail("OpenSCAD import() of 3MF files isn\xE2\x80\x99t available in the PC app yet (\xE2\x80\x9C" + f.filename().u8string() + "\xE2\x80\x9D).");
        fail("OpenSCAD import() supports STL, 3MF, STEP and IGES files (\xE2\x80\x9C" + f.filename().u8string() + "\xE2\x80\x9D).");
    }

    ShapeP text2D(const std::string &str, double size, const std::string &font, const std::string &halign, const std::string &valign,
                  double spacing) {
        if (str.empty() || !(size > 1e-6) || !std::isfinite(size)) return nullptr;
        SCADRings rings;
        if (!scadTextOutline(str, size, font, spacing, rings) || rings.empty()) return nullptr;
        double minX = 1e300, minY = 1e300, maxX = -1e300, maxY = -1e300;
        for (const auto &r : rings)
            for (const auto &p : r) {
                minX = std::min(minX, p.first); maxX = std::max(maxX, p.first);
                minY = std::min(minY, p.second); maxY = std::max(maxY, p.second);
            }
        if (!(maxX > minX) || !(maxY > minY)) return nullptr;
        std::string h = lower(halign), v = lower(valign);
        double dx = h == "center" ? -(minX + (maxX - minX) * 0.5) : h == "right" ? -maxX : 0;
        double dy = v == "top" ? -maxY : v == "center" ? -(minY + (maxY - minY) * 0.5) : v == "bottom" ? -minY : 0;
        std::vector<double> pts;
        std::vector<int> idx, cnt;
        int total = 0;
        for (const auto &r : rings) {
            if (r.size() < 3) continue;
            cnt.push_back(static_cast<int>(r.size()));
            for (const auto &p : r) {
                pts.push_back(p.first + dx);
                pts.push_back(p.second + dy);
                idx.push_back(total++);
            }
        }
        if (cnt.empty()) return nullptr;
        return box(be->polygon(pts, total, &idx, &cnt, true));
    }

    void checkAssert(const Bound &b, int line) {
        const Value *c = b.get(0, {"condition"});
        bool ok = c ? c->isTruthy() : false;
        if (!ok) {
            const Value *m = b.get(1, {"message"});
            std::string msg = m ? display(*m) : "Assertion failed";
            std::string loc = line > 0 ? " (line " + std::to_string(line) + ")" : "";
            fail("OpenSCAD assert" + loc + ": " + msg);
        }
    }

    void recordEcho(const std::vector<Arg> &args, const EnvP &env) {
        if (console.size() >= 200) return;
        std::string out = "ECHO: ";
        bool first = true;
        for (const Arg &a : args) {
            Value v;
            try { v = eval(a.e, env); } catch (const Err &) { v = Value(); }
            if (!first) out += ", ";
            first = false;
            out += a.named ? a.name + " = " + literalSource(v) : literalSource(v);
        }
        console.push_back(out);
    }

    std::vector<Node> evalModule(const std::string &name, const std::vector<Arg> &args, const std::vector<SP> &kids,
                                 const EnvP &env, int line) {
        if (depth >= maxDepth) fail("OpenSCAD recursion limit exceeded at \xE2\x80\x98" + name + "\xE2\x80\x99 (line " + std::to_string(line) + ").");
        struct Depth { int &d; explicit Depth(int &x) : d(x) { ++d; } ~Depth() { --d; } } guard(depth);

        if (name != "children") {
            if (auto m = env->mod(name)) {
                EnvP call = dynamicCallScope(m->lex, env);
                Bound b = callArgs(args, env, call);
                for (size_t i = 0; i < m->params.size(); ++i) {
                    const Param &p = m->params[i];
                    auto it = b.named.find(p.name);
                    if (it != b.named.end()) call->set(p.name, it->second);
                    else if (i < b.positional.size()) call->set(p.name, b.positional[i]);
                    else if (p.def) call->set(p.name, eval(p.def, call));
                    else call->set(p.name, Value());
                }
                call->set("$children", Value::num(static_cast<double>(kids.size())));
                call->ctx = std::make_shared<ChildCtx>(ChildCtx{kids, env});
                call->ctxSet = true;
                std::vector<Node> inner = m->body->k == Stmt::Block ? evalBlock(m->body->list, call) : evalStmt(m->body, call);
                if (inner.empty()) return {};
                if (inner.size() == 1 && inner[0].children.empty()) {
                    Node one = inner[0];
                    one.name = name;
                    return {one};
                }
                Node g;
                g.name = name;
                g.background = true;
                for (const Node &n : inner) { g.root = g.root || n.root; g.background = g.background && n.background; }
                g.children = inner;
                return {g};
            }
        }

        EnvP scope = childScope(env);
        Bound b = callArgs(args, env, scope);

        if (name == "children") {
            auto ctx = env->childContext();
            if (!ctx || ctx->stmts.empty()) return {};
            if (const Value *sel = b.get(0)) {
                std::vector<long> indices;
                double d;
                if (sel->number(d)) indices.push_back(std::lround(d));
                else if (sel->t == Value::Lst) { for (const Value &x : sel->items()) if (x.number(d)) indices.push_back(std::lround(d)); }
                else if (sel->t == Value::Rng) { for (const Value &x : iterable(*sel)) if (x.number(d)) indices.push_back(std::lround(d)); }
                std::vector<Node> picked;
                for (long i : indices)
                    if (i >= 0 && i < static_cast<long>(ctx->stmts.size())) {
                        std::vector<Node> r = evalStmt(ctx->stmts[i], dynamicCallScope(ctx->env, scope));
                        picked.insert(picked.end(), r.begin(), r.end());
                    }
                return picked;
            }
            std::vector<Node> all;
            for (const SP &s : ctx->stmts) {
                std::vector<Node> r = evalStmt(s, dynamicCallScope(ctx->env, scope));
                all.insert(all.end(), r.begin(), r.end());
            }
            return all;
        }
        if (name == "echo") { recordEcho(args, env); return children(kids, scope); }
        if (name == "assert") { checkAssert(b, line); return children(kids, scope); }

        if (name == "cube") {
            bool c = b.boolean(1, "center", false);
            double dx = 1, dy = 1, dz = 1;
            if (const Value *sz = b.get(0, {"size"})) {
                double n;
                if (sz->number(n)) { dx = dy = dz = n; }
                else if (sz->t == Value::Lst) {
                    const List &v = sz->items();
                    dx = v.size() > 0 && v[0].hasNumber() ? v[0].n : 1;
                    dy = v.size() > 1 && v[1].hasNumber() ? v[1].n : 1;
                    dz = v.size() > 2 && v[2].hasNumber() ? v[2].n : 1;
                }
            }
            ShapeP s = box(be->box(dx, dy, dz, c));
            return s->isEmpty() ? std::vector<Node>{} : std::vector<Node>{leaf(s, "cube")};
        }
        if (name == "sphere") {
            double r, d;
            if (b.namedNumber("d", d)) r = d * 0.5;
            else r = b.number(0, {"r"}, 1.0);
            ShapeP s = box(be->sphere(r, curvedSegments(r, scope)));
            return s->isEmpty() ? std::vector<Node>{} : std::vector<Node>{leaf(s, "sphere")};
        }
        if (name == "cylinder") {
            double h = b.number(0, {"h"}, 1.0);
            const List &P = b.positional;
            bool thirdIsBool = P.size() == 3 && P[2].t == Value::Bool;
            double d, baseR = 1.0;
            if (b.namedNumber("d", d)) baseR = d * 0.5;
            else if (b.namedNumber("r", d)) baseR = d;
            else if (P.size() >= 2 && (P.size() < 3 || thirdIsBool) && P[1].number(d)) baseR = d;
            double r1 = baseR, r2 = baseR;
            if (b.namedNumber("d1", d)) r1 = d * 0.5;
            else if (b.namedNumber("r1", d)) r1 = d;
            else if (P.size() >= 3 && !thirdIsBool && P[1].number(d)) r1 = d;
            if (b.namedNumber("d2", d)) r2 = d * 0.5;
            else if (b.namedNumber("r2", d)) r2 = d;
            else if (P.size() >= 3 && !thirdIsBool && P[2].number(d)) r2 = d;
            bool centered;
            auto it = b.named.find("center");
            if (it != b.named.end()) centered = it->second.isTruthy();
            else centered = thirdIsBool ? P[2].isTruthy() : (P.size() >= 4 ? P[3].isTruthy() : false);
            ShapeP s = box(be->cylinder(h, r1, r2, centered, curvedSegments(std::max(r1, r2), scope)));
            return s->isEmpty() ? std::vector<Node>{} : std::vector<Node>{leaf(s, "cylinder")};
        }
        if (name == "polyhedron") {
            const Value *pv = b.get(0, {"points"}), *fv = b.get(1, {"faces", "triangles"});
            if (!pv || pv->t != Value::Lst || !fv || fv->t != Value::Lst) return {};
            std::vector<double> pts;
            for (const Value &item : pv->items()) {
                if (item.t != Value::Lst || item.items().size() < 3) return {};
                for (int k = 0; k < 3; ++k) { double v = 0; item.items()[k].number(v); pts.push_back(v); }
            }
            std::vector<int> idx, cnt;
            for (const Value &face : fv->items()) {
                if (face.t != Value::Lst || face.items().size() < 3) continue;
                cnt.push_back(static_cast<int>(face.items().size()));
                for (const Value &v : face.items()) { double x = 0; v.number(x); idx.push_back(static_cast<int>(std::lround(x))); }
            }
            ShapeP s = box(be->polyhedron(pts, static_cast<int>(pv->items().size()), idx, cnt));
            return s->isEmpty() ? std::vector<Node>{} : std::vector<Node>{leaf(s, "polyhedron")};
        }
        if (name == "circle") {
            double r, d;
            if (b.namedNumber("d", d)) r = d * 0.5;
            else r = b.number(0, {"r"}, 1.0);
            ShapeP s = box(be->circle(r, curvedSegments(r, scope)));
            return s->isEmpty() ? std::vector<Node>{} : std::vector<Node>{leaf(s, "circle")};
        }
        if (name == "square") {
            bool c = b.boolean(1, "center", false);
            double dx = 1, dy = 1;
            if (const Value *sz = b.get(0, {"size"})) {
                double n;
                if (sz->number(n)) { dx = dy = n; }
                else if (sz->t == Value::Lst) {
                    const List &v = sz->items();
                    dx = v.size() > 0 && v[0].hasNumber() ? v[0].n : 1;
                    dy = v.size() > 1 && v[1].hasNumber() ? v[1].n : 1;
                }
            }
            ShapeP s = box(be->square(dx, dy, c));
            return s->isEmpty() ? std::vector<Node>{} : std::vector<Node>{leaf(s, "square")};
        }
        if (name == "polygon") {
            const Value *pv = b.get(0, {"points"});
            if (!pv || pv->t != Value::Lst) return {};
            std::vector<double> pts;
            for (const Value &item : pv->items()) {
                if (item.t != Value::Lst || item.items().size() < 2) return {};
                for (int k = 0; k < 2; ++k) { double v = 0; item.items()[k].number(v); pts.push_back(v); }
            }
            int count = static_cast<int>(pv->items().size());
            const Value *paths = b.get(1, {"paths"});
            ShapeP s;
            if (paths && paths->t == Value::Lst && !paths->items().empty()) {
                std::vector<int> idx, cnt;
                const List &rp = paths->items();
                if (rp[0].t == Value::Lst) {
                    for (const Value &ring : rp) {
                        if (ring.t != Value::Lst || ring.items().size() < 3) continue;
                        cnt.push_back(static_cast<int>(ring.items().size()));
                        for (const Value &v : ring.items()) { double x = 0; v.number(x); idx.push_back(static_cast<int>(std::lround(x))); }
                    }
                } else {
                    cnt.push_back(static_cast<int>(rp.size()));
                    for (const Value &v : rp) { double x = 0; v.number(x); idx.push_back(static_cast<int>(std::lround(x))); }
                }
                s = box(be->polygon(pts, count, &idx, &cnt, false));
            } else {
                s = box(be->polygon(pts, count, nullptr, nullptr, false));
            }
            return s->isEmpty() ? std::vector<Node>{} : std::vector<Node>{leaf(s, "polygon")};
        }
        if (name == "text") {
            const Value *tv = b.get(0, {"text", "t"});
            std::string content = tv ? (tv->t == Value::Str ? tv->s : display(*tv)) : "";
            double size = b.number(1, {"size"}, 10.0);
            const Value *fv = b.get(2, {"font"}), *hv = b.get(3, {"halign"}), *vv = b.get(4, {"valign"});
            std::string font = fv && fv->t == Value::Str ? fv->s : "";
            std::string h = hv && hv->t == Value::Str ? hv->s : "left";
            std::string v = vv && vv->t == Value::Str ? vv->s : "baseline";
            double spacing = b.number(5, {"spacing"}, 1.0);
            ShapeP s = text2D(content, size, font, h, v, spacing);
            if (!s || s->isEmpty()) return {};
            return {leaf(s, "text")};
        }
        if (name == "import") {
            const Value *fv = b.get(0, {"file"});
            if (!fv || fv->t != Value::Str || fv->s.empty()) return {};
            fs::path f = resolveSibling(fv->s, folder);
            ShapeP s = importGeometry(f);
            if (s->isEmpty()) return {};
            return {leaf(s, f.stem().u8string())};
        }
        if (name == "linear_extrude") {
            std::vector<Node> cn = children(kids, scope);
            if (cn.empty()) return {};
            ShapeP base = combine(cn, 0);
            double h = b.number(0, {"height"}, 100.0);
            bool c = b.boolean(1, "center", false);
            double twist = b.number(3, {"twist"}, 0.0);
            int slices = static_cast<int>(std::lround(b.number(4, {"slices"}, 0.0)));
            double sx = 1, sy = 1;
            if (const Value *sc = b.get(5, {"scale"})) {
                double n;
                if (sc->number(n)) { sx = sy = n; }
                else if (sc->t == Value::Lst) {
                    const List &v = sc->items();
                    sx = v.size() > 0 && v[0].hasNumber() ? v[0].n : 1;
                    sy = v.size() > 1 && v[1].hasNumber() ? v[1].n : sx;
                }
            }
            ShapeP s = box(be->linearExtrude(base->p, h, c, twist, sx, sy, slices));
            if (s->isEmpty()) return {};
            return {leaf(s, "linear_extrude", firstColor(cn))};
        }
        if (name == "rotate_extrude") {
            std::vector<Node> cn = children(kids, scope);
            if (cn.empty()) return {};
            ShapeP base = combine(cn, 0);
            double angle = b.number(0, {"angle"}, 360.0);
            ShapeP s = box(be->rotateExtrude(base->p, angle, explicitSegments(scope)));
            if (s->isEmpty()) return {};
            return {leaf(s, "rotate_extrude", firstColor(cn))};
        }
        if (name == "offset") {
            std::vector<Node> cn = children(kids, scope);
            if (cn.empty()) return {};
            ShapeP base = combine(cn, 0);
            bool round;
            double delta, d;
            if (b.namedNumber("r", d)) { delta = d; round = true; }
            else if (b.namedNumber("delta", d)) { delta = d; round = false; }
            else { delta = b.number(0, {"r"}, 0); round = true; }
            int segs = round ? curvedSegments(std::fabs(delta), scope) : 0;
            ShapeP s = box(be->offset(base->p, delta, round, segs));
            if (s->isEmpty()) return {};
            return {leaf(s, "offset", firstColor(cn))};
        }
        if (name == "projection") {
            std::vector<Node> cn = children(kids, scope);
            if (cn.empty()) return {};
            ShapeP base = combine(cn, 0);
            ShapeP s = box(be->projection(base->p, b.boolean(0, "cut", false)));
            if (s->isEmpty()) return {};
            return {leaf(s, "projection", firstColor(cn))};
        }
        if (name == "translate") {
            std::vector<Node> cn = children(kids, scope);
            double v[3];
            vector3(b.get(0, {"v"}), 0, 0, 0, v);
            double m[16] = {1, 0, 0, v[0], 0, 1, 0, v[1], 0, 0, 1, v[2], 0, 0, 0, 1};
            return transformNodes(cn, m);
        }
        if (name == "scale") {
            std::vector<Node> cn = children(kids, scope);
            double s[3] = {1, 1, 1}, n;
            if (const Value *v = b.get(0, {"v"})) {
                if (v->number(n)) { s[0] = s[1] = s[2] = n; }
                else vector3(v, 1, 1, 1, s);
            }
            double m[16] = {s[0], 0, 0, 0, 0, s[1], 0, 0, 0, 0, s[2], 0, 0, 0, 0, 1};
            return transformNodes(cn, m);
        }
        if (name == "mirror") {
            std::vector<Node> cn = children(kids, scope);
            double v[3];
            vector3(b.get(0, {"v"}), 1, 0, 0, v);
            double len2 = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
            if (!(len2 > 1e-12)) return cn;
            double l = std::sqrt(len2), nx = v[0] / l, ny = v[1] / l, nz = v[2] / l;
            double m[16] = {1 - 2 * nx * nx, -2 * nx * ny, -2 * nx * nz, 0,
                            -2 * ny * nx, 1 - 2 * ny * ny, -2 * ny * nz, 0,
                            -2 * nz * nx, -2 * nz * ny, 1 - 2 * nz * nz, 0,
                            0, 0, 0, 1};
            return transformNodes(cn, m);
        }
        if (name == "rotate") {
            std::vector<Node> cn = children(kids, scope);
            double m[16];
            rotation(b, m);
            return transformNodes(cn, m);
        }
        if (name == "multmatrix") {
            std::vector<Node> cn = children(kids, scope);
            const Value *mv = b.get(0, {"m"});
            if (!mv || mv->t != Value::Lst || mv->items().size() < 3) return cn;
            double m[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
            const List &rows = mv->items();
            for (size_t r = 0; r < std::min<size_t>(rows.size(), 3); ++r)
                if (rows[r].t == Value::Lst) {
                    const List &cols = rows[r].items();
                    for (size_t c = 0; c < std::min<size_t>(cols.size(), 4); ++c) cols[c].number(m[r * 4 + c]);
                }
            return transformNodes(cn, m);
        }
        if (name == "color") {
            std::vector<Node> cn = children(kids, scope);
            int c = parseColor(b);
            if (c < 0) return cn;
            for (Node &n : cn) applyColor(c, n);
            return cn;
        }
        if (name == "union") {
            std::vector<Node> cn = children(kids, scope), active, bg;
            split(cn, active, bg);
            if (active.empty()) return bg;
            if (active.size() == 1) return plus(active, bg);
            Node g;
            g.name = "union";
            for (const Node &n : active) g.root = g.root || n.root;
            g.children = active;
            return plus({g}, bg);
        }
        if (name == "render") {
            std::vector<Node> cn = children(kids, scope), active, bg;
            split(cn, active, bg);
            if (active.empty()) return bg;
            ShapeP s = combine(active, 0);
            std::vector<Node> out;
            if (!s->isEmpty()) out.push_back(leaf(s, "render", firstColor(active)));
            return plus(out, bg);
        }
        if (name == "difference") {
            std::vector<Node> cn = children(kids, scope), active, ignore, bg;
            split(cn, active, ignore);
            collectBackground(cn, bg);
            if (active.empty()) return bg;
            const Node &first = active[0];
            if (active.size() == 1) return plus({first}, bg);
            ShapeP base = combine({first}, 0);
            if (base->isEmpty()) return bg;
            std::vector<ShapeP> tools;
            collectLeaves(std::vector<Node>(active.begin() + 1, active.end()), tools);
            int color = first.color >= 0 ? first.color : firstColor({first});
            if (tools.empty()) return plus({leaf(base, "difference", color)}, bg);
            std::vector<ShapeP> all{base};
            all.insert(all.end(), tools.begin(), tools.end());
            ShapeP s = booleanBox(1, all);
            std::vector<Node> out;
            if (!s->isEmpty()) out.push_back(leaf(s, "difference", color));
            return plus(out, bg);
        }
        if (name == "intersection") {
            std::vector<Node> cn = children(kids, scope), active, ignore, bg;
            split(cn, active, ignore);
            collectBackground(cn, bg);
            if (active.empty()) return bg;
            std::vector<ShapeP> shapes;
            for (const Node &n : active) {
                ShapeP s = combine({n}, 0);
                if (s->isEmpty()) return bg;
                shapes.push_back(s);
            }
            ShapeP s = booleanBox(2, shapes);
            std::vector<Node> out;
            if (!s->isEmpty()) out.push_back(leaf(s, "intersection", firstColor(active)));
            return plus(out, bg);
        }
        if (name == "hull") {
            std::vector<Node> cn = children(kids, scope), active, bg;
            split(cn, active, bg);
            std::vector<ShapeP> leaves;
            collectLeaves(active, leaves);
            if (leaves.empty()) return {};
            std::vector<void *> raw;
            for (const ShapeP &l : leaves) raw.push_back(l->p);
            ShapeP s = box(be->hull(raw));
            if (s->isEmpty()) return {};
            return {leaf(s, "hull", firstColor(active))};
        }
        if (name == "minkowski") {
            std::vector<Node> all = children(kids, scope), cn, bg;
            split(all, cn, bg);
            if (cn.empty()) return {};
            ShapeP acc = combine({cn[0]}, 0);
            for (size_t i = 1; i < cn.size(); ++i) {
                ShapeP rhs = combine({cn[i]}, 0);
                acc = box(be->minkowski(acc->p, rhs->p));
            }
            if (acc->isEmpty()) return {};
            return {leaf(acc, "minkowski", firstColor(cn))};
        }
        // An unknown module draws its children, so helper calls the reader doesn't know don't stop the file.
        return children(kids, scope);
    }

    /* Expressions */

    Value eval(const EP &e, const EnvP &env) {
        if (++exprSteps > maxExprSteps) fail("This OpenSCAD script exceeded the expression evaluation limit.");
        switch (e->k) {
        case Expr::Lit: return e->lit;
        case Expr::Var: return env->get(e->name);
        case Expr::Unary: {
            Value v = eval(e->a, env);
            double n;
            if (e->op == UPlus) return v.number(n) ? Value::num(n) : Value();
            if (e->op == UNeg) {
                if (v.number(n)) return Value::num(-n);
                if (v.t == Value::Lst) {
                    List out;
                    for (const Value &x : v.items()) out.push_back(x.number(n) ? Value::num(-n) : Value());
                    return Value::list(out);
                }
                return Value();
            }
            return Value::boolean(!v.isTruthy());
        }
        case Expr::Ternary: return eval(e->a, env).isTruthy() ? eval(e->b, env) : eval(e->c, env);
        case Expr::Binary: {
            if (e->op == BAnd) {
                if (!eval(e->a, env).isTruthy()) return Value::boolean(false);
                return Value::boolean(eval(e->b, env).isTruthy());
            }
            if (e->op == BOr) {
                if (eval(e->a, env).isTruthy()) return Value::boolean(true);
                return Value::boolean(eval(e->b, env).isTruthy());
            }
            Value l = eval(e->a, env);
            Value r = eval(e->b, env);
            return binary(e->op, l, r);
        }
        case Expr::Index: {
            Value base = eval(e->a, env);
            double d;
            if (!eval(e->b, env).number(d)) return Value();
            double ri = std::round(d);
            if (ri < 0 || ri > 1e15) return Value();
            size_t idx = static_cast<size_t>(ri);
            if (base.t == Value::Lst) return idx < base.items().size() ? base.items()[idx] : Value();
            if (base.t == Value::Str) {
                std::vector<uint32_t> cps = codePoints(base.s);
                if (idx >= cps.size()) return Value();
                std::string c;
                appendUTF8(c, cps[idx]);
                return Value::str(c);
            }
            if (base.t == Value::Rng) {
                if (idx == 0) return Value::num(base.n);
                if (idx == 1) return Value::num(base.step);
                if (idx == 2) return Value::num(base.end);
            }
            return Value();
        }
        case Expr::Member: {
            Value base = eval(e->a, env);
            if (base.t != Value::Lst) return Value();
            const List &it = base.items();
            if (e->name == "x") return !it.empty() ? it[0] : Value();
            if (e->name == "y") return it.size() > 1 ? it[1] : Value();
            if (e->name == "z") return it.size() > 2 ? it[2] : Value();
            return Value();
        }
        case Expr::Range: {
            double a, z, s = 1.0;
            if (!eval(e->a, env).number(a)) return Value();
            if (!eval(e->c, env).number(z)) return Value();
            if (e->b && !eval(e->b, env).number(s)) return Value();
            return Value::range(a, s, z);
        }
        case Expr::ListE: {
            List out;
            for (const LP &it : e->items) listItem(it, env, out);
            return Value::list(out);
        }
        case Expr::Let: {
            EnvP sub = childScope(env);
            for (const Binding &b : e->binds) sub->set(b.name, eval(b.e, sub));
            return eval(e->a, sub);
        }
        case Expr::Echo:
            recordEcho(e->args, env);
            return e->a ? eval(e->a, env) : Value();
        case Expr::Assert: {
            Bound b = callArgs(e->args, env);
            checkAssert(b, 0);
            return e->a ? eval(e->a, env) : Value();
        }
        case Expr::Call: return call(e->name, e->args, env);
        }
        return Value();
    }

    void listItem(const LP &it, const EnvP &env, List &out) {
        tick();
        switch (it->k) {
        case ListItem::E: out.push_back(eval(it->e, env)); break;
        case ListItem::Each: {
            Value v = eval(it->e, env);
            if (v.isUndef()) return;
            List ex = iterable(v);
            if (!ex.empty()) out.insert(out.end(), ex.begin(), ex.end());
            else if (v.t != Value::Lst) out.push_back(v);
            break;
        }
        case ListItem::Let: {
            EnvP sub = childScope(env);
            for (const Binding &b : it->b1) sub->set(b.name, eval(b.e, sub));
            listItem(it->body, sub, out);
            break;
        }
        case ListItem::If:
            if (eval(it->e, env).isTruthy()) listItem(it->body, childScope(env), out);
            else if (it->elseItem) listItem(it->elseItem, childScope(env), out);
            break;
        case ListItem::For:
            runFor(it->b1, 0, childScope(env), [&](const EnvP &loop) { listItem(it->body, loop, out); });
            break;
        case ListItem::CFor: {
            EnvP loop = childScope(env);
            for (const Binding &b : it->b1) loop->set(b.name, eval(b.e, loop));
            int guard = 0;
            while (eval(it->e, loop).isTruthy()) {
                tick();
                if (++guard > 10000) break;
                listItem(it->body, loop, out);
                std::vector<std::pair<std::string, Value>> next;
                for (const Binding &b : it->b2) next.emplace_back(b.name, eval(b.e, loop));
                for (auto &kv : next) loop->set(kv.first, kv.second);
            }
            break;
        }
        }
    }

    static bool compare(const Value &l, const Value &r, int &out) {
        double a, b;
        if (l.number(a) && r.number(b)) { out = a < b ? -1 : (a > b ? 1 : 0); return true; }
        if (l.t == Value::Str && r.t == Value::Str) { out = l.s < r.s ? -1 : (l.s > r.s ? 1 : 0); return true; }
        if (l.t == Value::Bool && r.t == Value::Bool) { int x = l.b, y = r.b; out = x < y ? -1 : (x > y ? 1 : 0); return true; }
        return false;
    }

    static Value binary(int op, const Value &l, const Value &r) {
        double a, b;
        int c;
        switch (op) {
        case BEq: return Value::boolean(l == r);
        case BNeq: return Value::boolean(l != r);
        case BLt: return Value::boolean(compare(l, r, c) && c < 0);
        case BLte: return Value::boolean(compare(l, r, c) && c <= 0);
        case BGt: return Value::boolean(compare(l, r, c) && c > 0);
        case BGte: return Value::boolean(compare(l, r, c) && c >= 0);
        case BAdd:
        case BSub:
            if (l.number(a) && r.number(b)) return Value::num(op == BAdd ? a + b : a - b);
            if (l.t == Value::Lst && r.t == Value::Lst) {
                size_t n = std::min(l.items().size(), r.items().size());
                List out;
                for (size_t i = 0; i < n; ++i) out.push_back(binary(op, l.items()[i], r.items()[i]));
                return Value::list(out);
            }
            return Value();
        case BMul: {
            if (l.number(a) && r.number(b)) return Value::num(a * b);
            if (l.number(a) && r.t == Value::Lst) {
                List out;
                for (const Value &x : r.items()) out.push_back(binary(BMul, Value::num(a), x));
                return Value::list(out);
            }
            if (l.t == Value::Lst && r.number(b)) {
                List out;
                for (const Value &x : l.items()) out.push_back(binary(BMul, x, Value::num(b)));
                return Value::list(out);
            }
            if (l.t == Value::Lst && r.t == Value::Lst && !l.items().empty() && !r.items().empty()) {
                const List &la = l.items(), &lb = r.items();
                auto allNum = [](const List &x) { return std::all_of(x.begin(), x.end(), [](const Value &v) { return v.hasNumber(); }); };
                if (la.size() == lb.size() && allNum(la) && allNum(lb)) {
                    double s = 0;
                    for (size_t i = 0; i < la.size(); ++i) s += la[i].n * lb[i].n;
                    return Value::num(s);
                }
                if (la[0].t == Value::Lst && allNum(lb)) {
                    List out;
                    for (const Value &row : la) {
                        if (row.t != Value::Lst || row.items().size() != lb.size()) return Value();
                        double s = 0;
                        for (size_t i = 0; i < lb.size(); ++i) { double x = 0; row.items()[i].number(x); s += x * lb[i].n; }
                        out.push_back(Value::num(s));
                    }
                    return Value::list(out);
                }
            }
            return Value();
        }
        case BDiv:
            if (l.number(a) && r.number(b)) return b == 0 ? Value() : Value::num(a / b);
            if (l.t == Value::Lst && r.number(b) && b != 0) {
                List out;
                for (const Value &x : l.items()) out.push_back(binary(BDiv, x, Value::num(b)));
                return Value::list(out);
            }
            return Value();
        case BMod:
            if (l.number(a) && r.number(b) && b != 0) return Value::num(std::fmod(a, b));
            return Value();
        case BPow:
            if (l.number(a) && r.number(b)) {
                double p = std::pow(a, b);
                return std::isfinite(p) ? Value::num(p) : Value();
            }
            return Value();
        }
        return Value();
    }

    static std::vector<double> numericArgs(const Bound &b) {
        std::vector<double> out;
        double d;
        if (b.positional.size() == 1 && b.positional[0].t == Value::Lst) {
            for (const Value &v : b.positional[0].items()) if (v.number(d)) out.push_back(d);
        } else {
            for (const Value &v : b.positional) if (v.number(d)) out.push_back(d);
        }
        return out;
    }

    Value call(const std::string &name, const std::vector<Arg> &args, const EnvP &env) {
        if (depth >= maxDepth) fail("OpenSCAD function recursion limit exceeded at \xE2\x80\x98" + name + "\xE2\x80\x99.");
        struct Depth { int &d; explicit Depth(int &x) : d(x) { ++d; } ~Depth() { --d; } } guard(depth);
        if (auto f = env->func(name)) {
            EnvP c = dynamicCallScope(f->lex, env);
            Bound b = callArgs(args, env, c);
            for (size_t i = 0; i < f->params.size(); ++i) {
                const Param &p = f->params[i];
                auto it = b.named.find(p.name);
                if (it != b.named.end()) c->set(p.name, it->second);
                else if (i < b.positional.size()) c->set(p.name, b.positional[i]);
                else if (p.def) c->set(p.name, eval(p.def, c));
                else c->set(p.name, Value());
            }
            return eval(f->body, c);
        }
        Bound b = callArgs(args, env);
        const double d2r = kPi / 180.0, r2d = 180.0 / kPi;
        double x, y;
        auto num0 = [&](double &out) { const Value *v = b.get(0); return v && v->number(out); };
        auto num1 = [&](double &out) { const Value *v = b.get(1); return v && v->number(out); };
        if (name == "sin") return num0(x) ? Value::num(std::sin(x * d2r)) : Value();
        if (name == "cos") return num0(x) ? Value::num(std::cos(x * d2r)) : Value();
        if (name == "tan") return num0(x) ? Value::num(std::tan(x * d2r)) : Value();
        if (name == "asin") return num0(x) && x >= -1 && x <= 1 ? Value::num(std::asin(x) * r2d) : Value();
        if (name == "acos") return num0(x) && x >= -1 && x <= 1 ? Value::num(std::acos(x) * r2d) : Value();
        if (name == "atan") return num0(x) ? Value::num(std::atan(x) * r2d) : Value();
        if (name == "atan2") return num0(y) && num1(x) ? Value::num(std::atan2(y, x) * r2d) : Value();
        if (name == "abs") return num0(x) ? Value::num(std::fabs(x)) : Value();
        if (name == "sign") return num0(x) ? Value::num(x > 0 ? 1 : (x < 0 ? -1 : 0)) : Value();
        if (name == "ceil") return num0(x) ? Value::num(std::ceil(x)) : Value();
        if (name == "floor") return num0(x) ? Value::num(std::floor(x)) : Value();
        if (name == "round") return num0(x) ? Value::num(std::round(x)) : Value();
        if (name == "sqrt") return num0(x) && x >= 0 ? Value::num(std::sqrt(x)) : Value();
        if (name == "exp") return num0(x) ? Value::num(std::exp(x)) : Value();
        if (name == "ln") return num0(x) && x > 0 ? Value::num(std::log(x)) : Value();
        if (name == "log") {
            if (num0(x) && num1(y) && x > 0 && y > 0) return Value::num(std::log(y) / std::log(x));
            return num0(x) && x > 0 ? Value::num(std::log10(x)) : Value();
        }
        if (name == "pow") {
            if (!(num0(x) && num1(y))) return Value();
            double p = std::pow(x, y);
            return std::isfinite(p) ? Value::num(p) : Value();
        }
        if (name == "min" || name == "max") {
            std::vector<double> n = numericArgs(b);
            if (n.empty()) return Value();
            return Value::num(name == "min" ? *std::min_element(n.begin(), n.end()) : *std::max_element(n.begin(), n.end()));
        }
        if (name == "norm") {
            const Value *v = b.get(0);
            if (!v || v->t != Value::Lst) return Value();
            double s = 0;
            for (const Value &it : v->items()) { if (!it.number(x)) return Value(); s += x * x; }
            return Value::num(std::sqrt(s));
        }
        if (name == "cross") {
            const Value *a = b.get(0), *c = b.get(1);
            if (!a || !c || a->t != Value::Lst || c->t != Value::Lst) return Value();
            const List &p = a->items(), &q = c->items();
            auto allNum = [](const List &l) { return std::all_of(l.begin(), l.end(), [](const Value &v) { return v.hasNumber(); }); };
            if (p.size() == 3 && q.size() == 3 && allNum(p) && allNum(q))
                return Value::list({Value::num(p[1].n * q[2].n - p[2].n * q[1].n), Value::num(p[2].n * q[0].n - p[0].n * q[2].n),
                                    Value::num(p[0].n * q[1].n - p[1].n * q[0].n)});
            if (p.size() == 2 && q.size() == 2 && allNum(p) && allNum(q)) return Value::num(p[0].n * q[1].n - p[1].n * q[0].n);
            return Value();
        }
        if (name == "len") {
            const Value *v = b.get(0);
            if (v && v->t == Value::Lst) return Value::num(static_cast<double>(v->items().size()));
            if (v && v->t == Value::Str) return Value::num(static_cast<double>(codePoints(v->s).size()));
            return Value();
        }
        if (name == "concat") {
            List out;
            for (const Value &a : b.positional) {
                if (a.t == Value::Lst) out.insert(out.end(), a.items().begin(), a.items().end());
                else out.push_back(a);
            }
            return Value::list(out);
        }
        if (name == "str") {
            std::string s;
            for (const Value &a : b.positional) s += display(a);
            return Value::str(s);
        }
        if (name == "chr") {
            std::string s;
            auto add = [&](const Value &v) {
                double n;
                if (v.number(n) && n >= 0) {
                    double r = std::round(n);
                    if (r <= 0x10FFFF && !(r >= 0xD800 && r <= 0xDFFF)) appendUTF8(s, static_cast<uint32_t>(r));
                }
            };
            for (const Value &a : b.positional) {
                if (a.t == Value::Lst) { for (const Value &it : a.items()) add(it); }
                else add(a);
            }
            return Value::str(s);
        }
        if (name == "ord") {
            const Value *v = b.get(0);
            if (v && v->t == Value::Str && !v->s.empty()) return Value::num(static_cast<double>(codePoints(v->s)[0]));
            return Value();
        }
        if (name == "lookup") {
            const Value *t = b.get(1);
            if (!num0(x) || !t || t->t != Value::Lst) return Value();
            std::vector<std::pair<double, double>> pairs;
            for (const Value &r : t->items()) {
                double k, v;
                if (r.t == Value::Lst && r.items().size() >= 2 && r.items()[0].number(k) && r.items()[1].number(v)) pairs.emplace_back(k, v);
            }
            std::stable_sort(pairs.begin(), pairs.end(), [](const auto &p, const auto &q) { return p.first < q.first; });
            if (pairs.empty()) return Value();
            if (x <= pairs.front().first) return Value::num(pairs.front().second);
            if (x >= pairs.back().first) return Value::num(pairs.back().second);
            for (size_t i = 0; i + 1 < pairs.size(); ++i) {
                double k0 = pairs[i].first, v0 = pairs[i].second, k1 = pairs[i + 1].first, v1 = pairs[i + 1].second;
                if (x >= k0 && x <= k1) {
                    double t2 = k1 == k0 ? 0 : (x - k0) / (k1 - k0);
                    return Value::num(v0 + t2 * (v1 - v0));
                }
            }
            return Value();
        }
        if (name == "rands") {
            double lo, hi, cnt, seed;
            const Value *v2 = b.get(2), *v3 = b.get(3);
            if (!num0(lo) || !num1(hi) || !v2 || !v2->number(cnt)) return Value();
            if (v3 && v3->number(seed)) {
                double s = std::max(std::min(seed * 1000, 9.2e18), -9.2e18);
                rng = static_cast<uint64_t>(static_cast<int64_t>(s)) ^ 0x9E3779B97F4A7C15ULL;
                if (rng == 0) rng = 1;
            }
            long count = std::min(std::max(std::lround(std::min(std::max(cnt, -1e9), 1e9)), 0L), 10000L);
            List out;
            for (long i = 0; i < count; ++i) {
                rng ^= rng << 13;
                rng ^= rng >> 7;
                rng ^= rng << 17;
                double u = static_cast<double>(rng & 0x1FFFFFFFFFFFFFULL) / static_cast<double>(0x1FFFFFFFFFFFFFULL);
                out.push_back(Value::num(lo + u * (hi - lo)));
            }
            return Value::list(out);
        }
        if (name == "is_undef") return Value::boolean(b.positional.empty() || b.positional[0].isUndef());
        if (name == "is_bool") { const Value *v = b.get(0); return Value::boolean(v && v->t == Value::Bool); }
        if (name == "is_num") { const Value *v = b.get(0); return Value::boolean(v && v->hasNumber()); }
        if (name == "is_string") { const Value *v = b.get(0); return Value::boolean(v && v->t == Value::Str); }
        if (name == "is_list") { const Value *v = b.get(0); return Value::boolean(v && v->t == Value::Lst); }
        if (name == "version") return Value::list({Value::num(2024), Value::num(1), Value::num(0)});
        if (name == "version_num") return Value::num(20240100);
        return Value();
    }
};

/* ---------- Commands ---------- */

FILE *openWrite(const std::string &path) {
#ifdef _WIN32
    return _wfopen(fs::u8path(path).wstring().c_str(), L"wb");
#else
    return std::fopen(path.c_str(), "wb");
#endif
}

bool writeText(const std::string &path, const std::string &text) {
    FILE *f = openWrite(path);
    if (!f) return false;
    bool ok = std::fwrite(text.data(), 1, text.size(), f) == text.size();
    ok = std::fclose(f) == 0 && ok;
    return ok;
}

std::string consoleJSON(const std::vector<std::string> &lines) {
    std::string o = "[";
    for (size_t i = 0; i < lines.size(); ++i) { if (i) o += ","; o += jsonString(lines[i]); }
    return o + "]";
}

void writeInfo(const std::string &info, const std::string &params, const std::vector<std::string> &console, const std::string &error,
               const std::string &extra = "") {
    std::string o = "{\"params\":" + (params.empty() ? std::string("[]") : params) + ",\"console\":" + consoleJSON(console) +
                    ",\"error\":" + (error.empty() ? std::string("null") : jsonString(error));
    if (!extra.empty()) o += "," + extra;
    o += "}";
    writeText(info, o);
}

std::string friendly(const std::exception &e) {
    if (dynamic_cast<const std::bad_alloc *>(&e)) return "There isn\xE2\x80\x99t enough memory to build this OpenSCAD model.";
    return std::string("This OpenSCAD file could not be rendered: ") + e.what();
}

struct Rendered {
    void *scene = nullptr;
    Backend *be = nullptr;
    ~Rendered() { if (scene) be->sceneFree(scene); }
};

std::vector<std::string> run(Backend &be, const std::string &file, const std::string &source, const std::map<std::string, Value> &set,
                             bool preview, Rendered &out) {
    std::vector<SP> program = parseProgram(source);
    Evaluator ev(&be, fs::u8path(file).parent_path(), set, preview);
    out.be = &be;
    out.scene = ev.buildScene(program);
    return ev.console;
}

bool writeSTL(const std::string &path, const CADMesh *m) {
    long tris = m->triangleFloats / 9;
    if (tris <= 0) fail("This OpenSCAD model has no 3D triangles to export as STL.");
    if (static_cast<unsigned long long>(tris) > 0xFFFFFFFFULL) fail("This model has too many triangles for binary STL.");
    FILE *f = openWrite(path);
    if (!f) fail("Couldn\xE2\x80\x99t create the STL file.");
    char header[80] = {0};
    const char *title = "NewExplorer OpenSCAD Binary STL";
    std::memcpy(header, title, std::strlen(title));
    std::fwrite(header, 1, 80, f);
    uint32_t n = static_cast<uint32_t>(tris);
    unsigned char nb[4] = {static_cast<unsigned char>(n), static_cast<unsigned char>(n >> 8), static_cast<unsigned char>(n >> 16),
                           static_cast<unsigned char>(n >> 24)};
    std::fwrite(nb, 1, 4, f);
    std::vector<unsigned char> buf;
    buf.reserve(50 * 4096);
    auto putF = [&](float v) {
        uint32_t u;
        std::memcpy(&u, &v, 4);
        for (int k = 0; k < 4; ++k) buf.push_back(static_cast<unsigned char>(u >> (8 * k)));
    };
    const float *p = m->triangles;
    for (long t = 0; t < tris; ++t, p += 9) {
        float ux = p[3] - p[0], uy = p[4] - p[1], uz = p[5] - p[2], vx = p[6] - p[0], vy = p[7] - p[1], vz = p[8] - p[2];
        float nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
        float len = std::sqrt(nx * nx + ny * ny + nz * nz);
        if (len > 0) { nx /= len; ny /= len; nz /= len; }
        putF(nx); putF(ny); putF(nz);
        for (int k = 0; k < 9; ++k) putF(p[k]);
        buf.push_back(0);
        buf.push_back(0);
        if (buf.size() >= 50 * 4096) { std::fwrite(buf.data(), 1, buf.size(), f); buf.clear(); }
    }
    if (!buf.empty()) std::fwrite(buf.data(), 1, buf.size(), f);
    bool ok = std::ferror(f) == 0;
    ok = std::fclose(f) == 0 && ok;
    if (!ok) fail("Couldn\xE2\x80\x99t write the STL file. The disk may be full.");
    return true;
}

} // namespace

int scadPreview(const std::string &file, const std::string &answer, const std::string &info, const std::string &setFile, long most) {
    std::string params;
    std::vector<std::string> console;
    try {
        std::string source = loadText(file);
        params = paramsJSON(customizerParameters(source));
        std::map<std::string, Value> set = readOverrides(setFile);
        FastBackend be;
        Rendered r;
        console = run(be, file, source, set, true, r);
        CADMesh *m = SCADFastSceneToMesh(static_cast<SCADFastScene *>(r.scene), most, nullptr);
        if (!m) fail("There isn\xE2\x80\x99t enough memory to build this OpenSCAD model.");
        int status = m->status;
        writeAnswer(answer, m);
        CADMeshFree(m);
        std::string err;
        if (status == 2) err = "This OpenSCAD file draws nothing in 3D.";
        else if (status == 3) err = "This model has too many triangles to show here (over 6 million).";
        else if (status == 4) err = "There isn\xE2\x80\x99t enough memory to build this OpenSCAD model.";
        else if (status != 0) err = "This OpenSCAD file could not be rendered.";
        writeInfo(info, params, console, err);
        return status;
    } catch (const Err &e) {
        writeAnswer(answer, nullptr);
        writeInfo(info, params, console, e.msg);
        return 1;
    } catch (const std::exception &e) {
        writeAnswer(answer, nullptr);
        writeInfo(info, params, console, friendly(e));
        return 1;
    }
}

int scadExport(const std::string &file, const std::string &format, const std::string &out, const std::string &info,
               const std::string &setFile) {
    std::vector<std::string> console;
    try {
        std::string source = loadText(file);
        std::map<std::string, Value> set = readOverrides(setFile);
        if (format == "stl") {
            FastBackend be;
            Rendered r;
            console = run(be, file, source, set, false, r);
            CADMesh *m = SCADFastSceneToMesh(static_cast<SCADFastScene *>(r.scene), 100000000L, nullptr);
            if (!m) fail("There isn\xE2\x80\x99t enough memory to build this OpenSCAD model.");
            if (m->status != 0 && m->status != 2) { CADMeshFree(m); fail("This OpenSCAD file could not be rendered."); }
            try { writeSTL(out, m); } catch (...) { CADMeshFree(m); throw; }
            CADMeshFree(m);
        } else {
            BRepBackend be;
            Rendered r;
            console = run(be, file, source, set, false, r);
            char err[512] = {0};
            int code = SCADSceneExportSTEP(static_cast<SCADScene *>(r.scene), out.c_str(), nullptr, err, sizeof err);
            if (code != 0) fail(err[0] ? std::string(err) : std::string("Could not export the STEP file."));
        }
        writeInfo(info, "", console, "");
        return 0;
    } catch (const Err &e) {
        writeInfo(info, "", console, e.msg);
        return 1;
    } catch (const std::exception &e) {
        writeInfo(info, "", console, friendly(e));
        return 1;
    }
}

int scadSave(const std::string &file, const std::string &setFile, const std::string &out, const std::string &info) {
    try {
        std::string source = loadText(file);
        std::vector<Parameter> params = customizerParameters(source);
        std::map<std::string, Value> set = readOverrides(setFile);
        std::vector<std::pair<size_t, std::pair<size_t, std::string>>> edits;
        for (const Parameter &p : params) {
            auto it = set.find(p.name);
            if (it == set.end() || it->second == p.def) continue;
            if (p.start + p.length > source.size()) continue;
            edits.push_back({p.start, {p.length, literalSource(it->second)}});
        }
        std::sort(edits.begin(), edits.end(), [](const auto &a, const auto &b) { return a.first > b.first; });
        for (const auto &e : edits) source.replace(e.first, e.second.first, e.second.second);
        if (!writeText(out, source)) fail("Couldn\xE2\x80\x99t write the OpenSCAD file. The disk may be full.");
        writeInfo(info, "", {}, "", "\"changed\":" + std::to_string(edits.size()));
        return 0;
    } catch (const Err &e) {
        writeInfo(info, "", {}, e.msg);
        return 1;
    }
}

// Scripts that use most of the language, checked against what OpenSCAD itself draws.
int scadSelfTest(const std::string &dir) {
    struct Case {
        const char *name, *source;
        double wantX, wantY, wantZ; // the model's size
        int wantParams;
        const char *wantEcho;
    };
    const Case cases[] = {
        {"plate", "// Plate width\nwidth = 40; // [10:100]\nholes = 3; // [1, 2, 3, 4]\n/* [Hidden] */\nfn = 32;\n"
                  "module plate(w) { difference() { cube([w, 20, 4]); for (i = [0:holes-1]) translate([8 + i * 10, 10, -1]) cylinder(h = 6, d = 5, $fn = fn); } }\n"
                  "plate(width); echo(total = width * 2);\n",
         40, 20, 4, 2, "ECHO: total = 80"},
        {"extrude", "linear_extrude(height = 10, twist = 0) offset(r = 2) square([10, 6], center = true);\n"
                    "translate([30, 0, 0]) rotate_extrude($fn = 48) translate([8, 0]) circle(r = 2);",
         47, 20, 12, 0, nullptr},
        {"functions", "function sq(x) = x * x;\npts = [for (i = [0:3]) [i * 5, sq(i)]];\n"
                      "polygon_pts = concat([[0, 0]], pts, [[15, 0]]);\n"
                      "linear_extrude(3) polygon(polygon_pts);\necho(len(pts), str(\"n=\", pts[3][1]), max([4, 9, 2]));",
         15, 9, 3, 0, "ECHO: 4, \"n=9\", 9"},
        {"hull", "hull() { cube(10); translate([20, 0, 0]) sphere(r = 5, $fn = 24); }\n"
                 "intersection() { translate([0, 30, 0]) cube(10); translate([5, 35, 5]) sphere(8); }",
         25, 45, 15, 0, nullptr},
        // The iPhone app's own OpenSCAD tests (Tests/SCADTests.swift, Tests/Build32RegressionTests.swift).
        {"parametric", "/* [Dimensions] */\n// Plate outer width\nwidth = 40; // [20:2:100]\ndepth = 20; // [10:60]\n"
                       "hole_style = \"hex\"; // [round, hex]\nwith_ring = true;\n\n/* [Hidden] */\nsecret_clearance = 0.2;\n$fn = 48;\n\n"
                       "inner_span = width - 16;\n\nfunction half(x) = x / 2;\n\n"
                       "module mirror_x() { children(); mirror([1, 0, 0]) children(); }\n"
                       "module mounting_plate() { color(\"steelblue\") difference() { linear_extrude(height = 6) offset(r = 3) "
                       "square([width - 6, depth - 6], center = true); translate([0, 0, -1]) cylinder(h = 9, d = 8); mirror_x() "
                       "translate([half(inner_span), 0, 3]) cylinder(h = 4, r = 3, $fn = hole_style == \"hex\" ? 6 : 32); } }\n"
                       "module top_ring() { if (with_ring) { color(\"#ee5522\") translate([0, 0, 8]) rotate_extrude(angle = 360) "
                       "translate([6, 0]) circle(r = 1.5); } }\n"
                       "module side_lug() { xs = [for (i = [0:1]) i * 4]; color([0.2, 0.7, 0.4]) translate([0, depth / 2 + 4, 0]) "
                       "hull() { for (x = xs) translate([x, 0, 0]) cylinder(h = 4, r = 2); } }\n"
                       "mounting_plate();\ntop_ring();\nside_lug();\n",
         40, 26, 9.5, 4, nullptr},
        {"difference-for", "difference() { for (x = [0, 12]) translate([x, 0, 0]) cube([10, 10, 4]); translate([2, 2, -1]) cube([2, 2, 6]); }",
         22, 10, 4, 0, nullptr},
        {"children-dollar", "module with_size() { $custom_w = 18; children(); }\nwith_size() cube([$custom_w, 4, 2]);", 18, 4, 2, 0, nullptr},
        {"power", "cube([10 + -2^2, 4 * 2^-1, (-2)^2]);", 6, 2, 4, 0, nullptr},
        {"customizer-dedup", "width = 20; // [10:50]\nhalf_w = width / 2;\nheight = 30; // [5:100]\nbad_slider = 10; // [0:inf]\n"
                             "width = 40; // [10:80]\ncube([width, half_w, height]);",
         40, 10, 30, 3, nullptr}, // in order, as the iPhone: half_w uses width = 20
    };
    int failures = 0;
    for (const Case &c : cases) {
        std::string src = dir + "/" + c.name + ".scad", answer = dir + "/" + c.name + ".bin", info = dir + "/" + c.name + ".json";
        writeText(src, c.source);
        int status = scadPreview(src, answer, info, "", 6000000);
        std::string infoText = readFile(info, kMaxSourceBytes);
        // Size from the answer file.
        std::string a = readFile(answer, static_cast<size_t>(1) << 30);
        double lo[3] = {1e300, 1e300, 1e300}, hi[3] = {-1e300, -1e300, -1e300};
        long tris = 0;
        if (a.size() >= 24) {
            uint32_t nt, nl, ns, np;
            std::memcpy(&nt, a.data() + 8, 4);
            std::memcpy(&nl, a.data() + 12, 4);
            std::memcpy(&ns, a.data() + 16, 4);
            std::memcpy(&np, a.data() + 20, 4);
            size_t at = 24 + static_cast<size_t>(ns) * 20;
            for (uint32_t i = 0; i < np && at + 8 <= a.size(); ++i) {
                uint32_t len;
                std::memcpy(&len, a.data() + at + 4, 4);
                at += 8 + (len + 3) / 4 * 4;
            }
            for (uint32_t i = 0; i < nt && at + 4 * (i + 1) <= a.size(); ++i) {
                float v;
                std::memcpy(&v, a.data() + at + 4 * i, 4);
                lo[i % 3] = std::min(lo[i % 3], static_cast<double>(v));
                hi[i % 3] = std::max(hi[i % 3], static_cast<double>(v));
            }
            tris = nt / 9;
        }
        double size[3] = {hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2]};
        double want[3] = {c.wantX, c.wantY, c.wantZ};
        bool ok = status == 0 && tris > 0;
        for (int k = 0; k < 3; ++k) ok = ok && std::fabs(size[k] - want[k]) < 0.05;
        int params = 0;
        for (size_t p = infoText.find("\"name\":"); p != std::string::npos && p < infoText.find("\"console\""); p = infoText.find("\"name\":", p + 1)) ++params;
        ok = ok && params == c.wantParams;
        if (c.wantEcho) ok = ok && infoText.find(jsonString(c.wantEcho)) != std::string::npos;
        std::printf("scad self-test %s: status %d, %ld triangles, size %.2f x %.2f x %.2f, %d parameters%s\n", c.name, status, tris,
                    size[0], size[1], size[2], params, ok ? "" : "  <-- wrong");
        if (!ok) { std::printf("  info: %s\n", infoText.c_str()); ++failures; }
    }
    // Exports and the Customizer save.
    std::string plate = dir + "/plate.scad", set = dir + "/set.json", info = dir + "/x.json";
    writeText(set, "{\"width\": 60, \"holes\": 2}");
    int stl = scadExport(plate, "stl", dir + "/plate.stl", info, set);
    std::string stlData = readFile(dir + "/plate.stl", static_cast<size_t>(1) << 30);
    bool stlOK = stl == 0 && stlData.size() > 84 && (stlData.size() - 84) % 50 == 0;
    int step = scadExport(plate, "step", dir + "/plate.step", info, set);
    CADMesh *back = CADMeshRead((dir + "/plate.step").c_str(), 0, 1000000, nullptr);
    float maxX = 0;
    for (long i = 0; back && i < back->triangleFloats; i += 3) maxX = std::max(maxX, back->triangles[i]);
    bool stepOK = step == 0 && back && back->status == 0 && std::fabs(maxX - 60.0f) < 0.05f;
    CADMeshFree(back);
    int save = scadSave(plate, set, dir + "/plate-saved.scad", info);
    std::string saved = readFile(dir + "/plate-saved.scad", kMaxSourceBytes);
    bool saveOK = save == 0 && saved.find("width = 60; // [10:100]") != std::string::npos && saved.find("holes = 2; // [1, 2, 3, 4]") != std::string::npos;
    std::printf("scad self-test exports: STL %s, STEP %s (width %.2f), save %s\n", stlOK ? "ok" : "wrong", stepOK ? "ok" : "wrong", maxX,
                saveOK ? "ok" : "wrong");
    if (!stlOK || !stepOK || !saveOK) ++failures;
    // An error comes back with its line.
    std::string bad = dir + "/bad.scad";
    writeText(bad, "cube(10);\ntranslate([1, 2, 3] cube(2);\n");
    scadPreview(bad, dir + "/bad.bin", info, "", 1000);
    std::string badInfo = readFile(info, kMaxSourceBytes);
    bool badOK = badInfo.find("line 2") != std::string::npos;
    std::printf("scad self-test error: %s\n", badOK ? "ok" : badInfo.c_str());
    if (!badOK) ++failures;
    return failures ? 20 : 0;
}
