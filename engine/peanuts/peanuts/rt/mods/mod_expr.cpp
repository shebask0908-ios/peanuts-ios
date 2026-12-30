// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Runtime 17: compiler and evaluator for derived "expr" values. The grammar and the value rules
// are in mod_expr.h. CompileExpr runs once per derived entry at manifest load (ParseDerived);
// EvaluateExpr runs on the tick thread from ModRuntime::EvaluateDerived.

#include "core/mods/mod_expr.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <format>
#include <functional> // r171 (05-4): std::hash/equal_to below
#include <memory> // r127 (05-3): direct, not via transitive headers
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <unordered_map> // r142 (05-4): ref index below
#include <utility>
#include <vector>
#include <stddef.h> // r130 (05-3): size_t below, not via transitive headers

namespace Core::Mods {

namespace {

using Op = ExprProgram::Op;

/// Same tolerance as the derived "cmp" form (mod_state.cpp).
constexpr f64 CmpEps = 1e-6;

struct ParseError {
    std::string message;
};

class Parser {
public:
    Parser(std::string_view src_, ExprProgram& out_) : src{src_}, out{out_} {}

    u32 ParseAll() {
        SkipSpace();
        if (pos >= src.size()) {
            Fail("empty expression");
        }
        const u32 root = Ternary();
        SkipSpace();
        if (pos < src.size()) {
            Fail(std::format("unexpected '{}'", src[pos]));
        }
        return root;
    }

private:
    std::string_view src;
    ExprProgram& out;
    // r142 (05-4): each ref scanned out.refs linearly, so an
    // expression naming many distinct points compiled quadratically.
    // r171 (05-4): la clave se copiaba a String por aparición
    // antes de saber si ya estaba; búsqueda por vista, copia
    // solo al insertar la primera vez.
    struct RefHash {
        using is_transparent = void;
        size_t operator()(std::string_view name) const noexcept {
            return std::hash<std::string_view>{}(name);
        }
    };
    std::unordered_map<std::string, u32, RefHash, std::equal_to<>> ref_index;
    size_t pos{0};
    u32 depth{0};

    [[noreturn]] void Fail(const std::string& what) const {
        throw ParseError{std::format("{} at column {}", what, pos + 1)};
    }

    void SkipSpace() {
        while (pos < src.size() && std::isspace(static_cast<unsigned char>(src[pos])) != 0) {
            ++pos;
        }
    }

    /// Consumes `tok` when the input continues with it (after whitespace).
    bool Eat(std::string_view tok) {
        SkipSpace();
        if (src.substr(pos, tok.size()) == tok) {
            pos += tok.size();
            return true;
        }
        return false;
    }

    /// Like Eat, but a one-character operator that is also the first character of a two-character
    /// one ('<' of "<=", '!' of "!=", '&' alone) only matches when the longer form does not.
    bool EatSingle(char c, char not_followed_by) {
        SkipSpace();
        if (pos < src.size() && src[pos] == c &&
            (pos + 1 >= src.size() || src[pos + 1] != not_followed_by)) {
            ++pos;
            return true;
        }
        return false;
    }

    u32 Add(ExprProgram::Node node) {
        if (out.nodes.size() >= ExprMaxNodes) {
            Fail("expression too large");
        }
        out.nodes.push_back(node);
        return static_cast<u32>(out.nodes.size() - 1);
    }
    u32 Unary(Op op, u32 a) {
        return Add({op, a, 0, 0, 0.0});
    }
    u32 Binary(Op op, u32 a, u32 b) {
        return Add({op, a, b, 0, 0.0});
    }

    struct DepthGuard {
        Parser& p;
        explicit DepthGuard(Parser& p_) : p{p_} {
            if (++p.depth > ExprMaxDepth) {
                p.Fail("expression nested too deeply");
            }
        }
        ~DepthGuard() {
            --p.depth;
        }
    };

    u32 Ternary() {
        const DepthGuard guard{*this};
        const u32 cond = Or();
        if (!Eat("?")) {
            return cond;
        }
        const u32 then_v = Ternary();
        if (!Eat(":")) {
            Fail("expected ':'");
        }
        const u32 else_v = Ternary();
        return Add({Op::Cond, cond, then_v, else_v, 0.0});
    }

    u32 Or() {
        u32 left = And();
        while (Eat("||")) {
            left = Binary(Op::Or, left, And());
        }
        return left;
    }

    u32 And() {
        u32 left = Equality();
        while (Eat("&&")) {
            left = Binary(Op::And, left, Equality());
        }
        return left;
    }

