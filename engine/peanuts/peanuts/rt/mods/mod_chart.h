// SPDX-FileCopyrightText: Copyright 2026 Eden DSMod fork
// SPDX-License-Identifier: GPL-3.0-or-later

// Runtime 17: the Chart widget's ring buffers. ChartSampler keeps one buffer per Chart widget of
// the manifest (every page, so a chart has history the first time its page is shown), takes a
// sample of the widget's `bind` every `interval_ms`, and publishes the buffers into the tick's
// snapshot: StateSnapshot::charts (oldest sample first) and "@chart:<key>" = samples taken, which
// is what marks the chart dirty for the redraw. Runs on the tick thread (ModRuntime::Tick, after
// the derived values); the published map is immutable and shared with the redraw worker.

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <stdint.h> // r216 (05-1): uintptr_t sin calificar abajo; <cstdint> solo garantiza std::uintptr_t
#include <string_view>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility> // r126 (05-9): std::move below
#include <vector>
#include <stddef.h> // r129 (05-7): direct, not via transitive headers
#include <cstddef> // r170 (05-4): std::ptrdiff_t below

#include "common/common_types.h"
#include "core/mods/mod_types.h"
#include "core/mods/mod_ui.h"

namespace Core::Mods {

class ChartSampler {
public:
    /// Forgets every buffer (a package reload).
    void Reset() {
        buffers.clear();
        published.reset();
        charts.clear();
        indexed = false;
        fingerprint = {};
        fingerprint_valid = false;
    }