    u32 Equality() {
        u32 left = Relational();
        for (;;) {
            if (Eat("==")) {
                left = Binary(Op::Eq, left, Relational());
            } else if (Eat("!=")) {
                left = Binary(Op::Ne, left, Relational());
            } else {
                return left;
            }
        }
    }

    u32 Relational() {
        u32 left = Additive();
        for (;;) {
            if (Eat("<=")) {
                left = Binary(Op::Le, left, Additive());
            } else if (Eat(">=")) {
                left = Binary(Op::Ge, left, Additive());
            } else if (EatSingle('<', '=')) {
                left = Binary(Op::Lt, left, Additive());
            } else if (EatSingle('>', '=')) {
                left = Binary(Op::Gt, left, Additive());
            } else {
                return left;
            }
        }
    }

    u32 Additive() {
        u32 left = Multiplicative();
        for (;;) {
            if (Eat("+")) {
                left = Binary(Op::Add, left, Multiplicative());
            } else if (Eat("-")) {
                left = Binary(Op::Sub, left, Multiplicative());
            } else {
                return left;
            }
        }
    }

    u32 Multiplicative() {
        u32 left = UnaryExpr();
        for (;;) {
            if (Eat("*")) {
                left = Binary(Op::Mul, left, UnaryExpr());
            } else if (Eat("/")) {
                left = Binary(Op::Div, left, UnaryExpr());
            } else if (Eat("%")) {
                left = Binary(Op::Mod, left, UnaryExpr());
            } else {
                return left;
            }
        }
    }

    u32 UnaryExpr() {
        const DepthGuard guard{*this};
        if (EatSingle('!', '=')) {
            return Unary(Op::Not, UnaryExpr());
        }
        if (Eat("-")) {
            return Unary(Op::Neg, UnaryExpr());
        }
        if (Eat("+")) {
            return UnaryExpr();
        }
        return Primary();
    }

    static bool IsNameStart(char c) {
        return std::isalpha(static_cast<unsigned char>(c)) != 0 || c == '_';
    }
    static bool IsNameChar(char c) {
        return std::isalnum(static_cast<unsigned char>(c)) != 0 || c == '_' || c == '.';
    }

    u32 Ref(std::string_view name) {
        if (const auto it = ref_index.find(name); it != ref_index.end()) {
            return Add({Op::Ref, it->second, 0, 0, 0.0});
        }
        const auto index = static_cast<u32>(out.refs.size());
        ref_index.emplace(std::string{name}, index);
        out.refs.emplace_back(name);
        return Add({Op::Ref, index, 0, 0, 0.0});
    }

    u32 Number() {
        const char* const begin = src.data() + pos;
        const char* const end = src.data() + src.size();
        // strtod/strtoull need a terminated buffer: copy the longest run that can be a number.
        size_t n = 0;
        while (begin + n < end && (std::isalnum(static_cast<unsigned char>(begin[n])) != 0 ||
                                   begin[n] == '.' ||
                                   ((begin[n] == '+' || begin[n] == '-') && n > 0 &&
                                    (begin[n - 1] == 'e' || begin[n - 1] == 'E') &&
                                    !(n > 1 && (begin[1] == 'x' || begin[1] == 'X'))))) {
            ++n;
        }
        const std::string text{begin, n};
        f64 value{};
        size_t used{};
        // r84: strtoull saturaba en silencio (0xFFF...F de 17 digitos valia 2^64) y
        // strtod devolvia inf para 1e999, que luego comparaba como un numero mas
        errno = 0;
        if (text.size() > 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) {
            char* stop = nullptr;
            value = static_cast<f64>(std::strtoull(text.c_str() + 2, &stop, 16));
            used = static_cast<size_t>(stop - text.c_str());
            if (used == 2) {
                Fail("bad hex number");
            }
        } else {
            char* stop = nullptr;
            value = std::strtod(text.c_str(), &stop);
            used = static_cast<size_t>(stop - text.c_str());
        }
        // (ERANGE con valor 0 es underflow decimal a cero: se acepta como antes)
        if ((errno == ERANGE && value != 0.0) || !std::isfinite(value)) {
            Fail(std::format("number out of range '{}'", text));
        }
        if (used != text.size() || used == 0) {
            Fail(std::format("bad number '{}'", text));
        }
        pos += used;
        return Add({Op::Const, 0, 0, 0, value});
    }