    /// Samples every Chart widget whose interval has elapsed at `now_ms` (a monotonic clock) and
    /// publishes the buffers into `snapshot`. A value that does not resolve is not sampled (the
    /// interval still restarts). A tick late by less than one interval keeps the cadence; a longer
    /// gap (a pause) takes one sample, not a burst.
    void Update(const Manifest& manifest, u64 now_ms, StateSnapshot& snapshot) {
        // r115 (05-9): the index was identified by the pages
        // vector's address and count, so a re-parsed manifest
        // landing at the same address with the same page count
        // (or pages mutated in place without a Reset) kept
        // sampling the previous manifest's charts, and the
        // r114 (05-5) prune never ran. The manifest carries no
        // generation in this tree, so the chart list itself was
        // compared -- by rescanning into a fresh vector, an
        // unordered_set of copied keys and copied binds on every
        // tick, charts or none (r116, 05-10). The same identity
        // is now a fingerprint mixed in place over the page/
        // widget headers (type, repeat, spec identity and, for
        // chart widgets, key/bind contents, interval, samples):
        // no allocation, and the allocating Scan runs only when
        // the fingerprint actually changed. A re-parse cannot
        // reuse a spec's address while the old list still holds
        // it alive, so spec identity still separates manifests.
        const Fingerprint current_fingerprint = FingerprintOf(manifest);
        if (!indexed || !fingerprint_valid || !(current_fingerprint == fingerprint)) {
            std::vector<Chart> current = Scan(manifest);
            if (!indexed || !SameCharts(current, charts)) {
                Index(std::move(current));
            }
            fingerprint = current_fingerprint;
            fingerprint_valid = true;
        }
        if (charts.empty() && buffers.empty()) {
            snapshot.charts = nullptr;
            return;
        }
        bool changed = false;
        {
            for (const Chart& chart : charts) {
                const ChartSpec& spec = *chart.spec;
                Buffer& b = *chart.buffer; // r191 (05-9)
                const u64 interval = std::max<u32>(1, spec.interval_ms);
                if (b.started && now_ms - b.last_ms < interval) {
                    continue;
                }
                b.last_ms = b.started && now_ms - b.last_ms < 2 * interval ? b.last_ms + interval
                                                                           : now_ms;
                b.started = true;
                const auto v = SnapshotNumber(snapshot, chart.bind);
                // r39: finite as f64 is not finite as the f32 sample (1e300 -> inf), and an
                // inf sample makes DrawChart's level NaN and its lround UB
                if (!v.has_value() || !std::isfinite(static_cast<f32>(*v))) {
                    continue;
                }
                const size_t cap = std::max<u32>(2, spec.samples);
                if (b.cap != cap) {
                    // r135 (05-7): sin ceros que nadie lee (solo
                    // se publica i<size, ya escrito); el anillo
                    // crece con push_back hasta cap.
                    b.ring.clear();
                    b.ring.reserve(cap);
                    b.cap = cap;
                    b.head = 0;
                    b.size = 0;
                }
                if (b.ring.size() < cap) {
                    b.ring.push_back(static_cast<f32>(*v));
                } else {
                    b.ring[b.head] = static_cast<f32>(*v);
                }
                // r170 (05-4): head siempre está en [0,cap)
                // (nace y se reinicia a 0); el % por muestra
                // era una división por chart y tick.
                b.head = b.head + 1 == cap ? 0 : b.head + 1;
                b.size = std::min(b.size + 1, cap);
                ++b.count;
                changed = true;
            }
        }
        if (changed || (!published && !buffers.empty())) {
            auto map = std::make_shared<ChartSeriesMap>();
            for (const auto& [key, b] : buffers) {
                ChartSeries& series = (*map)[key];
                series.count = b.count;
                series.values.reserve(b.size);
                const size_t cap = b.cap; // r135 (05-7)
                // r170 (05-4): un % y un push_back por muestra
                // al publicar; el anillo son dos tramos desde
                // la muestra más vieja, en el mismo orden.
                if (b.size > 0) {
                    const size_t start = (b.head + cap - b.size) % cap;
                    const size_t first = std::min(b.size, cap - start);
                    series.values.insert(series.values.end(),
                                         b.ring.begin() + static_cast<std::ptrdiff_t>(start),
                                         b.ring.begin() +
                                             static_cast<std::ptrdiff_t>(start + first));
                    if (first < b.size) {
                        series.values.insert(
                            series.values.end(), b.ring.begin(),
                            b.ring.begin() + static_cast<std::ptrdiff_t>(b.size - first));
                    }
                }
            }
            published = std::move(map);
        }
        snapshot.charts = published;
        if (published) {
            // r183 (05-7): «@chart:»+key asignaba por chart y
            // tick; buffer reutilizado y find sin asignar si
            // la clave ya está en el snapshot.
            thread_local std::string chart_key;
            for (const auto& [key, series] : *published) {
                chart_key.assign("@chart:");
                chart_key += key;
                if (const auto it = snapshot.ints.find(chart_key);
                    it != snapshot.ints.end()) {
                    it->second = static_cast<s64>(series.count);
                } else {
                    snapshot.ints.emplace(chart_key, static_cast<s64>(series.count));
                }
            }
        }
    }

private:
    struct Buffer;
    /// One Chart widget of the manifest: its spec and bound value (copies, so the list never
    /// points into a manifest that was re-parsed).
    struct Chart {
        std::shared_ptr<const ChartSpec> spec;
        std::string bind;
        // r191 (05-9): buffers[spec.key] hasheaba la clave
        // por chart y tick, tambien sin muestra debida; el
        // nodo del unordered_map es estable y el puntero
        // se repone en Index tras podar. Mismas muestras.
        Buffer* buffer{nullptr};
    };

    static bool SameCharts(const std::vector<Chart>& a, const std::vector<Chart>& b) {
        if (a.size() != b.size()) {
            return false;
        }
        for (size_t i = 0; i < a.size(); ++i) {
            const ChartSpec& x = *a[i].spec;
            const ChartSpec& y = *b[i].spec;
            if (a[i].spec.get() != b[i].spec.get() || a[i].bind != b[i].bind || x.key != y.key ||
                x.interval_ms != y.interval_ms || x.samples != y.samples) {
                return false;
            }
        }
        return true;
    }

    /// Identity of the manifest's chart-bearing shape, mixed
    /// without allocating (r116, 05-10). Two independent 64-bit
    /// mixes plus the exact page/widget/chart counts.
    struct Fingerprint {
        u64 a{0};
        u64 b{0};
        size_t pages{0};
        size_t widgets{0};
        size_t chart_widgets{0};
        bool operator==(const Fingerprint&) const = default;
    };