    u32 Call(std::string_view fn) {
        struct Fn {
            std::string_view name;
            Op op;
            u32 min_args;
            u32 max_args; ///< 0 = unbounded
        };
        static constexpr std::array<Fn, 7> fns{{
            {"min", Op::Min, 2, 0},
            {"max", Op::Max, 2, 0},
            {"abs", Op::Abs, 1, 1},
            {"floor", Op::Floor, 1, 1},
            {"ceil", Op::Ceil, 1, 1},
            {"round", Op::Round, 1, 1},
            {"clamp", Op::Clamp, 3, 3},
        }};
        const auto it = std::ranges::find(fns, fn, &Fn::name);
        if (it == fns.end()) {
            Fail(std::format("unknown function '{}'", fn));
        }
        std::vector<u32> args;
        args.reserve(it->max_args != 0 ? it->max_args : it->min_args); // r138 (05-1)
        if (!Eat(")")) {
            do {
                args.push_back(Ternary());
            } while (Eat(","));
            if (!Eat(")")) {
                Fail("expected ')'");
            }
        }
        if (args.size() < it->min_args || (it->max_args != 0 && args.size() > it->max_args)) {
            Fail(std::format("wrong number of arguments to {}()", fn));
        }
        switch (it->op) {
        case Op::Min:
        case Op::Max: {
            u32 acc = args[0];
            for (size_t i = 1; i < args.size(); ++i) {
                acc = Binary(it->op, acc, args[i]);
            }
            return acc;
        }
        case Op::Clamp:
            return Add({Op::Clamp, args[0], args[1], args[2], 0.0});
        default:
            return Unary(it->op, args[0]);
        }
    }

    u32 Primary() {
        SkipSpace();
        if (pos >= src.size()) {
            Fail("unexpected end of expression");
        }
        const char c = src[pos];
        if (c == '(') {
            ++pos;
            const u32 inner = Ternary();
            if (!Eat(")")) {
                Fail("expected ')'");
            }
            return inner;
        }
        if (std::isdigit(static_cast<unsigned char>(c)) != 0 ||
            (c == '.' && pos + 1 < src.size() &&
             std::isdigit(static_cast<unsigned char>(src[pos + 1])) != 0)) {
            return Number();
        }
        if (c == '\'') {
            const size_t close = src.find('\'', pos + 1);
            if (close == std::string_view::npos) {
                Fail("unterminated quoted name");
            }
            std::string name{src.substr(pos + 1, close - pos - 1)};
            if (name.empty()) {
                Fail("empty quoted name");
            }
            pos = close + 1;
            return Ref(name); // r171 (05-4)
        }
        if (c == '@') {
            const size_t start = pos++;
            while (pos < src.size() && (IsNameChar(src[pos]) || src[pos] == ':')) {
                ++pos;
            }
            if (pos == start + 1) {
                Fail("expected a name after '@'");
            }
            return Ref(src.substr(start, pos - start)); // r171 (05-4)
        }
        if (IsNameStart(c)) {
            const size_t start = pos;
            while (pos < src.size() && IsNameChar(src[pos])) {
                ++pos;
            }
            const std::string_view name = src.substr(start, pos - start);
            // A name directly followed by '(' is a function call; otherwise a published value
            // (a point called "min" stays reachable).
            size_t look = pos;
            while (look < src.size() && std::isspace(static_cast<unsigned char>(src[look])) != 0) {
                ++look;
            }
            if (look < src.size() && src[look] == '(') {
                pos = look + 1;
                return Call(name);
            }
            return Ref(name); // r171 (05-4)
        }
        Fail(std::format("unexpected '{}'", c));
    }
};

class Evaluator {
public:
    // r171 (05-3): los tres buffers se asignaban por derived y
    // tick; el llamador presta los suyos reutilizados (la
    // capacidad queda, el contenido se reasigna entero).
    Evaluator(const ExprProgram& p_, const ExprLookup& lookup_,
              std::vector<std::optional<f64>>& cache_,
              std::vector<u8>& cached_,
              std::vector<std::optional<f64>>& values_)
        : p{p_}, lookup{lookup_}, cache{cache_}, cached{cached_}, values{values_} {
        cache.assign(p.refs.size(), std::nullopt);
        cached.assign(p.refs.size(), 0);
    }