    static Fingerprint FingerprintOf(const Manifest& manifest) {
        Fingerprint fp;
        fp.a = 1469598103934665603ull;
        fp.b = 0x9e3779b97f4a7c15ull;
        const auto mix = [&fp](u64 v) {
            fp.a ^= v + 0x9e3779b97f4a7c15ull + (fp.a << 6) + (fp.a >> 2);
            fp.a *= 1099511628211ull;
            fp.b ^= v;
            fp.b *= 0xff51afd7ed558ccdull;
            fp.b ^= fp.b >> 33;
        };
        const auto mix_text = [&mix](std::string_view text) {
            mix(static_cast<u64>(text.size()));
            for (const char c : text) {
                mix(static_cast<u64>(static_cast<unsigned char>(c)));
            }
        };
        fp.pages = manifest.pages.size();
        mix(static_cast<u64>(fp.pages));
        for (const Page& page : manifest.pages) {
            mix(static_cast<u64>(page.widgets.size()));
            fp.widgets += page.widgets.size();
            for (const Widget& w : page.widgets) {
                mix(static_cast<u64>(static_cast<int>(w.type)));
                mix(static_cast<u64>(static_cast<s64>(w.repeat)));
                mix(static_cast<u64>(reinterpret_cast<uintptr_t>(w.chart.get())));
                if (w.type == WidgetType::Chart && w.chart) {
                    ++fp.chart_widgets;
                    mix_text(w.chart->key);
                    mix_text(w.bind);
                    mix(static_cast<u64>(w.chart->interval_ms));
                    mix(static_cast<u64>(w.chart->samples));
                }
            }
        }
        return fp;
    }

    static std::vector<Chart> Scan(const Manifest& manifest) {
        std::vector<Chart> found;
        // r114 (05-4): two chart widgets with the same id (on
        // different pages, or twice on one) share one spec key,
        // and sampling both wrote the same ring twice a tick --
        // resizing it back and forth when their sample counts
        // differ, wiping the history each time. The series is
        // keyed by that id for drawing either way, so the first
        // widget with a key is the one that samples.
        std::unordered_set<std::string> seen_keys;
        // r140 (05-8): cota = widgets de todas las páginas.
        size_t widgets = 0;
        for (const Page& page : manifest.pages) {
            widgets += page.widgets.size();
        }
        // r183 (05-6): reservaba por todos los widgets de
        // todas las páginas aunque los chart sean un puñado.
        found.reserve(std::min<size_t>(widgets, 1024));
        seen_keys.reserve(std::min<size_t>(widgets, 1024));
        for (const Page& page : manifest.pages) {
            for (const Widget& w : page.widgets) {
                if (w.type == WidgetType::Chart && w.chart && w.repeat <= 0 &&
                    seen_keys.insert(w.chart->key).second) {
                    found.push_back(Chart{w.chart, w.bind});
                }
            }
        }
        return found;
    }

    void Index(std::vector<Chart> current) {
        charts = std::move(current);
        std::unordered_set<std::string> seen_keys;
        seen_keys.reserve(charts.size()); // r140 (05-8)
        for (const Chart& chart : charts) {
            seen_keys.insert(chart.spec->key);
        }
        // r191 (05-9): buffer de cada chart una vez aqui
        // (antes nacian en la primera pasada de Update,
        // antes de publicar: mismo mapa publicado).
        for (Chart& chart : charts) {
            chart.buffer = &buffers[chart.spec->key];
        }
        // r114 (05-5): buffers of charts the new index no longer
        // has stayed published (and in "@chart:" keys) for good
        // when the manifest changed without a Reset. Prune them;
        // surviving keys keep their history.
        bool pruned = false;
        for (auto it = buffers.begin(); it != buffers.end();) {
            if (seen_keys.contains(it->first)) {
                ++it;
            } else {
                it = buffers.erase(it);
                pruned = true;
            }
        }
        if (pruned) {
            published.reset();
        }
        indexed = true;
    }

    struct Buffer {
        std::vector<f32> ring;
        size_t cap{0}; ///< r135 (05-7): ring capacity in samples
        size_t head{0}; ///< the next slot written
        size_t size{0};
        u64 count{0};
        u64 last_ms{0};
        bool started{false};
    };
    std::unordered_map<std::string, Buffer> buffers;
    std::shared_ptr<const ChartSeriesMap> published;
    std::vector<Chart> charts;
    bool indexed{false};
    Fingerprint fingerprint;
    bool fingerprint_valid{false};
};

} // namespace Core::Mods