    // r143 (05-2): Eval recursed down the tree, but the
    // parser's DepthGuard only bounds nesting it recurses
    // through (ternary/unary/parens/calls): a left-deep
    // binary chain ("1+1+1+...", min() with many arguments)
    // parses iteratively into a tree as deep as the node
    // cap, and evaluating it on the tick thread spent stack
    // per node. Nodes are added in postorder -- every child
    // index is below its parent's -- so one increasing pass
    // computes the same values with no recursion. The one
    // difference is that refs in an untaken And/Or/Cond
    // branch are looked up too; the only caller
    // (EvaluateDerived) looks up a plain snapshot map, so
    // the extra lookups change nothing observable.
    std::optional<f64> Eval(u32 root) {
        if (root >= p.nodes.size()) {
            return std::nullopt;
        }
        values.assign(p.nodes.size(), std::nullopt); // r171 (05-3)
        for (size_t i = 0; i < p.nodes.size(); ++i) {
            values[i] = EvalNode(p.nodes[i], i, values);
        }
        return values[root];
    }

private:
    const ExprProgram& p;
    const ExprLookup& lookup;
    /// Each name is looked up once per evaluation, however often the expression repeats it.
    std::vector<std::optional<f64>>& cache; // r171 (05-3): prestados
    std::vector<u8>& cached;
    std::vector<std::optional<f64>>& values;

    // A child the parser produced always sits below its
    // parent; anything else is not a program CompileExpr
    // made and reads as no value instead of out of bounds.
    static std::optional<f64> At(const std::vector<std::optional<f64>>& values, size_t i,
                                 u32 child) {
        return child < i ? values[child] : std::nullopt;
    }

    template <typename F>
    static std::optional<f64> Map1(std::optional<f64> a, F&& f) {
        return a ? std::optional<f64>(f(*a)) : std::nullopt;
    }
    template <typename F>
    static std::optional<f64> Map2(std::optional<f64> a, std::optional<f64> b, F&& f) {
        return a && b ? std::optional<f64>(f(*a, *b)) : std::nullopt;
    }
    // Map2 where a NaN operand is no value (r115, 05-8).
    template <typename F>
    static std::optional<f64> Map2NoNan(std::optional<f64> a, std::optional<f64> b, F&& f) {
        return a && b && !std::isnan(*a) && !std::isnan(*b)
                   ? std::optional<f64>(f(*a, *b))
                   : std::nullopt;
    }

    std::optional<f64> EvalNode(const ExprProgram::Node& n, size_t i,
                                const std::vector<std::optional<f64>>& values) {
        const auto a = At(values, i, n.a);
        const auto b = At(values, i, n.b);
        switch (n.op) {
        case Op::Const:
            return n.value;
        case Op::Ref:
            if (n.a >= cache.size()) {
                return std::nullopt;
            }
            if (cached[n.a] == 0) {
                cache[n.a] = lookup ? lookup(p.refs[n.a]) : std::nullopt;
                cached[n.a] = 1;
            }
            return cache[n.a];
        case Op::Neg:
            return Map1(a, [](f64 x) { return -x; });
        case Op::Not:
            // r115 (05-8): NaN counted as true through != 0; it
            // is "no value", like an unresolved ref.
            if (!a || std::isnan(*a)) {
                return std::nullopt;
            }
            return *a == 0.0 ? 1.0 : 0.0;
        case Op::Abs:
            return Map1(a, [](f64 x) { return std::fabs(x); });
        case Op::Floor:
            return Map1(a, [](f64 x) { return std::floor(x); });
        case Op::Ceil:
            return Map1(a, [](f64 x) { return std::ceil(x); });
        case Op::Round:
            return Map1(a, [](f64 x) { return std::round(x); });
        case Op::Add:
            return Map2(a, b, [](f64 x, f64 y) { return x + y; });
        case Op::Sub:
            return Map2(a, b, [](f64 x, f64 y) { return x - y; });
        case Op::Mul:
            return Map2(a, b, [](f64 x, f64 y) { return x * y; });
        case Op::Div:
            return Map2(a, b, [](f64 x, f64 y) { return y == 0.0 ? 0.0 : x / y; });
        case Op::Mod:
            return Map2(a, b, [](f64 x, f64 y) { return y == 0.0 ? 0.0 : std::fmod(x, y); });
        // r116 (05-6): a NaN operand (inf-inf, 0*inf) in a
        // comparison gave a plain 0 -- x < y and x >= y both
        // false, the "no value" of r115 05-8 read as a firm no.
        // Map2NoNan for Lt..Eq; Ne keeps distinguishing NaN as
        // different (r112).
        case Op::Lt:
            return Map2NoNan(a, b, [](f64 x, f64 y) { return x < y - CmpEps ? 1.0 : 0.0; });
        case Op::Le:
            return Map2NoNan(a, b, [](f64 x, f64 y) { return x <= y + CmpEps ? 1.0 : 0.0; });
        case Op::Gt:
            return Map2NoNan(a, b, [](f64 x, f64 y) { return x > y + CmpEps ? 1.0 : 0.0; });
        case Op::Ge:
            return Map2NoNan(a, b, [](f64 x, f64 y) { return x >= y - CmpEps ? 1.0 : 0.0; });
        case Op::Eq:
            // r117 (05-2): inf == inf gave 0 here (fabs(inf-inf)
            // is NaN, never < eps) while Le/Ge gave 1: the same
            // value compared unequal to itself. Exact equality
            // first, as Ne below.
            return Map2NoNan(a, b, [](f64 x, f64 y) {
                return x == y || std::fabs(x - y) < CmpEps ? 1.0 : 0.0;
            });
        case Op::Ne:
            // r112 (05-3): NaN (inf-inf) made Eq and Ne both 0.
            // r117 (05-2): inf != inf gave 1 by the same NaN.
            return Map2(a, b, [](f64 x, f64 y) {
                if (x == y) {
                    return 0.0;
                }
                const f64 d = std::fabs(x - y);
                return d != d || d >= CmpEps ? 1.0 : 0.0;
            });
        case Op::Min:
            // r115 (05-8): std::min(1, NaN) is 1 but
            // std::min(NaN, 1) is NaN -- the answer depended on
            // argument order. NaN in either operand (inf-inf,
            // 0*inf) is no value, whichever side it is on.
            return Map2NoNan(a, b, [](f64 x, f64 y) { return std::min(x, y); });
        case Op::Max:
            return Map2NoNan(a, b, [](f64 x, f64 y) { return std::max(x, y); });
        case Op::And:
            if (!a || std::isnan(*a)) {
                return std::nullopt; // r115 (05-8)
            }
            if (*a == 0.0) {
                return 0.0;
            }
            return b && !std::isnan(*b) ? std::optional<f64>(*b != 0.0 ? 1.0 : 0.0)
                                        : std::nullopt;
        case Op::Or:
            if (!a || std::isnan(*a)) {
                return std::nullopt; // r115 (05-8)
            }
            if (*a != 0.0) {
                return 1.0;
            }
            return b && !std::isnan(*b) ? std::optional<f64>(*b != 0.0 ? 1.0 : 0.0)
                                        : std::nullopt;
        case Op::Cond:
            if (!a || std::isnan(*a)) {
                return std::nullopt; // r115 (05-8)
            }
            return *a != 0.0 ? b : At(values, i, n.c);
        case Op::Clamp: {
            const auto hi = At(values, i, n.c);
            if (!a || !b || !hi || std::isnan(*a) || std::isnan(*b) || std::isnan(*hi)) {
                return std::nullopt; // r115 (05-8): clamp(x, NaN, hi) != clamp(NaN, lo, hi)
            }
            // Like std::clamp, but defined for lo > hi (hi wins) instead of undefined behaviour.
            return std::min(std::max(*a, *b), *hi);
        }
        }
        return std::nullopt;
    }
};

} // namespace

std::shared_ptr<const ExprProgram> CompileExpr(std::string_view source) {
    auto program = std::make_shared<ExprProgram>();
    if (source.size() > ExprMaxSource) {
        program->error = std::format("expression longer than {} characters", ExprMaxSource);
        return program;
    }
    try {
        Parser parser{source, *program};
        program->root = parser.ParseAll();
    } catch (const ParseError& e) {
        program->error = e.message;
        program->nodes.clear();
        program->refs.clear();
        program->root = 0;
    }
    return program;
}

std::optional<f64> EvaluateExpr(const ExprProgram& program, const ExprLookup& lookup) {
    if (!program.Ok() || program.nodes.empty()) {
        return 0.0;
    }
    // r171 (05-3): buffers reutilizados por hilo; una evaluación
    // reentrante (lookup que evalúa otra expresión) usa los
    // suyos locales, como antes de reutilizar.
    struct Buffers {
        std::vector<std::optional<f64>> cache;
        std::vector<u8> cached;
        std::vector<std::optional<f64>> values;
    };
    const auto run = [&program, &lookup](Buffers& buffers) {
        Evaluator ev{program, lookup, buffers.cache, buffers.cached,
                     buffers.values};
        const auto v = ev.Eval(program.root);
        if (!v || !std::isfinite(*v)) {
            return std::optional<f64>{std::nullopt};
        }
        return v;
    };
    static thread_local Buffers reused;
    static thread_local bool busy = false;
    if (busy) {
        Buffers local;
        return run(local);
    }
    busy = true;
    // r175 (05-10): si run lanzaba, busy quedaba true para
    // siempre y toda evaluacion futura usaba buffers locales.
    struct BusyGuard {
        bool& flag;
        ~BusyGuard() { flag = false; }
    } guard{busy};
    return run(reused);
}

} // namespace Core::Mods
